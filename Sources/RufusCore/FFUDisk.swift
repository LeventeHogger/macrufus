import Foundation

/// GPT reading, the FFU manifest and the block selection of `dism /Capture-Ffu`, and the GPT fix-up of
/// `dism /Apply-Ffu` on a larger drive. Every value here was compared with images DISM 10.0.26100 wrote.
public enum FFUDisk {
    public struct GPTEntry: Equatable, Sendable {
        public var type: UUID
        public var id: UUID
        public var firstLBA: UInt64
        public var lastLBA: UInt64
        public var attributes: UInt64
        public var name: String
    }

    public struct GPT: Equatable, Sendable {
        public var diskGUID: UUID
        public var currentLBA: UInt64
        public var alternateLBA: UInt64
        public var firstUsableLBA: UInt64
        public var lastUsableLBA: UInt64
        public var entriesLBA: UInt64
        public var entryCount: UInt32
        public var entrySize: UInt32
        public var entriesCRC: UInt32
        public var partitions: [GPTEntry]     // used entries, in table order
    }

    static func uuid(_ b: ArraySlice<UInt8>) -> UUID {
        let a = Array(b)
        return UUID(uuid: (a[3], a[2], a[1], a[0], a[5], a[4], a[7], a[6], a[8], a[9], a[10], a[11], a[12], a[13], a[14], a[15]))
    }
    static func le<T: FixedWidthInteger>(_ b: [UInt8], _ at: Int, _: T.Type) -> T {
        (0..<MemoryLayout<T>.size).reduce(T(0)) { $0 | T(b[at + $1]) << (8 * $1) }
    }

    /// Parses a GPT header sector and its partition entry array; nil unless both CRCs are right.
    public static func parseGPT(header h: [UInt8], entries: [UInt8]) -> GPT? {
        guard h.count >= 92, Array(h[0..<8]) == Array("EFI PART".utf8) else { return nil }
        let hsize = Int(le(h, 12, UInt32.self))
        guard hsize >= 92, hsize <= h.count else { return nil }
        var hh = Array(h[0..<hsize]); hh.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        guard CRC32.checksum(hh) == le(h, 16, UInt32.self) else { return nil }
        let count = le(h, 80, UInt32.self), size = le(h, 84, UInt32.self)
        let (bytes, overflow) = Int(count).multipliedReportingOverflow(by: Int(size))
        guard size >= 128, !overflow, bytes <= entries.count else { return nil }
        let arr = Array(entries[0..<(Int(count) * Int(size))])
        guard CRC32.checksum(arr) == le(h, 88, UInt32.self) else { return nil }
        var parts: [GPTEntry] = []
        for i in 0..<Int(count) {
            let e = Array(arr[(i * Int(size))..<((i + 1) * Int(size))])
            if e[0..<16].allSatisfy({ $0 == 0 }) { continue }
            var name = [UInt16]()
            for j in 0..<36 {
                let c = UInt16(e[56 + 2 * j]) | UInt16(e[57 + 2 * j]) << 8
                if c == 0 { break }
                name.append(c)
            }
            parts.append(GPTEntry(type: uuid(e[0..<16]), id: uuid(e[16..<32]), firstLBA: le(e, 32, UInt64.self),
                                  lastLBA: le(e, 40, UInt64.self), attributes: le(e, 48, UInt64.self),
                                  name: String(decoding: name, as: UTF16.self)))
        }
        return GPT(diskGUID: uuid(h[56..<72]), currentLBA: le(h, 24, UInt64.self), alternateLBA: le(h, 32, UInt64.self),
                   firstUsableLBA: le(h, 40, UInt64.self), lastUsableLBA: le(h, 48, UInt64.self),
                   entriesLBA: le(h, 72, UInt64.self), entryCount: count, entrySize: size,
                   entriesCRC: le(h, 88, UInt32.self), partitions: parts)
    }

    // MARK: Manifest

    /// FILETIME of a date (100 ns units since 1601-01-01)
    public static func fileTime(_ d: Date) -> UInt64 { UInt64((d.timeIntervalSince1970 + 11_644_473_600) * 10_000_000) }

