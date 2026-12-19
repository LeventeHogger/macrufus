import Foundation

/// drive.c ToggleEsp(DriveIndex, 0), Alt-P: switches the drive's EFI System Partition to Basic Data (or, on MBR, to
/// the FAT type of its boot sector), so that it can be mounted, and back again. The partition's GUID (on MBR, one
/// made of the disk signature and the start offset) is remembered in the ToggleEsp01…08 settings (StoreEspInfo())
/// so that the next Alt-P finds the partition to turn back into an ESP.
///
/// The decision is made here, over a sector reader, so that it can be tested; the helper reads and writes the drive
/// and the GUI writes the settings.
public enum EspToggle {
    /// MAX_ESP_TOGGLE
    public static let maxToggle = 8
    /// "ToggleEsp%02u"
    public static func settingKey(_ i: Int) -> String { String(format: "ToggleEsp%02u", i) }
    public static var settingKeys: [String] { (1...maxToggle).map(settingKey) }

    /// A Windows GUID (Data1, Data2, Data3, Data4[8]), as GuidToString() and StringToGuid() (stdio.c:428-458) see it.
    public struct WinGUID: Equatable, Sendable {
        public var d1: UInt32, d2: UInt16, d3: UInt16, d4: [UInt8]
        public init(d1: UInt32, d2: UInt16, d3: UInt16, d4: [UInt8]) { self.d1 = d1; self.d2 = d2; self.d3 = d3; self.d4 = d4 }
        /// The mixed-endian bytes of a GPT entry
        init(onDisk b: ArraySlice<UInt8>) {
            let s = b.startIndex
            d1 = UInt32(b[s]) | UInt32(b[s + 1]) << 8 | UInt32(b[s + 2]) << 16 | UInt32(b[s + 3]) << 24
            d2 = UInt16(b[s + 4]) | UInt16(b[s + 5]) << 8
            d3 = UInt16(b[s + 6]) | UInt16(b[s + 7]) << 8
            d4 = Array(b[(s + 8)..<(s + 16)])
        }
        /// StringToGuid(): "{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}" (braces optional); anything else is GUID_NULL
        public init(string: String) {
            var s = Substring(string)
            if s.hasPrefix("{") { s = s.dropFirst() }
            let p = s.split(separator: "-", maxSplits: 4, omittingEmptySubsequences: false)
            func hex(_ t: Substring) -> UInt64? { t.isEmpty ? nil : UInt64(t, radix: 16) }
            guard p.count == 5, p[0].count <= 8, p[1].count <= 4, p[2].count <= 4, p[3].count == 4, p[4].count >= 12,
                  let a = hex(p[0]), let b = hex(p[1]), let c = hex(p[2]), let d = hex(p[3]), let e = hex(p[4].prefix(12)) else {
                self.init(d1: 0, d2: 0, d3: 0, d4: [UInt8](repeating: 0, count: 8)); return
            }
            let tail = (0..<6).map { UInt8((e >> (40 - 8 * UInt64($0))) & 0xFF) }
            self.init(d1: UInt32(a), d2: UInt16(b), d3: UInt16(c), d4: [UInt8(d >> 8), UInt8(d & 0xFF)] + tail)
        }
        public var isNull: Bool { d1 == 0 && d2 == 0 && d3 == 0 && d4.allSatisfy { $0 == 0 } }
        /// GuidToString(guid, TRUE)
        public var string: String {
            String(format: "{%08X-%04X-%04X-%02X%02X-", d1, d2, d3, d4[0], d4[1]) + d4[2...].map { String(format: "%02X", $0) }.joined() + "}"
        }
        var onDisk: [UInt8] {
            [UInt8(d1 & 0xFF), UInt8(d1 >> 8 & 0xFF), UInt8(d1 >> 16 & 0xFF), UInt8(d1 >> 24), UInt8(d2 & 0xFF), UInt8(d2 >> 8),
             UInt8(d3 & 0xFF), UInt8(d3 >> 8)] + d4
        }
        /// The GUID ToggleEsp() makes for an MBR partition: Data1 = disk signature, Data4 = the starting offset
        static func mbr(signature: UInt32, offset: UInt64) -> WinGUID {
            WinGUID(d1: signature, d2: 0, d3: 0, d4: (0..<8).map { UInt8((offset >> (8 * UInt64($0))) & 0xFF) })
        }
    }

    /// PARTITION_GENERIC_ESP, PARTITION_MICROSOFT_DATA
    static let espType = WinGUID(string: "{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}")
    static let basicDataType = WinGUID(string: "{EBD0A0A2-B9E5-4433-87C0-68B6B72699C7}")

    /// A sector-aligned write to the drive
    public struct Write: Equatable, Sendable { public let offset: UInt64; public let bytes: [UInt8] }

