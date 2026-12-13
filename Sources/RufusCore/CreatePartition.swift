import Foundation

/// Port of Rufus drive.c CreatePartition(): the partition plan plus the on-disk MBR / GPT that
/// IOCTL_DISK_CREATE_DISK + IOCTL_DISK_SET_DRIVE_LAYOUT_EX would produce.
public struct RufusPartitionPlan: Sendable, Equatable {
    /// format.h XP_* extra partitions
    public struct Extra: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let esp = Extra(rawValue: 0x01)
        public static let uefiNTFS = Extra(rawValue: 0x02)
        public static let compat = Extra(rawValue: 0x04)
        public static let msr = Extra(rawValue: 0x10)
        public static let persistence = Extra(rawValue: 0x20)
    }

    public struct Partition: Sendable, Equatable {
        public var name: String
        public var offset: UInt64
        public var size: UInt64
        public var mbrType: UInt8 = 0
        public var bootIndicator = false
        public var gptType = ""
        public var gptAttributes: UInt64 = 0
    }

    public static let espName = "EFI System Partition"
    public static let msrName = "Microsoft Reserved Partition"
    public static let mainName = "Main Data Partition"
    public static let persistenceName = "Linux Persistence"
    public static let uefiNTFSName = "UEFI:NTFS"
    public static let compatName = "BIOS Compatibility"

    // GPT partition types (Windows' PARTITION_* GUIDs)
    public static let microsoftData = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    public static let genericESP = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
    public static let linuxData = "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
    public static let microsoftReserved = "E3C9E316-0B5C-4DB8-817D-F92DF00215AE"
    public static let noDriveLetter: UInt64 = 0x8000_0000_0000_0000   // GPT_BASIC_DATA_ATTRIBUTE_NO_DRIVE_LETTER

    public static let mbrUEFIMarker: UInt32 = 0x4946_4555             // MBR_UEFI_MARKER ('UEFI')
    public static let extraPartitionType: UInt8 = 0xEA                // RUFUS_EXTRA_PARTITION_TYPE
    public static let maxISOToESPSize: UInt64 = 1 * GB                // MAX_ISO_TO_ESP_SIZE
    public static let maxSectorsToClear: UInt64 = 8 * MB / 512        // MAX_SECTORS_TO_CLEAR
    public static let mbrMaxSectors: UInt64 = 1 << 32                 // what an MBR entry can address

    public var style: PartitionStyle
    public var diskSize: UInt64
    public var sectorSize: UInt64
    public var partitions: [Partition]
    /// partition_index[]: PI_MAIN, PI_ESP, PI_CASPER, PI_UEFI_NTFS
    public var mainIndex = 0
    public var espIndex: Int?
    public var casperIndex: Int?
    public var uefiNTFSIndex: Int?

    public var main: Partition { partitions[mainIndex] }

    public struct Failure: Error, CustomStringConvertible { public let description: String }

    /// - Parameters mirror the globals CreatePartition() reads. `sectorsPerTrack` is the drive geometry
    ///   (63 for USB media on Windows); `clusterSize` is the cluster combo's value (0 = default).
    public static func compute(style: PartitionStyle, fileSystem: FileSystemType, bootable: Bool,
                               extra: Extra, diskSize: UInt64, sectorSize: UInt64, sectorsPerTrack: UInt64 = 63,
                               clusterSize: UInt64, oldBIOSFixes: Bool, writeAsESP: Bool,
                               persistenceSize: UInt64, uefiNTFSSize: UInt64) throws -> RufusPartitionPlan {
        func ceilAlign(_ v: UInt64, _ a: UInt64) -> UInt64 { (v + a - 1) / a * a }
        func floorAlign(_ v: UInt64, _ a: UInt64) -> UInt64 { v / a * a }
        let bytesPerTrack = sectorsPerTrack * sectorSize
        let espSize: UInt64 = 260 * MB
        let cs = clusterSize == 0 ? 0x200 : clusterSize
        var extra = extra
        var plan = RufusPartitionPlan(style: style, diskSize: diskSize, sectorSize: sectorSize, partitions: [])
        // "Nothing to do": the file system covers the whole drive (partition_index[PI_MAIN] = 0, offset 0)
        guard style != .sfd else {
            plan.partitions = [Partition(name: mainName, offset: 0, size: diskSize)]
            return plan
        }

        var parts: [Partition] = []
        var nextOffset: UInt64
        if style == .gpt || !oldBIOSFixes {
            nextOffset = 1 * MB
        } else {
            nextOffset = ceilAlign(bytesPerTrack, cs) * 2
        }
        func alignNext(_ p: Partition) -> UInt64 {
            var o = ceilAlign(p.offset + p.size, bytesPerTrack)
            if cs % sectorSize == 0 { o = floorAlign(o, cs) }
            return o
        }
        // ESP up front: Rufus does this on fixed media or Windows 10 1703+ (i.e. on every supported Windows)
        if extra.contains(.esp) {
            let p = Partition(name: espName, offset: nextOffset, size: espSize)
            plan.espIndex = parts.count
            parts.append(p)
            nextOffset = alignNext(p)
            extra.remove(.esp)
        }
        if extra.contains(.msr) {
            let p = Partition(name: msrName, offset: nextOffset, size: 128 * MB)
            parts.append(p)
            nextOffset = alignNext(p)
            extra.remove(.msr)
        }
        plan.mainIndex = parts.count
        parts.append(Partition(name: writeAsESP ? espName : mainName, offset: nextOffset, size: 0))
        let mi = plan.mainIndex

        if extra.contains(.persistence) {
            plan.casperIndex = parts.count
            parts.append(Partition(name: persistenceName, offset: 0, size: ceilAlign(persistenceSize, bytesPerTrack)))
        }
        if extra.contains(.esp) {
            plan.espIndex = parts.count
            parts.append(Partition(name: espName, offset: 0, size: ceilAlign(espSize, bytesPerTrack)))
        } else if extra.contains(.uefiNTFS) {
            plan.uefiNTFSIndex = parts.count
            parts.append(Partition(name: uefiNTFSName, offset: 0, size: ceilAlign(uefiNTFSSize, bytesPerTrack)))
        } else if extra.contains(.compat) {
            parts.append(Partition(name: compatName, offset: 0, size: bytesPerTrack))
        }

        // Extra partitions from the end, track aligned
        var lastOffset = diskSize
        if style == .gpt { lastOffset -= 33 * sectorSize }
        // MBR entries hold 32-bit sector numbers: Windows only lays MBR partitions out within the first 2^32 sectors
        // (MSG_134: "Rufus can only create a partition up to 2 TB on this media")
        if style == .mbr { lastOffset = min(lastOffset, RufusPartitionPlan.mbrMaxSectors * sectorSize) }
        var i = parts.count - 1
        while i > mi {
            guard parts[i].size < lastOffset else { throw Failure(description: "Disk too small") }
            parts[i].offset = floorAlign(lastOffset - parts[i].size, bytesPerTrack)
            lastOffset = parts[i].offset
            i -= 1
        }
        guard lastOffset > parts[mi].offset else { throw Failure(description: "Error: Invalid \(parts[mi].name) size") }
        var mainSize = lastOffset - parts[mi].offset
        if writeAsESP { mainSize = min(mainSize, maxISOToESPSize) }
        parts[mi].size = floorAlign(mainSize, bytesPerTrack)
        if cs % sectorSize == 0 { parts[mi].size = floorAlign(parts[mi].size, cs) }
        guard parts[mi].size > 0 else { throw Failure(description: "Error: Invalid \(parts[mi].name) size") }

        for j in parts.indices {
            let n = parts[j].name
            if style == .mbr {
                if j == mi {
                    parts[j].bootIndicator = bootable
                    switch fileSystem {
                    case .fat16: parts[j].mbrType = 0x0E
                    case .ntfs, .exfat, .udf, .refs: parts[j].mbrType = 0x07
                    case .ext2, .ext3, .ext4: parts[j].mbrType = 0x83
                    case .fat32: parts[j].mbrType = 0x0C
                    }
                }
                if n == espName || n == uefiNTFSName { parts[j].mbrType = 0xEF }
                else if n == persistenceName { parts[j].mbrType = 0x83 }
                else if n == compatName { parts[j].mbrType = extraPartitionType }
            } else {
                switch n {
                case uefiNTFSName:
                    // Not declared as ESP: the Windows installer can't handle two ESPs
                    parts[j].gptType = microsoftData
                    parts[j].gptAttributes = noDriveLetter
                case espName: parts[j].gptType = genericESP
                case persistenceName: parts[j].gptType = linuxData
                case msrName: parts[j].gptType = microsoftReserved
                default: parts[j].gptType = microsoftData
                }
            }
        }
        plan.partitions = parts
        return plan
    }

    /// The uprintf() line CreatePartition() logs for each partition (drive.c:2460-2463: English units, copy_to_log).
    public func logLine(_ p: Partition) -> String {
        "● Creating \(p.name)\(p.name.contains("Partition") ? "" : " Partition") (offset: \(p.offset), size: \(SizeUnits.english.format(p.size)))"
    }

    // MARK: On-disk tables

    /// MBR sector as written by IOCTL_DISK_CREATE_DISK + SET_DRIVE_LAYOUT (boot code area left zeroed:
    /// ClearMBRGPT() zeroed it, WriteMBR() fills it afterwards).
    public func mbrSector(signature: UInt32) -> Data {
        var s = [UInt8](repeating: 0, count: Int(sectorSize))
        withUnsafeBytes(of: signature.littleEndian) { s.replaceSubrange(0x1B8...0x1BB, with: $0) }
        for (i, p) in partitions.prefix(4).enumerated() {
            let e = PartitionTable.mbrEntry(boot: p.bootIndicator, type: p.mbrType,
                                             lba: p.offset / sectorSize, sectors: p.size / sectorSize)
            s.replaceSubrange((0x1BE + i * 16)..<(0x1BE + i * 16 + 16), with: e)
        }
        s[510] = 0x55; s[511] = 0xAA
        return Data(s)
    }

    /// GPT: (LBA 0…33 with the protective MBR, last 33 sectors). Windows always writes a 128-entry array.
    public func gptAreas(diskGUID: UUID, partGUIDs: [UUID]) -> (primary: Data, backup: Data) {
        let ss = Int(sectorSize)
        let lastLBA = diskSize / sectorSize - 1
        let entrySize = 128, entryCount = 128
        let entriesSectors = (entryCount * entrySize + ss - 1) / ss
        var entries = [UInt8](repeating: 0, count: entryCount * entrySize)
        for (i, p) in partitions.enumerated() {
            var e = [UInt8](repeating: 0, count: entrySize)
            e.replaceSubrange(0..<16, with: PartitionTable.guidBytes(UUID(uuidString: p.gptType)!))
            e.replaceSubrange(16..<32, with: PartitionTable.guidBytes(partGUIDs[i]))
            let first = p.offset / sectorSize, last = (p.offset + p.size) / sectorSize - 1
            withUnsafeBytes(of: first.littleEndian) { e.replaceSubrange(32..<40, with: $0) }
            withUnsafeBytes(of: last.littleEndian) { e.replaceSubrange(40..<48, with: $0) }
            withUnsafeBytes(of: p.gptAttributes.littleEndian) { e.replaceSubrange(48..<56, with: $0) }
            for (j, c) in p.name.utf16.prefix(36).enumerated() { e[56 + j * 2] = UInt8(c & 0xFF); e[57 + j * 2] = UInt8(c >> 8) }
            entries.replaceSubrange((i * entrySize)..<((i + 1) * entrySize), with: e)
        }
        let entriesCRC = CRC32.checksum(entries)
        func header(current: UInt64, backup: UInt64, entriesLBA: UInt64) -> [UInt8] {
            var h = [UInt8](repeating: 0, count: ss)
            h.replaceSubrange(0..<8, with: Array("EFI PART".utf8))
            h.replaceSubrange(8..<12, with: [0x00, 0x00, 0x01, 0x00])
            withUnsafeBytes(of: UInt32(92).littleEndian) { h.replaceSubrange(12..<16, with: $0) }
            withUnsafeBytes(of: current.littleEndian) { h.replaceSubrange(24..<32, with: $0) }
            withUnsafeBytes(of: backup.littleEndian) { h.replaceSubrange(32..<40, with: $0) }
            // StartingUsableOffset = 34 sectors, UsableLength = DiskSize - (34 + 33) sectors
            let firstUsable: UInt64 = 34, lastUsable = lastLBA - 33
            withUnsafeBytes(of: firstUsable.littleEndian) { h.replaceSubrange(40..<48, with: $0) }
            withUnsafeBytes(of: lastUsable.littleEndian) { h.replaceSubrange(48..<56, with: $0) }
            h.replaceSubrange(56..<72, with: PartitionTable.guidBytes(diskGUID))
            withUnsafeBytes(of: entriesLBA.littleEndian) { h.replaceSubrange(72..<80, with: $0) }
            withUnsafeBytes(of: UInt32(entryCount).littleEndian) { h.replaceSubrange(80..<84, with: $0) }
            withUnsafeBytes(of: UInt32(entrySize).littleEndian) { h.replaceSubrange(84..<88, with: $0) }
            withUnsafeBytes(of: entriesCRC.littleEndian) { h.replaceSubrange(88..<92, with: $0) }
            let crc = CRC32.checksum(Array(h[0..<92]))
            withUnsafeBytes(of: crc.littleEndian) { h.replaceSubrange(16..<20, with: $0) }
            return h
        }
        var pmbr = [UInt8](repeating: 0, count: ss)
        var pe = [UInt8](repeating: 0, count: 16)
        pe[2] = 0x02; pe[4] = 0xEE; pe[5] = 0xFF; pe[6] = 0xFF; pe[7] = 0xFF
        withUnsafeBytes(of: UInt32(1).littleEndian) { pe.replaceSubrange(8..<12, with: $0) }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: min(lastLBA, 0xFFFF_FFFF)).littleEndian) { pe.replaceSubrange(12..<16, with: $0) }
        pmbr.replaceSubrange(0x1BE..<0x1CE, with: pe)
        pmbr[510] = 0x55; pmbr[511] = 0xAA
        var primary = pmbr + header(current: 1, backup: lastLBA, entriesLBA: 2) + entries
        primary += [UInt8](repeating: 0, count: entriesSectors * ss - entries.count)
        var backup = entries + [UInt8](repeating: 0, count: entriesSectors * ss - entries.count)
        backup += header(current: lastLBA, backup: 1, entriesLBA: lastLBA - UInt64(entriesSectors))
        return (Data(primary), Data(backup))
    }
}

extension RufusPartitionPlan.Extra {
    /// The XP_* set FormatThread() (format.c) computes before touching the drive.
    public static func forJob(_ job: FormatJob, report r: ImgReport, windowsToGo: Bool = false) -> Self {
        var x: Self = []
        if job.bootType == .image && !job.writeAsImage && r.hasPersistence && job.persistenceSize > 0 {
            x.insert(.persistence)
        }
        // Every GPT disk Windows runs from must have an MSR
        if windowsToGo && job.targetType == .uefi && job.partitionStyle == .gpt {
            x.formUnion([.esp, .msr])
        } else if (job.bootType == .image && r.isEFIBootable && (job.fileSystem == .ntfs || job.fileSystem == .exfat))
                    || job.bootType == .uefiNTFS {
            x.insert(.uefiNTFS)
            // …but not for a Windows installer targeting BIOS without dual BIOS+UEFI boot
            if job.bootType == .image && r.hasBootmgrBIOS && !windowsToGo && job.targetType == .bios && !job.allowDualUEFIBIOS {
                x.remove(.uefiNTFS)
            }
        }
        if job.oldBIOSFixes { x.insert(.compat) }
        return x
    }
}
