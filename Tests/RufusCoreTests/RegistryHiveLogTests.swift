import Foundation
import Testing
@testable import RufusCore

// RegistryHiveLog: replaying a dirty hive's transaction logs as Windows does when it loads the hive. The dirty
// hives and logs are crafted here from two clean states of a hive, laid out as msuhanov's specification describes
// them (new format: base block copy + "HvLE" log entries with Marvin32 hashes; old format: "DIRT" vector + pages).

@Suite struct RegistryHiveLogTests {
    typealias L = RegistryHiveLog

    /// .NET's Marvin32 test vectors (System.Marvin, seed 0x004FB61A001BDBCC)
    @Test func marvin32() {
        let seed: UInt64 = 0x004F_B61A_001B_DBCC
        let vectors: [(String, UInt64)] = [
            ("", 0x30ED_35C1_00CD_3C7D), ("af", 0x48E7_3FC7_7D75_DDC1), ("e70f", 0xB5F6_E1FC_485D_BFF8),
            ("37f495", 0xF0B0_7C78_9B8C_F7E8), ("8642dc59", 0x7008_F2E8_7E9C_F556),
            ("153fb79826", 0xE6C0_8C6D_A2AF_A997), ("0932e6246c47", 0x6F04_BF1A_5EA2_4060),
        ]
        for (hex, h) in vectors {
            #expect(L.marvin32(FormatExNTFS.hex(hex), seed: seed) == h, "\(hex)")
        }
    }

