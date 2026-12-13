import Foundation

/// fmifs.dll FormatEx() with "FAT", "FAT32" and "exFAT", as format.c FormatNative() calls it on a removable drive.
/// The layout rules, limits and the sectors written were measured on volumes that Windows 11 (build 26100) formatted
/// in WinPE (512-byte sectors, 255 heads, 63 sectors per track); every number in FormatExTests comes from one of them.
public enum FormatEx {
    /// The FormatExCallback() commands that end a FormatEx() call without a file system.
    public enum Failure: Error, Equatable, Sendable {
        /// FCC_CLUSTER_SIZE_TOO_SMALL: more clusters than the file system allows.
        case clusterSizeTooSmall
        /// FCC_CLUSTER_SIZE_TOO_BIG: fewer clusters than the file system needs.
        case clusterSizeTooBig
        /// FCC_BAD_LABEL, after the first FCC_STRUCTURE_PROGRESS.
        case badLabel
        /// FCC_DONE with FALSE (exFAT with too few clusters).
        case notDone
        /// FCC_VOLUME_TOO_SMALL: no cluster size leaves room for a single cluster (FAT12 under about 20 KB).
        case volumeTooSmall
    }

    public static let oemName = Array("MSDOS5.0".utf8)
    /// The drive geometry Windows reports for USB drives (IOCTL_DISK_GET_DRIVE_GEOMETRY).
    public static let sectorsPerTrack: UInt16 = 63
    public static let heads: UInt16 = 255
    public static let mediaDescriptor: UInt8 = 0xF8
    public static let driveNumber: UInt8 = 0x80

    // MARK: - Volume serial number

    /// FILETIME (100 ns since 1601-01-01 UTC) of a date.
    public static func fileTime(_ date: Date) -> UInt64 {
        UInt64(max(0, (date.timeIntervalSince1970 + 11_644_473_600) * 10_000_000))
    }

    /// The volume serial number of FAT, FAT32 and exFAT volumes: the low half of the system time as a FILETIME,
    /// mixed by adding each of its bytes in turn and rotating right by 2.
    public static func volumeSerial(fileTime: UInt64) -> UInt32 {
        var r = UInt32(truncatingIfNeeded: fileTime)
        for i in 0..<4 {
            r &+= (r >> (8 * UInt32(i))) & 0xFF
            r = (r >> 2) | (r << 30)
        }
        return r
    }

    // MARK: - FAT12/FAT16/FAT32 layout

    public struct FATLayout: Equatable, Sendable {
        public var fatBits: Int
        public var bytesPerSector: UInt32
        public var sectorsPerCluster: UInt32
        public var reservedSectors: UInt32
        public var fatSectors: UInt32
        public var rootEntries: UInt32
        /// The partition's sectors (BPB_TotSec16/32).
        public var totalSectors: UInt32
        public var clusterCount: UInt32

        public var rootSectors: UInt32 { rootEntries * 32 / bytesPerSector }
        /// First sector of the data area (cluster 2).
        public var dataStart: UInt32 { reservedSectors + 2 * fatSectors + rootSectors }
        public var clusterBytes: UInt32 { sectorsPerCluster * bytesPerSector }
    }

    /// FAT32 needs at least this many clusters, or the cluster size is too big.
    public static let fat32MinClusters: UInt64 = 65527
    /// FAT32 allows at most this many clusters, or the cluster size is too small.
    public static let fat32MaxClusters: UInt64 = 4_177_920
    /// "FAT" takes FAT16 up to this many clusters (a few more than the FAT specification's 65524).
    public static let fat16MaxClusters: UInt64 = 65526
    /// "FAT" on a partition under 16 MB keeps FAT12 when an explicit cluster size leaves at most this many clusters;
    /// with more it sizes the FAT for 16-bit entries, and still writes FAT12 if that leaves fewer than 4085.
    static let fat12ExplicitMaxClusters: UInt64 = 4077
    static let fat12MaxClusters: UInt64 = 4084

    /// Default FAT32 cluster size for FormatEx(ClusterSize = 0), by partition size.
    public static func fat32DefaultClusterSize(partitionSize b: UInt64) -> UInt32 {
        switch b {
        case ...(64 * MB): return 512
        case ...(128 * MB): return 1024
        case ...(256 * MB): return 2048
        case ..<(8 * GB): return 4096
        case ..<(16 * GB): return 8192
        case ..<(32 * GB): return 16384
        default: return 32768
        }
    }