    public struct Result: Sendable {
        /// uprintf() lines, in order
        public var log: [String] = []
        /// What to write to the drive (IOCTL_DISK_SET_DRIVE_LAYOUT_EX); empty when there is nothing to toggle
        public var writes: [Write] = []
        /// Settings changes (key, value) for StoreEspInfo() / ClearEspInfo()
        public var settings: [(String, String)] = []
        /// The partition (diskNsK number) switched to Basic Data, which Rufus then mounts
        public var mountPartition: Int?
        public var toggled: Bool { !writes.isEmpty }
    }

    public struct LayoutError: Error, CustomStringConvertible { public let description: String }

    struct Entry { var index: Int; var start: UInt64; var guid: WinGUID; var isESP: Bool; var name: String }

    /// ToggleEsp(DriveIndex, 0). `stored` holds the ToggleEsp01…08 values (missing ones empty); `read(offset, count)`
    /// reads whole sectors. Throws when the layout cannot be read (IOCTL_DISK_GET_DRIVE_LAYOUT_EX failed).
    public static func plan(sectorSize ss: Int, stored: [String], read: (UInt64, Int) throws -> [UInt8]) throws -> Result {
        var r = Result()
        let mbr = try read(0, ss)
        guard mbr.count >= 512, mbr[510] == 0x55, mbr[511] == 0xAA else { throw LayoutError(description: "No partition table") }
        let gpt = (0..<4).contains { mbr[0x1BE + 16 * $0 + 4] == 0xEE }
        var stored = stored + [String](repeating: "", count: max(0, maxToggle - stored.count))

        if gpt {
            let h = try read(UInt64(ss), ss)
            guard let primary = GPTHeader(h), primary.valid(h) else { throw LayoutError(description: "Invalid GPT header") }
            // LBAs of a crafted header must not overflow the byte offsets below
            let maxLBA: UInt64 = 1 << 48
            guard primary.entriesLBA < maxLBA, primary.alternateLBA < maxLBA else { throw LayoutError(description: "Invalid GPT header") }
            let entriesBytes = primary.count * primary.entrySize
            let sectors = (entriesBytes + ss - 1) / ss
            var table = try read(primary.entriesLBA * UInt64(ss), sectors * ss)
            guard table.count >= entriesBytes, crc(table[0..<entriesBytes]) == primary.entriesCRC else {
                throw LayoutError(description: "Invalid GPT partition entries")
            }
            var entries: [Entry] = []
            for i in 0..<primary.count {
                let o = i * primary.entrySize
                let type = WinGUID(onDisk: table[o..<(o + 16)])
                if type.isNull { continue }
                let nameBytes = Array(table[(o + 56)..<(o + min(128, primary.entrySize))])
                var units: [UInt16] = []
                for k in stride(from: 0, to: nameBytes.count - 1, by: 2) {
                    let u = UInt16(nameBytes[k]) | UInt16(nameBytes[k + 1]) << 8
                    if u == 0 { break }
                    units.append(u)
                }
                entries.append(Entry(index: i, start: le64(table, o + 32) &* UInt64(ss), guid: WinGUID(onDisk: table[(o + 16)..<(o + 32)]),
                                     isESP: type == espType, name: String(decoding: units, as: UTF16.self)))
            }
            var target: (entry: Entry, type: WinGUID)?
            if let esp = entries.first(where: \.isESP) {
                // ESP -> Basic Data
                r.log.append("ESP name: '\(esp.name)'")
                store(esp.guid.string, in: &stored, result: &r)
                target = (esp, basicDataType)
                r.mountPartition = esp.index + 1
            } else if let (slot, e) = findStored(stored, entries) {
                // Basic Data -> ESP
                r.settings.append((settingKey(slot), ""))
                target = (e, espType)
            }
            guard let target else { r.log.append("No partition to toggle"); return r }
            let o = target.entry.index * primary.entrySize
            table.replaceSubrange(o..<(o + 16), with: target.type.onDisk)
            let entriesCRC = crc(table[0..<entriesBytes])
            r.writes.append(Write(offset: primary.entriesLBA * UInt64(ss), bytes: table))
            r.writes.append(Write(offset: UInt64(ss), bytes: primary.updated(h, entriesCRC: entriesCRC)))
            // The backup header and its entries (SET_DRIVE_LAYOUT rewrites both)
            let bh = try read(primary.alternateLBA * UInt64(ss), ss)
            if let backup = GPTHeader(bh), backup.valid(bh), backup.count == primary.count, backup.entrySize == primary.entrySize,
               backup.entriesLBA < maxLBA {
                r.writes.append(Write(offset: backup.entriesLBA * UInt64(ss), bytes: table))
                r.writes.append(Write(offset: primary.alternateLBA * UInt64(ss), bytes: backup.updated(bh, entriesCRC: entriesCRC)))
            }
            return r
        }

        // MBR: the four primary entries
        let signature = UInt32(mbr[0x1B8]) | UInt32(mbr[0x1B9]) << 8 | UInt32(mbr[0x1BA]) << 16 | UInt32(mbr[0x1BB]) << 24
        var entries: [Entry] = []
        for i in 0..<4 {
            let o = 0x1BE + 16 * i
            let type = mbr[o + 4]
            if type == 0 { continue }
            let start = UInt64(le32(mbr, o + 8)) * UInt64(ss)
            entries.append(Entry(index: i, start: start, guid: .mbr(signature: signature, offset: start), isESP: type == 0xEF, name: ""))
        }
        var target: (entry: Entry, type: UInt8)?
        if let esp = entries.first(where: \.isESP) {
            store(esp.guid.string, in: &stored, result: &r)
            // Default to FAT32 (non LBA), unless the boot sector says FAT12/16/32 (a later offset wins, as in Rufus)
            var type: UInt8 = 0x0b
            if let bs = try? read(esp.start, ss), bs.count >= 512 {
                let magic: [(UInt8, String)] = [(0x0b, "FAT     "), (0x01, "FAT12   "), (0x0e, "FAT16   "), (0x0c, "FAT32   ")]
                for off in [0x36, 0x52] {
                    for (t, m) in magic where Array(bs[off..<(off + 8)]) == Array(m.utf8) { type = t; break }
                }
            }
            target = (esp, type)
            r.mountPartition = esp.index + 1
        } else if let (slot, e) = findStored(stored, entries) {
            r.settings.append((settingKey(slot), ""))
            target = (e, 0xef)
        }
        guard let target else { r.log.append("No partition to toggle"); return r }
        var s0 = mbr
        s0[0x1BE + 16 * target.entry.index + 4] = target.type
        r.writes.append(Write(offset: 0, bytes: s0))
        return r
    }