    static func utf16Base64(_ s: String) -> String {
        var b = [UInt8]()
        for c in s.utf16 + [0] { b.append(UInt8(c & 0xFF)); b.append(UInt8(c >> 8)) }
        return Data(b).base64EncodedString()
    }

    /// The manifest DISM writes: [FullFlash], [Store] and one [Partition] per used GPT entry, CRLF line ends,
    /// keys in alphabetical order, `_U` keys holding the NUL terminated UTF-16LE string in base64.
    public static func manifest(gpt: GPT, sectorSize: UInt64, diskSize: UInt64, name: String, description: String?,
                                date: Date) -> String {
        let t = fileTime(date)
        var l = ["[FullFlash]", "CreationTime=\(t)"]
        if let d = description, !d.isEmpty { l += ["Description=\(d)", "Description_U=\(utf16Base64(d))"] }
        l += ["LastModificationTime=\(t)", "Name=\(name)", "Name_U=\(utf16Base64(name))"]
        l += ["[Store]", "MaxPartitionCount=\(gpt.entryCount)", "MinSectorCount=\(diskSize / sectorSize)",
              "SectorSize=\(sectorSize)", "StartingUsableOffset=\(gpt.firstUsableLBA * sectorSize)",
              "StoreId=\(gpt.diskGUID.uuidString.lowercased())",
              "UsableLength=\((gpt.lastUsableLBA - gpt.firstUsableLBA + 1) * sectorSize)"]
        for p in gpt.partitions {
            l += ["[Partition]", "Attributes=\(p.attributes)", "Id=\(p.id.uuidString.lowercased())",
                  "Name=\(p.name)", "Name_U=\(utf16Base64(p.name))", "OffsetInSectors=\(p.firstLBA)",
                  "RewritePartition=False", "TotalSectors=\(p.lastLBA - p.firstLBA + 1)",
                  "Type=\(p.type.uuidString.lowercased())", "UseAllSpace=False"]
        }
        return l.map { $0 + "\r\n" }.joined()
    }

