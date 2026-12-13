import Foundation

// Pure parts of Rufus' file system formatters (format.c, format_fat32.c, format_ext.c), kept here so that
// they can be tested against values derived from the Rufus source. The helper's FS/ code does the I/O.

/// rufus.c `nb_steps[FS_MAX]`: quick-format steps reported through MSG_218, per file system.
public let rufusNbSteps: [Int] = [5, 5, 12, 1, 10, 1, 1, 1, 1]

/// format.h FP_* bits that format.c FormatPartition() takes (the subset that matters to the formatter).
public enum RufusFormat {
    /// rufus.h LARGE_FAT32_SIZE: "Size at which we need to use fat32format".
    public static let largeFAT32Size: UInt64 = 32 * GB
    /// rufus.h UDF_FORMAT_SPEED (GB/s) and UDF_FORMAT_WARN (s): the UDF duration estimate (rufus.c:3106-3116).
    public static let udfFormatSpeed: Float = 3.1
    public static let udfFormatWarn: UInt32 = 20

    /// format.c FormatPartition(): FAT32 goes through FormatLargeFAT32() above 32 GB, when forced (Alt-L) or
    /// with FP_LARGE_FAT32 (ESP). `diskSize` is SelectedDrive.DiskSize (the whole drive, not the partition).
    public static func usesLargeFAT32(fs: FileSystemType, diskSize: UInt64, forceLargeFAT32: Bool, flagLargeFAT32: Bool) -> Bool {
        fs == .fat32 && (diskSize > largeFAT32Size || forceLargeFAT32 || flagLargeFAT32)
    }

    /// rufus.c: the UDF formatting time estimate shown with MSG_220 (0:00 when below the warning threshold).
    public static func udfDuration(diskSize: UInt64) -> (mins: UInt32, secs: UInt32) {
        var secs = UInt32(Float(Double(diskSize) / 1073741824.0) / udfFormatSpeed)
        guard secs > udfFormatWarn else { return (0, 0) }
        let mins = secs / 60
        secs -= mins * 60
        return (mins, secs)
    }
}

// MARK: - Large FAT32 (format_fat32.c)

