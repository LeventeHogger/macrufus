import Foundation

/// The recovery Windows runs when it loads a dirty hive (RegLoadKey(), the kernel's HvLoadHive()): the pending
/// changes in the hive's transaction logs (`SYSTEM.LOG1`, `SYSTEM.LOG2`) are written into the primary file.
/// Windows 8.1 and later flush the registry to the logs first and write the primary file up to an hour later, so a
/// hive captured into a WIM can be dirty, its last changes held only by the logs.
///
/// MacRufus deviation: macOS has no registry API, so MacRufus replays the logs itself before RegistryHive edits the
/// hive, following msuhanov's "Windows registry file format specification" (sections "Format of transaction log
/// files", "Dirty state of a hive" and "Multiple transaction log files") and his yarp recovery code. A dirty hive
/// that no log can recover is refused, as before.
public enum RegistryHiveLog {
    public struct Error: Swift.Error, CustomStringConvertible, Equatable {
        public let description: String
        init(_ s: String) { description = s }
    }

    public struct Recovered: Equatable {
        /// The primary file, clean (sequence numbers equal, checksum valid); the input itself when it was clean
        public var data: Data
        /// Names of the logs applied, in order; empty when the hive was clean
        public var applied: [String]
        /// The sequence number of the last log entry applied (new format)
        public var lastSequence: UInt32?
    }

    /// The extensions of the transaction logs RegLoadKey() opens next to a hive, in the order they are given to
    /// recover() (the dual-logging scheme, then the single log of older Windows)
    public static let logExtensions = [".LOG1", ".LOG2", ".LOG"]

    /// RegLoadKey() on an offline hive: opens `primary` (the hive file `name`), replaying its transaction logs first
    /// when it is dirty. `readLog(ext)` returns the content of the log `name + ext`, nil when there is none.
    public static func load(_ primary: Data, name: String, readLog: (String) -> Data?, log: (String) -> Void) throws -> RegistryHive {
        guard isDirty(primary) else { return try RegistryHive(data: primary) }
        let logs = logExtensions.compactMap { ext in readLog(ext).map { (name + ext, $0) } }
        let r = try recover(primary: primary, logs: logs)
        log("Replayed the pending transaction log entries of '\(name)' from \(r.applied.map { "'\($0)'" }.joined(separator: ", "))")
        return try RegistryHive(data: r.data)
    }

    static let baseBlockSize = 4096
    static let logBaseBlockSize = 512
    static let fileTypePrimary: UInt32 = 0, fileTypeLogOld: UInt32 = 1, fileTypeLogVeryOld: UInt32 = 2, fileTypeLogNew: UInt32 = 6
    static let flagsOffset = 0x90
    /// Marvin32 seed of the log entry hashes (specification, "Log entries", note 3)
    static let marvinSeed: UInt64 = 0x82EF_4D88_7A4E_55C5
    /// A primary file grows to the hive bins data size of the log entries; Windows' hives stay far below this
    static let maxHiveBinsSize = 1 << 30

    /// Whether the base block of `primary` says the hive needs recovery: a wrong checksum, or sequence numbers that
    /// differ (specification, "Dirty state of a hive").
    public static func isDirty(_ primary: Data) -> Bool {
        let b = [UInt8](primary.prefix(baseBlockSize))
        guard b.count >= 512, b[0..<4] == [0x72, 0x65, 0x67, 0x66] else { return false }
        return !validChecksum(b) || u32(b, 4) != u32(b, 8)
    }