    /// StoreEspInfo(): the first empty slot, else every value moves down one slot and the last one gets the GUID
    static func store(_ guid: String, in stored: inout [String], result r: inout Result) {
        if let i = stored.prefix(maxToggle).firstIndex(where: \.isEmpty) {
            stored[i] = guid
            r.settings.append((settingKey(i + 1), guid))
            return
        }
        for j in 1..<maxToggle {
            stored[j - 1] = stored[j]
            r.settings.append((settingKey(j), stored[j]))
        }
        stored[maxToggle - 1] = guid
        r.settings.append((settingKey(maxToggle), guid))
    }

    /// The first stored GUID (slot order) that names a partition of the drive, with its slot (info_index,
    /// drive.c:1675), which ClearEspInfo() then clears.
    static func findStored(_ stored: [String], _ entries: [Entry]) -> (Int, Entry)? {
        for (i, s) in stored.prefix(maxToggle).enumerated() {
            let g = WinGUID(string: s)
            if g.isNull { continue }
            if let e = entries.first(where: { $0.guid == g }) { return (i + 1, e) }
        }
        return nil
    }

    struct GPTHeader {
        var size: Int, alternateLBA: UInt64, entriesLBA: UInt64, count: Int, entrySize: Int, entriesCRC: UInt32
        init?(_ h: [UInt8]) {
            guard h.count >= 92, Array(h[0..<8]) == Array("EFI PART".utf8) else { return nil }
            size = Int(le32(h, 12)); alternateLBA = le64(h, 32); entriesLBA = le64(h, 72)
            count = Int(le32(h, 80)); entrySize = Int(le32(h, 84)); entriesCRC = le32(h, 88)
            guard size >= 92, size <= h.count, entrySize >= 128, entrySize % 8 == 0, count > 0, count * entrySize <= 1 << 20 else { return nil }
        }
        func valid(_ h: [UInt8]) -> Bool {
            var c = Array(h[0..<size]); c.replaceSubrange(16..<20, with: [0, 0, 0, 0])
            return CRC32.checksum(c) == le32(h, 16)
        }
        func updated(_ h: [UInt8], entriesCRC: UInt32) -> [UInt8] {
            var n = h
            put32(&n, 88, entriesCRC)
            put32(&n, 16, 0)
            put32(&n, 16, CRC32.checksum(Array(n[0..<size])))
            return n
        }
    }

    static func crc(_ b: ArraySlice<UInt8>) -> UInt32 { CRC32.checksum(Array(b)) }
    static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    static func le64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(le32(b, o)) | UInt64(le32(b, o + 4)) << 32 }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        for k in 0..<4 { b[o + k] = UInt8((v >> (8 * UInt32(k))) & 0xFF) }
    }
}