public struct LargeFAT32Geometry: Equatable, Sendable {
    public var bytesPerSector: UInt32
    public var sectorsPerCluster: UInt32
    public var reservedSectors: UInt32
    public var numFATs: UInt32 = 2
    public var fatSize: UInt32
    public var totalSectors: UInt32
    public var hiddenSectors: UInt32
    public var sectorsPerTrack: UInt16 = 63
    public var heads: UInt16 = 255
    public var backupBootSector: UInt32 = 6
    public var clusterCount: UInt64
    /// FSInfo dFree_Count (cluster 2 holds the root directory)
    public var freeCount: UInt32 { UInt32(truncatingIfNeeded: clusterCount - 1) }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case tooSmall, tooBig, tooManyClusters, tooFewClusters, fatTooSmall
        public var description: String {
            switch self {
            case .tooSmall: return "This drive is too small for FAT32 - there must be at least 64K clusters"
            case .tooBig: return "This drive is too big for FAT32 - max 2TB supported"
            case .tooManyClusters: return "This drive has more than 2^28 clusters, try to specify a larger cluster size or use the default"
            case .tooFewClusters: return "FAT32 must have at least 65536 clusters, try to specify a smaller cluster size or use the default"
            case .fatTooSmall: return "This drive is too big for large FAT32 format"
            }
        }
    }

    /// format_fat32.c default cluster size ("support.microsoft.com/en-us/help/140365").
    public static func defaultClusterSize(partitionLength: UInt64) -> UInt32 {
        switch partitionLength {
        case ..<(64 * MB): return 512
        case ..<(128 * MB): return 1024
        case ..<(256 * MB): return 2048
        case ..<(8 * GB): return 4096
        case ..<(16 * GB): return 8192
        case ..<(32 * GB): return 16384
        case ..<(2 * TB): return 32768
        default: return 65536
        }
    }

    /// GetFATSizeSectors()
    public static func fatSizeSectors(diskSize: UInt64, reservedSecCnt: UInt64, secPerClus: UInt64, numFATs: UInt64,
                                      bytesPerSect: UInt64) -> UInt32 {
        let numerator = diskSize - reservedSecCnt + 2 * secPerClus
        let denominator = secPerClus * bytesPerSect / 4 + numFATs
        return UInt32(truncatingIfNeeded: numerator / denominator + 1)
    }

    /// The computations of FormatLargeFAT32(), in the same order and with the same checks.
    public static func compute(partitionOffset: UInt64, partitionLength: UInt64, bytesPerSector: UInt32,
                               clusterSize: UInt32) throws -> LargeFAT32Geometry {
        let bps = UInt64(max(bytesPerSector, 512))
        let qTotalSectors = partitionLength / bps
        if qTotalSectors < 65536 { throw Failure.tooSmall }
        if qTotalSectors >= 0xFFFF_FFFF { throw Failure.tooBig }
        let cluster = clusterSize == 0 ? defaultClusterSize(partitionLength: partitionLength) : clusterSize
        let spc = UInt64(cluster) / bps
        // MacRufus deviation: Rufus divides by a SectorsPerCluster of 0 (a cluster smaller than a sector) and keeps
        // going with a BYTE bSecPerClus that wrapped (over 128 sectors); both are refused with the cluster count
        // checks' own messages instead.
        if spc == 0 { throw Failure.tooManyClusters }
        if spc > 128 { throw Failure.tooFewClusters }
        let total = UInt32(partitionLength / bps)
        // NB: Rufus passes pFAT32BootSect->wRsvdSecCnt, which is still 0 (calloc) at this point.
        let fatSize = fatSizeSectors(diskSize: UInt64(total), reservedSecCnt: 0, secPerClus: spc, numFATs: 2, bytesPerSect: bps)
        // Reserved sectors so that the data region starts on a MB boundary
        var systemArea = 32 + 2 * UInt64(fatSize)
        let align = MB / bps
        systemArea = (systemArea + align - 1) / align * align
        let reserved = systemArea - 2 * UInt64(fatSize)
        // A system area past the end leaves no user area (Rufus' DWORD subtraction would wrap)
        guard UInt64(total) >= systemArea else { throw Failure.tooFewClusters }
        let userArea = UInt64(total) - systemArea
        let clusterCount = userArea / spc
        if clusterCount > 0x0FFF_FFFF { throw Failure.tooManyClusters }
        if clusterCount < 65536 { throw Failure.tooFewClusters }
        let fatNeeded = (clusterCount * 4 + bps - 1) / bps
        if fatNeeded > UInt64(fatSize) { throw Failure.fatTooSmall }
        return LargeFAT32Geometry(bytesPerSector: UInt32(bps), sectorsPerCluster: UInt32(spc),
                                  reservedSectors: UInt32(UInt16(truncatingIfNeeded: reserved)), fatSize: fatSize,
                                  totalSectors: total, hiddenSectors: UInt32(truncatingIfNeeded: partitionOffset / bps),
                                  clusterCount: clusterCount)
    }

    /// The boot sector (FAT_BOOTSECTOR32 + signatures), with the "NO NAME" label Rufus writes.
    public func bootSector(volumeID: UInt32) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(bytesPerSector))
        func put16(_ o: Int, _ v: UInt16) { FormatEx.put16(&b, o, v) }
        func put32(_ o: Int, _ v: UInt32) { FormatEx.put32(&b, o, v) }
        b[0] = 0xEB; b[1] = 0x58; b[2] = 0x90
        b.replaceSubrange(3..<11, with: Array("MSWIN4.1".utf8))
        put16(11, UInt16(bytesPerSector))
        b[13] = UInt8(truncatingIfNeeded: sectorsPerCluster)
        put16(14, UInt16(truncatingIfNeeded: reservedSectors))
        b[16] = UInt8(numFATs)
        b[21] = 0xF8
        put16(24, sectorsPerTrack)
        put16(26, heads)
        put32(28, hiddenSectors)
        put32(32, totalSectors)
        put32(36, fatSize)
        put32(44, 2)                      // dRootClus
        put16(48, 1)                      // wFSInfo
        put16(50, UInt16(backupBootSector))
        b[64] = 0x80                      // bDrvNum
        b[66] = 0x29                      // bBootSig
        put32(67, volumeID)
        b.replaceSubrange(71..<82, with: Array("NO NAME    ".utf8))
        b.replaceSubrange(82..<90, with: Array("FAT32   ".utf8))
        FormatEx.bootSignature(&b)
        return b
    }

    /// The FSInfo sector, after Rufus' "Fix up the FSInfo sector".
    public func fsInfoSector() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(bytesPerSector))
        func put32(_ o: Int, _ v: UInt32) { FormatEx.put32(&b, o, v) }
        put32(0, 0x4161_5252)
        put32(484, 0x6141_7272)
        put32(488, freeCount)
        put32(492, 3)
        put32(508, 0xAA55_0000)
        return b
    }

    /// The first sector of each FAT: media/EOC for clusters 0 and 1, end of chain for the root directory.
    public func firstFATSector() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(bytesPerSector))
        for (i, x) in [UInt32(0x0FFF_FFF8), 0x0FFF_FFFF, 0x0FFF_FFFF].enumerated() { FormatEx.put32(&b, i * 4, x) }
        return b
    }

    /// Sector of the root directory (cluster 2).
    public var rootDirSector: UInt64 { UInt64(reservedSectors) + UInt64(numFATs) * UInt64(fatSize) }
}