    /// The hive Windows would load from `primary` and its transaction logs (`logs`: name and content of the
    /// `.LOG1` and `.LOG2` files that exist, in that order; a `.LOG` of the old single-log scheme may follow).
    public static func recover(primary: Data, logs: [(name: String, data: Data)]) throws -> Recovered {
        var p = [UInt8](primary)
        guard p.count >= baseBlockSize + 0x1000, p[0..<4] == [0x72, 0x65, 0x67, 0x66] else { throw Error("not a registry hive") }
        guard isDirty(primary) else { return Recovered(data: primary, applied: [], lastSequence: nil) }
        let primaryValid = validChecksum(p)
        guard !primaryValid || u32(p, 0x1C) == fileTypePrimary else { throw Error("not a primary hive file") }

        let parsed = logs.compactMap { l in LogFile(name: l.name, data: [UInt8](l.data)) }
        let newLogs = parsed.filter { $0.type == fileTypeLogNew }
        let oldLogs = parsed.filter { $0.type == fileTypeLogOld || $0.type == fileTypeLogVeryOld }
        var state = State(primaryValid: primaryValid,
                          hbinsSize: primaryValid ? Int(u32(p, 0x28)) : (p.count - baseBlockSize) / 0x1000 * 0x1000,
                          flags: primaryValid ? u32(p, flagsOffset) : 0)
        var baseFrom: LogFile?
        if !newLogs.isEmpty {
            do { try applyNew(newLogs, &p, &state) } catch is NotEligible {
                throw Error("dirty hive (no transaction log holds its pending changes)")
            }
            baseFrom = state.lastLog
        } else if !oldLogs.isEmpty {
            baseFrom = try applyOld(oldLogs, &p, &state)
        }
        guard !state.applied.isEmpty, state.entries > 0 || baseFrom?.type != fileTypeLogNew else {
            throw Error("dirty hive (no transaction log holds its pending changes)")
        }

        // The base block of the recovered file (yarp save_recovered_hive()): the primary's when it is valid, otherwise
        // the log's 512-byte copy; sequence numbers synchronised, the hive bins size and flags of the last entry
        var base = primaryValid ? Array(p[0..<baseBlockSize]) : Array(baseFrom!.data[0..<logBaseBlockSize]) + [UInt8](repeating: 0, count: baseBlockSize - logBaseBlockSize)
        let seq = state.lastSequence ?? u32(base, 4)
        put(&base, 4, seq); put(&base, 8, seq)
        put(&base, 0x28, UInt32(state.hbinsSize))
        put(&base, flagsOffset, state.flags)
        put(&base, 0x1C, fileTypePrimary)
        put(&base, 0x1FC, RegistryHive.checksum(base))
        let end = baseBlockSize + state.hbinsSize
        if p.count < end { p += [UInt8](repeating: 0, count: end - p.count) }
        p.replaceSubrange(0..<baseBlockSize, with: base)
        return Recovered(data: Data(p[0..<end]), applied: state.applied, lastSequence: state.lastSequence)
    }

    // MARK: Logs

    struct LogFile {
        let name: String
        let data: [UInt8]
        var type: UInt32 { u32(data, 0x1C) }
        var sequence: UInt32 { u32(data, 4) }
        var timestamp: UInt64 { UInt64(u32(data, 12)) | UInt64(u32(data, 16)) << 32 }
        var hbinsSize: Int { Int(u32(data, 0x28)) }

        /// A log whose base block copy is valid: signature, checksum, equal sequence numbers, supported versions
        /// (yarp BaseBlock, NewLogFile, OldLogFile)
        init?(name: String, data: [UInt8]) {
            guard data.count > RegistryHiveLog.logBaseBlockSize, data[0..<4] == [0x72, 0x65, 0x67, 0x66],
                  RegistryHiveLog.validChecksum(data), u32(data, 4) == u32(data, 8), u32(data, 0x14) == 1,
                  (2...6).contains(u32(data, 0x18)), u32(data, 0x20) == 1 else { return nil }
            let size = u32(data, 0x28)
            guard size >= 0x1000, size % 0x1000 == 0, Int(size) <= RegistryHiveLog.maxHiveBinsSize else { return nil }
            self.name = name
            self.data = data
        }
    }

    struct State {
        let primaryValid: Bool
        var hbinsSize: Int
        var flags: UInt32
        var lastSequence: UInt32?
        var applied: [String] = []
        var entries = 0
        var lastLog: LogFile?
    }