    /// Two states of a hive: `before` (clean, what the primary file holds) and `after` (the state the logs lead to:
    /// a new key with SanPolicy, a value that grows the hive by more than a bin)
    static func states() throws -> (before: [UInt8], after: [UInt8]) {
        let h = RegistryHive(rootName: "ROOT", minorVersion: 5)
        try h.setString(try h.createKey(path: "Setup"), "CmdLine", "oobe\\windeploy.exe")
        _ = try h.createKey(path: "ControlSet001\\Services")
        let before = [UInt8](h.data())
        let g = try RegistryHive(data: Data(before))
        try g.setDWORD(try g.createKey(path: "ControlSet001\\Services\\partmgr\\Parameters"), "SanPolicy", 4)
        try g.setBinary(try #require(g.key("Setup")), "Big", (0..<9000).map { UInt8($0 % 253) })
        let after = [UInt8](g.data())
        #expect(after.count > before.count + 4096)
        return (before, after)
    }

    static func put(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { L.put(&b, o, v) }
    static func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { L.put(&b, o, UInt32(truncatingIfNeeded: v)); L.put(&b, o + 4, UInt32(v >> 32)) }
    static func checksum(_ b: inout [UInt8]) { L.put(&b, 0x1FC, RegistryHive.checksum(b)) }

    /// The dirty primary file: the `before` hive whose write of sequence `seq` started (primary sequence number
    /// `seq + 1`, secondary `seq`)
    static func dirtyPrimary(_ before: [UInt8], seq: UInt32) -> [UInt8] {
        var p = before
        put(&p, 4, seq &+ 1); put(&p, 8, seq)
        checksum(&p)
        return p
    }

    /// A log file of the new format: base block copy (type 6, both sequence numbers `seq`) then the entries, each
    /// a list of 4096-byte pages of `after` (relative offsets), numbered from `seq` on
    static func newLog(_ after: [UInt8], seq: UInt32, entries: [[Int]], corrupt: Int? = nil) -> [UInt8] {
        var base = Array(after[0..<512])
        put(&base, 4, seq); put(&base, 8, seq); put(&base, 0x1C, 6)
        checksum(&base)
        var log = base
        let hbins = UInt32(after.count - 4096)
        for (i, pages) in entries.enumerated() {
            var e = [UInt8](repeating: 0, count: 40)
            e[0..<4] = [0x48, 0x76, 0x4C, 0x45]
            put(&e, 12, seq &+ UInt32(i)); put(&e, 16, hbins); put(&e, 20, UInt32(pages.count))
            for p in pages { var r = [UInt8](repeating: 0, count: 8); put(&r, 0, UInt32(p)); put(&r, 4, 4096); e += r }
            for p in pages { e += after[(4096 + p)..<(4096 + p + 4096)] }
            e += [UInt8](repeating: 0, count: (512 - e.count % 512) % 512)
            put(&e, 4, UInt32(e.count))
            put64(&e, 24, L.marvin32(e[40...]))
            put64(&e, 32, L.marvin32(e[0..<32]))
            if corrupt == i { e[e.count - 1] ^= 0xFF }
            log += e
        }
        return log
    }

    static func pages(_ a: [UInt8]) -> [Int] { Array(stride(from: 0, to: a.count - 4096, by: 4096)) }

    static func check(_ r: L.Recovered, _ after: [UInt8]) throws {
        let d = [UInt8](r.data)
        #expect(d.count == after.count)
        #expect(Array(d[4096...]) == Array(after[4096...]))
        #expect(!L.isDirty(r.data) && L.validChecksum(d) && L.u32(d, 0x1C) == 0)
        #expect(L.u32(d, 0x28) == UInt32(after.count - 4096))
        let h = try RegistryHive(data: r.data)
        #expect(h.value(try #require(h.key("ControlSet001\\Services\\partmgr\\Parameters")), "SanPolicy")?.dword == 4)
        #expect(h.value(try #require(h.key("Setup")), "Big")?.data.count == 9000)
        #expect(WimlibHive(data: r.data).valid)
        // The edit RegistryHive then makes is written clean, newer than any log entry
        let out = [UInt8](h.data())
        #expect(L.u32(out, 4) == L.u32(out, 8) && L.u32(out, 4) > (r.lastSequence ?? 0))
    }

    @Test func cleanHiveIsLeftAlone() throws {
        let (before, after) = try Self.states()
        let r = try L.recover(primary: Data(before), logs: [("SYSTEM.LOG1", Data(Self.newLog(after, seq: 1, entries: [[0]])))])
        #expect(r.data == Data(before) && r.applied.isEmpty)
        #expect(!L.isDirty(Data(before)))
    }

    /// The usual case: entries split between the two logs, the earlier ones in LOG2
    @Test func newFormatTwoLogs() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let all = Self.pages(after)
        let primary = Self.dirtyPrimary(before, seq: seq)
        #expect(L.isDirty(Data(primary)))
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(primary)) }
        let log2 = Self.newLog(after, seq: seq, entries: [Array(all.prefix(1)), Array(all.dropFirst().prefix(1))])
        let log1 = Self.newLog(after, seq: seq &+ 2, entries: [Array(all.dropFirst(2))])
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(log1)), ("SYSTEM.LOG2", Data(log2))])
        #expect(r.applied == ["SYSTEM.LOG2", "SYSTEM.LOG1"] && r.lastSequence == seq &+ 2)
        try Self.check(r, after)
    }

    @Test func newFormatOneLog() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let primary = Self.dirtyPrimary(before, seq: seq)
        let log1 = Self.newLog(after, seq: seq, entries: [Self.pages(after)])
        // An empty LOG2, as Windows leaves next to a hive it never switched logs for
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(log1)), ("SYSTEM.LOG2", Data())])
        #expect(r.applied == ["SYSTEM.LOG1"] && r.lastSequence == seq)
        try Self.check(r, after)
    }

    /// Recovery stops at the first bad entry (hash, sequence): only the entries before it are applied
    @Test func newFormatStopsAtABadEntry() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let all = Self.pages(after)
        let primary = Self.dirtyPrimary(before, seq: seq)
        let log = Self.newLog(after, seq: seq, entries: [Array(all.prefix(1)), Array(all.dropFirst())], corrupt: 1)
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(log))])
        #expect(r.lastSequence == seq)
        #expect(Array(r.data[4096..<8192]) == Array(after[4096..<8192]))
        // The second entry's hive bins size was not applied either
        #expect(L.u32([UInt8](r.data), 0x28) == UInt32(after.count - 4096))
        #expect(r.data.count == after.count)
        #expect(Array(r.data[8192..<(before.count)]) == Array(before[8192...]))
        // A first entry that is bad leaves nothing to apply: refused
        let bad = Self.newLog(after, seq: seq, entries: [all], corrupt: 0)
        #expect(throws: L.Error.self) { try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(bad))]) }
    }

    /// A log older than the primary file (its entries were already written there) is not applied
    @Test func staleLogIsNotApplied() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let primary = Self.dirtyPrimary(before, seq: seq)
        let stale = Self.newLog(after, seq: seq &- 1, entries: [Self.pages(after)])
        #expect(throws: L.Error.self) { try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(stale))]) }
        // …but the other log is, when it holds the pending entries
        let good = Self.newLog(after, seq: seq, entries: [Self.pages(after)])
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(stale)), ("SYSTEM.LOG2", Data(good))])
        #expect(r.applied == ["SYSTEM.LOG2"])
        try Self.check(r, after)
        // No log at all: refused, as before
        #expect(throws: L.Error.self) { try L.recover(primary: Data(primary), logs: []) }
    }

    /// A primary base block with a wrong checksum: the base block comes from the log with the latest entries
    @Test func invalidPrimaryBaseBlock() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        var primary = Self.dirtyPrimary(before, seq: seq)
        primary[0x1FC] ^= 0xFF
        let older = Self.newLog(after, seq: seq &- 5, entries: [[0]])
        let latest = Self.newLog(after, seq: seq, entries: [Self.pages(after)])
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(latest)), ("SYSTEM.LOG2", Data(older))])
        #expect(r.applied == ["SYSTEM.LOG1"])
        try Self.check(r, after)
        #expect(Array(r.data[0x24..<0x28]) == Array(after[0x24..<0x28]))   // root cell offset from the log's copy
    }

    /// The old format (Windows 8 and earlier): a dirty vector of 512-byte pages
    @Test func oldFormat() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let primary = Self.dirtyPrimary(before, seq: seq)
        var base = Array(after[0..<512])
        Self.put(&base, 4, seq &+ 1); Self.put(&base, 8, seq &+ 1); Self.put(&base, 0x1C, 1)
        Self.checksum(&base)
        let hbins = after.count - 4096
        var bitmap = [UInt8](repeating: 0, count: hbins / 4096)
        var pages: [UInt8] = []
        for i in 0..<(hbins / 512) {
            let new = Array(after[(4096 + i * 512)..<(4096 + i * 512 + 512)])
            let old = 4096 + i * 512 + 512 <= before.count ? Array(before[(4096 + i * 512)..<(4096 + i * 512 + 512)]) : nil
            if new != old { bitmap[i / 8] |= 1 << (i % 8); pages += new }
        }
        var log = base + Array("DIRT".utf8) + bitmap
        log += [UInt8](repeating: 0, count: (512 - log.count % 512) % 512) + pages
        let r = try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(log)), ("SYSTEM.LOG2", Data())])
        #expect(r.applied == ["SYSTEM.LOG1"])
        try Self.check(r, after)
        // A log older than the primary file is not applied
        var old = log
        Self.put(&old, 12, 0); Self.put(&old, 16, 0)
        var ob = Array(old[0..<512]); Self.checksum(&ob); old.replaceSubrange(0..<512, with: ob)
        var p2 = primary
        Self.put(&p2, 12, 0xFFFF_FFFF); Self.put(&p2, 16, 0x7FFF_FFFF); Self.checksum(&p2)
        #expect(throws: L.Error.self) { try L.recover(primary: Data(p2), logs: [("SYSTEM.LOG1", Data(old))]) }
    }

    /// load() (what WinToGo's SanPolicy edit and the boot.wim LabConfig edit open): logs read only for a dirty hive
    @Test func loadReadsLogsOfADirtyHiveOnly() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let primary = Self.dirtyPrimary(before, seq: seq)
        let log2 = Self.newLog(after, seq: seq, entries: [Self.pages(after)])
        var asked: [String] = [], lines: [String] = []
        let h = try L.load(Data(primary), name: "Windows/System32/config/SYSTEM", readLog: { ext in
            asked.append(ext)
            return ext == ".LOG2" ? Data(log2) : nil
        }, log: { lines.append($0) })
        #expect(asked == [".LOG1", ".LOG2", ".LOG"])
        #expect(lines == ["Replayed the pending transaction log entries of 'Windows/System32/config/SYSTEM' from 'Windows/System32/config/SYSTEM.LOG2'"])
        #expect(h.value(try #require(h.key("ControlSet001\\Services\\partmgr\\Parameters")), "SanPolicy")?.dword == 4)
        asked = []
        _ = try L.load(Data(before), name: "SYSTEM", readLog: { asked.append($0); return nil }, log: { _ in })
        #expect(asked.isEmpty)
        #expect(throws: L.Error.self) { try L.load(Data(primary), name: "SYSTEM", readLog: { _ in nil }, log: { _ in }) }
    }

    /// Crafted logs must not trap: page references outside the entry or the hive bins, huge sizes, short files
    @Test func hostileLogsDoNotTrap() throws {
        let (before, after) = try Self.states()
        let seq = L.u32(before, 8)
        let primary = Self.dirtyPrimary(before, seq: seq)
        let good = Self.newLog(after, seq: seq, entries: [[0]])
        func rehash(_ l: inout [UInt8]) {
            let size = min(Int(L.u32(l, 512 + 4)), l.count - 512)
            Self.put64(&l, 512 + 24, L.marvin32(l[(512 + 40)..<(512 + size)]))
            Self.put64(&l, 512 + 32, L.marvin32(l[512..<(512 + 32)]))
        }
        for mutate in [
            { (l: inout [UInt8]) in Self.put(&l, 512 + 40, 0xFFFF_F000) },      // page beyond the hive bins
            { (l: inout [UInt8]) in Self.put(&l, 512 + 44, 0x0100_0000) },      // page larger than the entry
            { (l: inout [UInt8]) in Self.put(&l, 512 + 20, 0x2000_0000) },      // too many page references
            { (l: inout [UInt8]) in Self.put(&l, 512 + 16, 0x7FFF_F000) },      // a 2 GB hive
            { (l: inout [UInt8]) in Self.put(&l, 512 + 4, 0xFFFF_FE00) },       // entry beyond the file
        ] {
            var l = good
            mutate(&l)
            rehash(&l)
            #expect(throws: L.Error.self) { try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(l))]) }
        }
        for n in [0, 100, 511, 512, 600] {
            #expect(throws: L.Error.self) { try L.recover(primary: Data(primary), logs: [("SYSTEM.LOG1", Data(good.prefix(n)))]) }
        }
    }
}