/// format_fat32.c GetVolumeID(): DOS-style serial from the local time (16-bit wrap-around like the WORDs).
public func fatVolumeID(_ date: Date = Date(), calendar: Calendar = .current) -> UInt32 {
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
    let ms = UInt16((c.nanosecond ?? 0) / 1_000_000)
    var lo = UInt16(c.day!) &+ (UInt16(c.month!) << 8)
    let tmp = (ms / 10) &+ (UInt16(c.second!) << 8)
    lo = lo &+ tmp
    var hi = UInt16(c.minute!) &+ (UInt16(c.hour!) << 8)
    hi = hi &+ UInt16(c.year!)
    return UInt32(lo) &+ (UInt32(hi) << 16)
}

/// A FAT directory entry for the volume label (ATTR_VOLUME_ID), as Windows' SetVolumeLabel() creates it.
public func fatVolumeLabelEntry(_ label: String, date: Date = Date(), calendar: Calendar = .current) -> [UInt8] {
    var e = [UInt8](repeating: 0x20, count: 11)
    for (i, b) in Array(label.utf8.prefix(11)).enumerated() { e[i] = b }
    e += [UInt8](repeating: 0, count: 21)
    e[11] = 0x08
    let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    let time = UInt16(c.hour! << 11 | c.minute! << 5 | c.second! / 2)
    let day = UInt16(max(0, c.year! - 1980) << 9 | c.month! << 5 | c.day!)
    e[22] = UInt8(time & 0xFF); e[23] = UInt8(time >> 8)
    e[24] = UInt8(day & 0xFF); e[25] = UInt8(day >> 8)
    return e
}

/// NTFSFormatter's fallback for drives without 512-byte sectors: the mkntfs (NTFS-3G) command line equivalent to
/// FormatEx(NTFS): Windows' BPB geometry (hidden sectors = partition offset, 63 sectors/track, 255 heads), quick
/// or full (zeroing) format, label and, unless file
/// indexing is enabled, FILE_ATTRIBUTE_NOT_CONTENT_INDEXED on the root (FormatThread's "Disabling file
/// indexing..."). Compression is not mkntfs' -C: EnableVolumeCompression() runs after the format.
extension FormatExNTFS {
    public static func mkntfsArguments(device: String, offset: UInt64, sectorSize: UInt64, clusterSize: UInt32,
                                       label: String, quick: Bool, disableIndexing: Bool) -> [String] {
        var a = ["mkntfs", "-F", "-v"]
        if quick { a.append("-f") }
        a += ["-s", "\(sectorSize)", "-p", "\(offset / sectorSize)", "-H", "255", "-S", "63"]
        if clusterSize != 0 { a += ["-c", "\(clusterSize)"] }
        if !label.isEmpty { a += ["-L", label] }
        if disableIndexing { a.append("-I") }
        return a + [device]
    }
}

/// format_ext.c FormatExtFs() rules that do not need the file system.
public enum FormatExtFs {
    /// Rufus 4.16 creates ext2 and ext3 only: ext4 (and anything else) falls back to ext3 with a log line.
    public static func effectiveName(_ fs: FileSystemType) -> (name: String, note: String?) {
        switch fs {
        case .ext2: return ("ext2", nil)
        case .ext3: return ("ext3", nil)
        case .ext4: return ("ext3", "ext4 file system is not supported, defaulting to ext3")
        default: return ("ext3", "Invalid ext file system version requested, defaulting to ext3")
        }
    }
}