    struct NotEligible: Swift.Error {}

    /// yarp apply_new_log_files(): the log with the earlier entries first, then the other one if its first entry
    /// follows the last one applied. With an invalid primary base block only the log with the latest entries is used
    /// ("This is how Windows works").
    static func applyNew(_ logs: [LogFile], _ p: inout [UInt8], _ s: inout State) throws {
        guard logs.count >= 2 else {
            try applyNewLog(logs[0], &p, &s)
            return
        }
        let (first, second) = isStartingLog(logs[0].sequence, logs[1].sequence) ? (logs[0], logs[1]) : (logs[1], logs[0])
        guard s.primaryValid else {
            try applyNewLog(second, &p, &s)
            return
        }
        do {
            try applyNewLog(first, &p, &s)
        } catch is NotEligible {
            try applyNewLog(second, &p, &s)
            return
        }
        if let last = s.lastSequence, second.sequence == last &+ 1 { try applyNewLog(second, &p, &s) }
    }

    /// Sequence numbers compare modulo 2^32
    static func isStartingLog(_ this: UInt32, _ another: UInt32) -> Bool {
        let (delta, starting) = this >= another ? (this - another, false) : (another - this, true)
        return delta <= 0x7FFF_FFFF ? starting : !starting
    }

    /// yarp apply_new_log_file(): every log entry from the second sector on, as long as each is valid and carries
    /// the next sequence number, starting with the log's own (specification, "Log entries", notes 4-9)
    static func applyNewLog(_ log: LogFile, _ p: inout [UInt8], _ s: inout State) throws {
        if let last = s.lastSequence, last >= log.sequence { throw Error("transaction log '\(log.name)' cannot be applied") }
        if s.primaryValid && log.sequence < u32(p, 8) {
            if s.lastSequence == nil { throw NotEligible() }
            throw Error("transaction log '\(log.name)' cannot be applied")
        }
        if !s.primaryValid { s.flags = u32(log.data, flagsOffset) }
        let d = log.data
        var pos = logBaseBlockSize, expected = log.sequence
        while let entry = logEntry(d, at: pos, sequence: expected) {
            s.lastSequence = expected
            s.flags = (s.flags & ~1) | (u32(d, pos + 8) & 1)
            s.hbinsSize = entry.hbinsSize
            let end = baseBlockSize + entry.hbinsSize
            if p.count < end { p += [UInt8](repeating: 0, count: end - p.count) }
            for page in entry.pages {
                p.replaceSubrange((baseBlockSize + page.target)..<(baseBlockSize + page.target + page.size),
                                  with: d[page.source..<(page.source + page.size)])
            }
            s.entries += 1
            pos += entry.size
            expected &+= 1
        }
        s.applied.append(log.name)
        s.lastLog = log
    }

    struct Entry {
        var size: Int
        var hbinsSize: Int
        var pages: [(target: Int, source: Int, size: Int)]
    }

    /// The log entry at `pos` if it is valid: "HvLE", a size that is a multiple of 512 and within the file, a hive
    /// bins data size that is a multiple of 4096, at least one dirty page, both Marvin32 hashes and the expected
    /// sequence number. Its pages must lie within the entry and within the hive bins data.
    static func logEntry(_ d: [UInt8], at pos: Int, sequence: UInt32) -> Entry? {
        guard pos + 40 <= d.count, d[pos..<pos + 4] == [0x48, 0x76, 0x4C, 0x45] else { return nil }
        let size = Int(u32(d, pos + 4)), hbins = Int(u32(d, pos + 16)), count = Int(u32(d, pos + 20))
        guard size >= 512, size % 512 == 0, size <= d.count - pos, hbins >= 0x1000, hbins % 0x1000 == 0,
              hbins <= maxHiveBinsSize, count > 0, 40 + count * 8 <= size else { return nil }
        guard u64(d, pos + 24) == marvin32(d[(pos + 40)..<(pos + size)]),
              u64(d, pos + 32) == marvin32(d[pos..<(pos + 32)]), u32(d, pos + 12) == sequence else { return nil }
        var pages: [(Int, Int, Int)] = []
        var source = pos + 40 + count * 8
        for i in 0..<count {
            let target = Int(u32(d, pos + 40 + 8 * i)), n = Int(u32(d, pos + 44 + 8 * i))
            guard n > 0, n <= pos + size - source, target <= hbins - n else { return nil }
            pages.append((target, source, n))
            source += n
        }
        return Entry(size: size, hbinsSize: hbins, pages: pages)
    }