    /// `key=value` of a manifest section (the first section with that name)
    public static func manifestValue(_ manifest: String, section: String, key: String) -> String? {
        var inSection = false
        for raw in manifest.split(whereSeparator: \.isNewline) {     // "\r\n" is one Character
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { if inSection { return nil }; inSection = line == "[\(section)]"; continue }
            if inSection, let eq = line.firstIndex(of: "="), line[..<eq].trimmingCharacters(in: .whitespaces) == key {
                return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // MARK: Block selection

    /// What a partition contributes: every block of it, or only the blocks of allocated NTFS clusters
    /// (`clusterBitmap`, bit n = cluster n, clusters of `clusterSize` bytes from the start of the partition).
    public struct PartitionContent {
        public var offset: UInt64
        public var size: UInt64
        public var clusterSize: UInt64 = 0
        public var clusterBitmap: [UInt8]? = nil
        public init(offset: UInt64, size: UInt64, clusterSize: UInt64 = 0, clusterBitmap: [UInt8]? = nil) {
            self.offset = offset; self.size = size; self.clusterSize = clusterSize; self.clusterBitmap = clusterBitmap
        }
    }

    /// Block indexes `dism /Capture-Ffu` records: the blocks of the primary GPT and of the backup GPT, and of each
    /// partition, NTFS ones (cluster aligned) through their allocation bitmap plus their last sector (backup boot
    /// sector). Sorted, unique. Whole blocks only: like DISM, a disk that is not a multiple of the block size loses its
    /// last, partial block (and the backup GPT in it); apply writes a new backup GPT from the primary one.
    public static func captureBlocks(diskSize: UInt64, sectorSize: UInt64, blockSize: UInt64, gpt: GPT,
                                     partitions: [PartitionContent]) -> [UInt64] {
        var set = IndexSet()
        let nBlocks = diskSize / blockSize
        func add(_ from: UInt64, _ to: UInt64) {      // byte range [from, to)
            guard to > from else { return }
            let a = from / blockSize, b = min((to - 1) / blockSize, nBlocks - 1)
            if a <= b { set.insert(integersIn: Int(a)...Int(b)) }
        }
        // Protective MBR, primary header and entries
        add(0, (gpt.entriesLBA + (UInt64(gpt.entryCount) * UInt64(gpt.entrySize) + sectorSize - 1) / sectorSize) * sectorSize)
        // Backup entries and header (the last sectors of the disk)
        let backupEntries = (UInt64(gpt.entryCount) * UInt64(gpt.entrySize) + sectorSize - 1) / sectorSize
        add(diskSize - (backupEntries + 1) * sectorSize, diskSize)
        for p in partitions {
            if let bm = p.clusterBitmap, p.clusterSize > 0 {
                let clusters = p.size / p.clusterSize
                var c: UInt64 = 0
                while c < clusters {
                    let byte = bm.count > Int(c / 8) ? bm[Int(c / 8)] : 0
                    if byte == 0 && c % 8 == 0 { c += 8; continue }
                    if byte & (1 << UInt8(c % 8)) != 0 {
                        // extend over the run of set bits
                        var e = c + 1
                        while e < clusters, Int(e / 8) < bm.count, bm[Int(e / 8)] & (1 << UInt8(e % 8)) != 0 { e += 1 }
                        add(p.offset + c * p.clusterSize, p.offset + e * p.clusterSize)
                        c = e
                    } else {
                        c += 1
                    }
                }
                add(p.offset + p.size - sectorSize, p.offset + p.size)
            } else {
                add(p.offset, p.offset + p.size)
            }
        }
        return set.map { UInt64($0) }
    }

    // MARK: Apply

    /// `dism /Apply-Ffu` to a drive larger than the image's: the primary header gets the new AlternateLBA and
    /// LastUsableLBA, and a copy of the entry array and a backup header go to the end of the drive.
    /// `force`: also on a drive of the image's own size, when the image could not hold the backup GPT (a partial last
    /// block). Returns (LBA, bytes) writes, or nil when nothing needs to change.
    public static func relocateBackupGPT(primaryHeader h0: [UInt8], entries: [UInt8], sectorSize: UInt64,
                                         diskSize: UInt64, force: Bool = false) -> [(UInt64, [UInt8])]? {
        guard let g = parseGPT(header: h0, entries: entries), h0.count >= Int(sectorSize),
              sectorSize > 0, Int(le(h0, 12, UInt32.self)) <= Int(sectorSize), diskSize / sectorSize > 0 else { return nil }
        let last = diskSize / sectorSize - 1
        guard g.currentLBA == 1, g.alternateLBA != last || force else { return nil }
        let ss = Int(sectorSize)
        let arrBytes = Int(g.entryCount) * Int(g.entrySize)
        let arrSectors = UInt64((arrBytes + ss - 1) / ss)
        guard last > arrSectors + 1, last - arrSectors - 1 > g.firstUsableLBA else { return nil }
        let lastUsable = last - arrSectors - 1
        func header(current: UInt64, alternate: UInt64, entriesLBA: UInt64) -> [UInt8] {
            var h = Array(h0[0..<ss])
            func put(_ v: UInt64, _ at: Int) { for i in 0..<8 { h[at + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }
            put(current, 24); put(alternate, 32); put(lastUsable, 48); put(entriesLBA, 72)
            let hsize = Int(le(h, 12, UInt32.self))
            h.replaceSubrange(16..<20, with: [0, 0, 0, 0])
            let crc = CRC32.checksum(Array(h[0..<hsize]))
            for i in 0..<4 { h[16 + i] = UInt8(crc >> (8 * UInt32(i)) & 0xFF) }
            return h
        }
        var arr = Array(entries[0..<arrBytes])
        arr += [UInt8](repeating: 0, count: Int(arrSectors) * ss - arrBytes)
        return [(1, header(current: 1, alternate: last, entriesLBA: g.entriesLBA)),
                (last - arrSectors, arr),
                (last, header(current: last, alternate: 1, entriesLBA: last - arrSectors))]
    }
}