    /// The layout FormatEx("FAT"/"FAT32") picks for a partition, or the callback that refuses it.
    /// `clusterSize` 0 is the default.
    public static func fatLayout(fs: FileSystemType, partitionSize: UInt64, sectorSize: UInt32 = 512,
                                 clusterSize: UInt32) throws -> FATLayout {
        let bps = UInt64(sectorSize)
        let ts = partitionSize / bps
        if fs == .fat32 {
            let cs = clusterSize == 0 ? fat32DefaultClusterSize(partitionSize: ts * bps) : clusterSize
            guard cs <= 65536 else { throw Failure.clusterSizeTooBig }
            let spc = try sectorsPerCluster(cs, bps)
            // Fewer sectors than the reserved ones: too few clusters, whatever the cluster size
            guard ts > 32 else { throw Failure.clusterSizeTooBig }
            // The FAT is sized for the clusters behind 32 reserved sectors, then the data area is aligned to 4 MB
            // (partition-relative) and the reserved sectors take what the final FAT does not.
            let fz0 = ceilDiv(((ts - 32) / spc + 2) * 4, bps)
            let data = alignUp(32 + 2 * fz0, 4 * MB / bps)
            guard data < ts else { throw Failure.clusterSizeTooBig }
            let clusters = (ts - data) / spc
            let fz = ceilDiv((clusters + 2) * 4, bps)
            if clusters < fat32MinClusters { throw Failure.clusterSizeTooBig }
            if clusters > fat32MaxClusters { throw Failure.clusterSizeTooSmall }
            return FATLayout(fatBits: 32, bytesPerSector: sectorSize, sectorsPerCluster: UInt32(spc),
                             reservedSectors: UInt32(data - 2 * fz), fatSectors: UInt32(fz), rootEntries: 0,
                             totalSectors: UInt32(ts), clusterCount: UInt32(clusters))
        }
        let rootSectors = 512 * 32 / bps
        // The smallest FAT that holds the clusters it leaves, with the data area aligned to 4 KB
        // The FAT a size needs shrinks as the FAT grows, so the smallest that fits is found by bisection (counting
        // up took billions of steps on a partition of terabytes)
        func fit(_ bits: UInt64, _ spc: UInt64) -> (fz: UInt64, data: UInt64, clusters: UInt64) {
            func at(_ fz: UInt64) -> (need: UInt64, data: UInt64, clusters: UInt64) {
                let data = alignUp(1 + 2 * fz + rootSectors, max(4096 / bps, 1))
                let clusters = data < ts ? (ts - data) / spc : 0
                return (ceilDiv(ceilDiv((clusters + 2) * bits, 8), bps), data, clusters)
            }
            var lo: UInt64 = 1, hi = max(at(1).need, 1)
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if at(mid).need <= mid { hi = mid } else { lo = mid + 1 }
            }
            let r = at(lo)
            return (lo, r.data, r.clusters)
        }
        func layout(_ bits: Int, _ spc: UInt64, _ f: (fz: UInt64, data: UInt64, clusters: UInt64)) throws -> FATLayout {
            // A FAT12 volume whose FAT, root directory and alignment leave no cluster cannot hold a file: refused,
            // as a cluster size too big when a smaller one leaves room, else as a volume too small
            // (FCC_VOLUME_TOO_SMALL). Rufus never lists a drive under 8 MB, so what FormatEx does here was not measured
            guard f.clusters > 0 else { throw fit(12, 1).clusters > 0 ? Failure.clusterSizeTooBig : Failure.volumeTooSmall }
            return FATLayout(fatBits: bits, bytesPerSector: sectorSize, sectorsPerCluster: UInt32(spc),
                      reservedSectors: UInt32(f.data - 2 * f.fz - rootSectors), fatSectors: UInt32(f.fz),
                      rootEntries: 512, totalSectors: UInt32(ts), clusterCount: UInt32(f.clusters))
        }
        let small = ts * bps < 16 * MB
        if clusterSize == 0 {
            // The smallest cluster that fits FAT12 (under 16 MB) or FAT16
            var spc: UInt64 = 1
            while spc <= 128 {
                if small {
                    let f = fit(12, spc)
                    if f.clusters <= fat12MaxClusters { return try layout(12, spc, f) }
                } else {
                    let f = fit(16, spc)
                    if f.clusters <= 65524 { return try layout(16, spc, f) }
                }
                spc *= 2
            }
            throw Failure.clusterSizeTooSmall
        }
        guard clusterSize <= 65536 else { throw Failure.clusterSizeTooBig }
        let spc = try sectorsPerCluster(clusterSize, bps)
        if small {
            let f = fit(12, spc)
            if f.clusters <= fat12ExplicitMaxClusters { return try layout(12, spc, f) }
        }
        let f = fit(16, spc)
        if f.clusters < 4085 {
            if small { return try layout(12, spc, f) }
            throw Failure.clusterSizeTooBig
        }
        if f.clusters > fat16MaxClusters { throw Failure.clusterSizeTooSmall }
        return try layout(16, spc, f)
    }

    // MARK: - FAT structures

    /// The boot sector (BPB, extended BPB, Windows' boot code). The label field is always "NO NAME": FormatEx
    /// keeps the label in the root directory only.
    public static func fatBootSector(_ l: FATLayout, hiddenSectors: UInt32, serial: UInt32) -> [UInt8] {
        var s = [UInt8](repeating: 0, count: Int(l.bytesPerSector))
        s[0] = 0xEB; s[1] = l.fatBits == 32 ? 0x58 : 0x3C; s[2] = 0x90
        s.replaceSubrange(3..<11, with: oemName)
        put16(&s, 11, UInt16(l.bytesPerSector))
        s[13] = UInt8(l.sectorsPerCluster)
        put16(&s, 14, UInt16(l.reservedSectors))
        s[16] = 2
        put16(&s, 17, UInt16(l.rootEntries))
        if l.fatBits != 32 && l.totalSectors < 0x10000 { put16(&s, 19, UInt16(l.totalSectors)) } else { put32(&s, 32, l.totalSectors) }
        s[21] = mediaDescriptor
        if l.fatBits != 32 { put16(&s, 22, UInt16(l.fatSectors)) }
        put16(&s, 24, sectorsPerTrack)
        put16(&s, 26, heads)
        put32(&s, 28, hiddenSectors)
        let ext: Int
        if l.fatBits == 32 {
            put32(&s, 36, l.fatSectors)
            put32(&s, 44, 2)      // root directory cluster
            put16(&s, 48, 1)      // FSInfo sector
            put16(&s, 50, 6)      // backup boot sector
            ext = 64
        } else {
            ext = 36
        }
        s[ext] = driveNumber
        s[ext + 2] = 0x29
        put32(&s, ext + 3, serial)
        s.replaceSubrange((ext + 7)..<(ext + 18), with: Array("NO NAME    ".utf8))
        s.replaceSubrange((ext + 18)..<(ext + 26), with: Array((l.fatBits == 32 ? "FAT32   " : l.fatBits == 16 ? "FAT16   " : "FAT12   ").utf8))
        let code = l.fatBits == 32 ? FormatExBootCode.fat32 : FormatExBootCode.fat16
        s.replaceSubrange((ext + 26)..<(ext + 26 + code.count), with: code)
        s[510] = 0x55; s[511] = 0xAA   // at 510 only, whatever the sector size (measured on a 4K-native drive)
        return s
    }

    /// The 0x55AA boot signature of Rufus' own FAT32 formatter: at offset 510, and for sectors over 512 bytes also
    /// at their end (format_fat32.c:333-346, after FATGEN103). FormatEx' boot sectors carry one signature only.
    static func bootSignature(_ s: inout [UInt8]) {
        s[510] = 0x55; s[511] = 0xAA
        if s.count != 512 { s[s.count - 2] = 0x55; s[s.count - 1] = 0xAA }
    }

    /// FSInfo: FormatEx leaves "unknown" (0xFFFFFFFF, next free 2); writing the label entry on the mounted
    /// volume updates the primary copy to the clusters left and the next free cluster 3.
    public static func fat32FSInfo(sectorSize: UInt32, freeCount: UInt32 = 0xFFFF_FFFF, nextFree: UInt32 = 2) -> [UInt8] {
        var s = [UInt8](repeating: 0, count: Int(sectorSize))
        put32(&s, 0, 0x4161_5252)
        put32(&s, 484, 0x6141_7272)
        put32(&s, 488, freeCount)
        put32(&s, 492, nextFree)
        put32(&s, 508, 0xAA55_0000)
        return s
    }

    /// The third boot sector of FAT32 (and its backup): empty, with the boot signature at the end of the sector
    /// (on a 4K-native drive at 4094, not at 510: measured).
    public static func fat32EmptyBootSector(sectorSize: UInt32) -> [UInt8] {
        var s = [UInt8](repeating: 0, count: Int(sectorSize))
        s[s.count - 2] = 0x55; s[s.count - 1] = 0xAA
        return s
    }

    /// Sector 12 of FAT32: the rest of the boot code (no backup).
    public static func fat32BootCodeSector(sectorSize: UInt32) -> [UInt8] {
        var s = [UInt8](repeating: 0, count: Int(sectorSize))
        s.replaceSubrange(0..<FormatExBootCode.fat32Sector12.count, with: FormatExBootCode.fat32Sector12)
        s[510] = 0x55; s[511] = 0xAA   // at 510 only, as in the boot sector
        return s
    }

    /// The first FAT sector: media entry and end of chain, plus the root directory's cluster on FAT32. FAT32's
    /// FAT[1] is 0x0FFFFFFF as formatted; writing the label on the mounted volume makes it 0xFFFFFFFF.
    public static func fatFirstSector(_ l: FATLayout, labelWritten: Bool) -> [UInt8] {
        var s = [UInt8](repeating: 0, count: Int(l.bytesPerSector))
        switch l.fatBits {
        case 12: s.replaceSubrange(0..<3, with: [0xF8, 0xFF, 0xFF])
        case 16: s.replaceSubrange(0..<4, with: [0xF8, 0xFF, 0xFF, 0xFF])
        default:
            s.replaceSubrange(0..<12, with: [0xF8, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, labelWritten ? 0xFF : 0x0F,
                                             0xFF, 0xFF, 0xFF, 0x0F])
        }
        return s
    }

    /// Labels FormatEx accepts: up to 11 characters for FAT (OEM bytes) and exFAT (UTF-16 units).
    public static func validLabel(_ label: String, fs: FileSystemType) -> Bool {
        fs == .exfat ? label.utf16.count <= 11 : label.utf8.count <= 11
    }

    // MARK: - exFAT layout

    public struct ExFATLayout: Equatable, Sendable {
        public var bytesPerSector: UInt32
        public var sectorsPerCluster: UInt32
        public var volumeLength: UInt64
        public var fatOffset: UInt32
        public var fatLength: UInt32
        public var clusterHeapOffset: UInt32
        public var clusterCount: UInt32

        public var clusterBytes: UInt64 { UInt64(sectorsPerCluster) * UInt64(bytesPerSector) }
        public var bitmapBytes: UInt64 { (UInt64(clusterCount) + 7) / 8 }
        public var bitmapClusters: UInt32 { UInt32(ceilDiv(bitmapBytes, clusterBytes)) }
        public var upcaseCluster: UInt32 { 2 + bitmapClusters }
        public var upcaseClusters: UInt32 { UInt32(ceilDiv(UInt64(FormatExBootCode.exfatUpcase.count), clusterBytes)) }
        public var rootCluster: UInt32 { upcaseCluster + upcaseClusters }
        /// Clusters the bitmap, the up-case table and the root directory take.
        public var usedClusters: UInt32 { bitmapClusters + upcaseClusters + 1 }
        /// Sector of a cluster.
        public func sector(ofCluster c: UInt32) -> UInt64 {
            UInt64(clusterHeapOffset) + UInt64(c - 2) * UInt64(sectorsPerCluster)
        }
    }

    /// Below this partition size the FAT and the cluster heap are aligned to 64 KB, from it on to 1 MB.
    public static let exfatLargeAlignmentFrom: UInt64 = 4 * GB
    /// exFAT needs at least this many clusters, or FormatEx ends with FCC_DONE(FALSE).
    public static let exfatMinClusters: UInt64 = 10
    /// exFAT allows at most 2^32 - 11 clusters (exFAT specification 3.1.9, ClusterCount), or the cluster size is
    /// too small.
    public static let exfatMaxClusters: UInt64 = 0xFFFF_FFF5

    /// Default exFAT cluster size for FormatEx(ClusterSize = 0), by partition size.
    public static func exfatDefaultClusterSize(partitionSize b: UInt64) -> UInt32 {
        b < 256 * MB ? 4096 : b < 32 * GB ? 32768 : 131072
    }

    public static func exfatLayout(partitionSize: UInt64, sectorSize: UInt32 = 512, clusterSize: UInt32) throws -> ExFATLayout {
        let bps = UInt64(sectorSize)
        let ts = partitionSize / bps
        let cs = clusterSize == 0 ? exfatDefaultClusterSize(partitionSize: ts * bps) : clusterSize
        guard UInt64(cs) <= 32 * MB else { throw Failure.clusterSizeTooBig }
        let spc = try sectorsPerCluster(cs, bps)
        let boundary = max((ts * bps < exfatLargeAlignmentFrom ? 64 * KB : MB) / bps, spc)
        // The FAT follows the main and backup boot regions, 24 sectors (exFAT specification 3.1.5). 512-byte sectors
        // always leave them within the first boundary; with 4096-byte sectors a 64 KB boundary is 16 sectors, and
        // the FAT starts at the next boundary (no Windows reference for 4K-native sectors)
        let fatOffset = alignUp(24, boundary)
        let fatLength = alignUp(ceilDiv((ts / spc + 2) * 4, bps), spc)
        let heap = alignUp(fatOffset + fatLength, boundary)
        guard heap < ts, (ts - heap) / spc >= exfatMinClusters else { throw Failure.notDone }
        guard (ts - heap) / spc <= exfatMaxClusters else { throw Failure.clusterSizeTooSmall }
        return ExFATLayout(bytesPerSector: sectorSize, sectorsPerCluster: UInt32(spc), volumeLength: ts,
                           fatOffset: UInt32(fatOffset), fatLength: UInt32(fatLength), clusterHeapOffset: UInt32(heap),
                           clusterCount: UInt32((ts - heap) / spc))
    }

    // MARK: - exFAT structures

    /// The 12-sector boot region. `oemParameters` is sector 9 as it is on the disk: FormatEx does not write it,
    /// but the checksum covers it.
    public static func exfatBootRegion(_ l: ExFATLayout, partitionOffsetSectors: UInt64, serial: UInt32,
                                       oemParameters: [UInt8]? = nil) -> [UInt8] {
        let bps = Int(l.bytesPerSector)
        var r = [UInt8](repeating: 0, count: 12 * bps)
        r[0] = 0xEB; r[1] = 0x76; r[2] = 0x90
        r.replaceSubrange(3..<11, with: Array("EXFAT   ".utf8))
        put64(&r, 64, partitionOffsetSectors)
        put64(&r, 72, l.volumeLength)
        put32(&r, 80, l.fatOffset)
        put32(&r, 84, l.fatLength)
        put32(&r, 88, l.clusterHeapOffset)
        put32(&r, 92, l.clusterCount)
        put32(&r, 96, l.rootCluster)
        put32(&r, 100, serial)
        put16(&r, 104, 0x0100)
        r[108] = UInt8(UInt32(bps).trailingZeroBitCount)
        r[109] = UInt8(l.sectorsPerCluster.trailingZeroBitCount)
        r[110] = 1
        r[111] = driveNumber
        r[112] = UInt8(UInt64(l.usedClusters) * 100 / UInt64(l.clusterCount))   // PercentInUse, rounded down
        r.replaceSubrange(120..<(120 + FormatExBootCode.exfat.count), with: FormatExBootCode.exfat)
        // The boot code is laid out in 512-byte pieces whatever the sector size: the main code ends with 0x55AA at
        // 510, the two extended pieces follow at 512 and 1024, each ending with 0x55AA. With 512-byte sectors they
        // are the first two extended boot sectors; on a 4K-native drive all three are in sector 0 (measured).
        // Extended boot sectors 1-8 end with their signature (exFAT specification 3.2.1).
        r[510] = 0x55; r[511] = 0xAA
        for i in 1...2 {
            let c = FormatExBootCode.exfatExtended[(i - 1) * 508..<i * 508]
            r.replaceSubrange(i * 512..<(i * 512 + 508), with: c)
            r[i * 512 + 510] = 0x55; r[i * 512 + 511] = 0xAA
        }
        for i in 1...8 { r[(i + 1) * bps - 2] = 0x55; r[(i + 1) * bps - 1] = 0xAA }
        if let p = oemParameters { r.replaceSubrange((9 * bps)..<(10 * bps), with: p.prefix(bps)) }
        let sum = exfatBootChecksum(Array(r[0..<(11 * bps)]), sectorSize: bps)
        for o in stride(from: 11 * bps, to: 12 * bps, by: 4) { put32(&r, o, sum) }
        return r
    }

    /// The boot region checksum over sectors 0-10, skipping VolumeFlags and PercentInUse.
    public static func exfatBootChecksum(_ sectors: [UInt8], sectorSize: Int) -> UInt32 {
        var sum: UInt32 = 0
        for (i, b) in sectors.prefix(11 * sectorSize).enumerated() where i != 106 && i != 107 && i != 112 {
            sum = ((sum & 1) != 0 ? 0x8000_0000 : 0) &+ (sum >> 1) &+ UInt32(b)
        }
        return sum
    }

    /// The up-case table's TableChecksum.
    public static func exfatTableChecksum(_ data: [UInt8]) -> UInt32 {
        var sum: UInt32 = 0
        for b in data { sum = ((sum & 1) != 0 ? 0x8000_0000 : 0) &+ (sum >> 1) &+ UInt32(b) }
        return sum
    }

    public static var exfatUpcaseTable: [UInt8] { FormatExBootCode.exfatUpcase }

    /// The FAT entries FormatEx writes, up to the end of the sector that holds the last used one: the media entry,
    /// then a chain for each of the bitmap, the up-case table and the root directory. The rest of the FAT is not
    /// written (exFAT finds free clusters in the bitmap).
    public static func exfatFAT(_ l: ExFATLayout) -> [UInt8] {
        var e: [UInt32] = [0xFFFF_FFF8, 0xFFFF_FFFF]
        for (first, count) in [(2, l.bitmapClusters), (l.upcaseCluster, l.upcaseClusters), (l.rootCluster, 1)] {
            for i in 0..<count { e.append(i == count - 1 ? 0xFFFF_FFFF : first + i + 1) }
        }
        var out = [UInt8](repeating: 0, count: Int(alignUp(UInt64(e.count * 4), UInt64(l.bytesPerSector))))
        for (i, v) in e.enumerated() { put32(&out, i * 4, v) }
        return out
    }

    /// The allocation bitmap, all of its clusters, with the used clusters set.
    public static func exfatBitmap(_ l: ExFATLayout) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(UInt64(l.bitmapClusters) * l.clusterBytes))
        for i in 0..<Int(l.usedClusters) { b[i / 8] |= 1 << UInt8(i % 8) }
        return b
    }

    /// The root directory's cluster: the volume label entry (or an empty one), the bitmap and the up-case table.
    public static func exfatRootDirectory(_ l: ExFATLayout, label: String) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: Int(l.clusterBytes))
        let u = Array(label.utf16.prefix(11))
        d[0] = u.isEmpty ? 0x03 : 0x83
        d[1] = UInt8(u.count)
        for (i, c) in u.enumerated() { put16(&d, 2 + 2 * i, c) }
        d[32] = 0x81
        put32(&d, 32 + 20, 2)
        put64(&d, 32 + 24, l.bitmapBytes)
        d[64] = 0x82
        put32(&d, 64 + 4, exfatTableChecksum(FormatExBootCode.exfatUpcase))
        put32(&d, 64 + 20, l.upcaseCluster)
        put64(&d, 64 + 24, UInt64(FormatExBootCode.exfatUpcase.count))
        return d
    }

    // MARK: - Helpers

    /// Sectors per cluster for an explicit cluster size: a power of two of at least one sector, or FormatEx refuses
    /// it (a cluster smaller than a sector would leave no sectors per cluster to divide by).
    /// A cluster size's sectors: FCC_CLUSTER_SIZE_TOO_SMALL under a sector, FCC_CLUSTER_SIZE_TOO_BIG when it is
    /// not a power of two.
    public static func sectorsPerCluster(_ clusterSize: UInt32, _ bps: UInt64) throws -> UInt64 {
        guard UInt64(clusterSize) >= bps else { throw Failure.clusterSizeTooSmall }
        guard clusterSize.nonzeroBitCount == 1, UInt64(clusterSize) % bps == 0 else { throw Failure.clusterSizeTooBig }
        return UInt64(clusterSize) / bps
    }

    static func ceilDiv(_ a: UInt64, _ b: UInt64) -> UInt64 { (a + b - 1) / b }
    static func alignUp(_ a: UInt64, _ b: UInt64) -> UInt64 { ceilDiv(a, b) * b }
    static func put16(_ s: inout [UInt8], _ o: Int, _ v: UInt16) { s[o] = UInt8(v & 0xFF); s[o + 1] = UInt8(v >> 8) }
    static func put32(_ s: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { s[o + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) } }
    static func put64(_ s: inout [UInt8], _ o: Int, _ v: UInt64) { for i in 0..<8 { s[o + i] = UInt8((v >> (8 * UInt64(i))) & 0xFF) } }
}