    /// The old format (before Windows 8.1): one log, a dirty vector and 512-byte dirty pages. Windows 8 uses the
    /// second log when it is the more recent one; a log applies when its last written time is not older than the
    /// primary file's (yarp apply_old_log_file(); specification, "Old format", note 3).
    static func applyOld(_ logs: [LogFile], _ p: inout [UInt8], _ s: inout State) throws -> LogFile {
        let primaryTime = s.primaryValid ? UInt64(u32(p, 12)) | UInt64(u32(p, 16)) << 32
            : UInt64(u32(p, baseBlockSize + 0x14)) | UInt64(u32(p, baseBlockSize + 0x18)) << 32
        let eligible = logs.filter { $0.timestamp >= primaryTime }
        guard let log = eligible.max(by: { $0.timestamp < $1.timestamp }) else { throw Error("dirty hive (no transaction log holds its pending changes)") }
        let d = log.data, hbins = log.hbinsSize
        let vector = logBaseBlockSize
        guard d.count >= vector + 4 + hbins / 4096, d[vector..<vector + 4] == [0x44, 0x49, 0x52, 0x54] else {
            throw Error("transaction log '\(log.name)' has no dirty vector")
        }
        var source = (vector + 4 + hbins / 4096 + 511) / 512 * 512
        let end = baseBlockSize + hbins
        if p.count < end { p += [UInt8](repeating: 0, count: end - p.count) }
        for bit in 0..<(hbins / 512) where d[vector + 4 + bit / 8] & (1 << (bit % 8)) != 0 {
            guard source + 512 <= d.count else { throw Error("transaction log '\(log.name)' is truncated") }
            p.replaceSubrange((baseBlockSize + bit * 512)..<(baseBlockSize + bit * 512 + 512), with: d[source..<(source + 512)])
            source += 512
        }
        s.hbinsSize = hbins
        s.flags = u32(d, flagsOffset)
        s.applied.append(log.name)
        return log
    }

    // MARK: Helpers

    /// Marvin32 (Microsoft's keyed hash, as in .NET's System.Marvin), hi << 32 | lo
    static func marvin32<C: Collection>(_ data: C, seed: UInt64 = marvinSeed) -> UInt64 where C.Element == UInt8, C.Index == Int {
        var lo = UInt32(truncatingIfNeeded: seed), hi = UInt32(truncatingIfNeeded: seed >> 32)
        func mix(_ v: UInt32) {
            lo = lo &+ v
            hi ^= lo
            lo = (lo << 20 | lo >> 12) &+ hi
            hi = (hi << 9 | hi >> 23) ^ lo
            lo = (lo << 27 | lo >> 5) &+ hi
            hi = hi << 19 | hi >> 13
        }
        var i = data.startIndex
        while data.endIndex - i >= 4 {
            mix(UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24)
            i += 4
        }
        var final: UInt32 = 0x80
        for k in stride(from: data.endIndex - i - 1, through: 0, by: -1) { final = final << 8 | UInt32(data[i + k]) }
        mix(final)
        mix(0)
        return UInt64(hi) << 32 | UInt64(lo)
    }

    static func validChecksum(_ b: [UInt8]) -> Bool { RegistryHive.checksum(b) == u32(b, 0x1FC) }

    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(u32(b, o)) | UInt64(u32(b, o + 4)) << 32 }
    static func put(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { b[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
}
