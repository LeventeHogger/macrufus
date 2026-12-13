import Foundation

/// fmifs.dll FormatEx("NTFS") as format.c FormatNative() calls it: what untfs.dll writes (NTFS_SA::Create() and
/// CreateElementaryStructures()). Windows writes an "elementary" NTFS 1.2 volume, $Volume flagged for upgrade, whose
/// metadata ntfs.sys upgrades to NTFS 3.1 ($Secure, $Extend, …) the first time it mounts it; $LogFile is all 0xFF.
/// Every number in FormatExNTFSTests comes from a volume Windows 11 (build 26100) formatted in WinPE (512-byte sectors);
/// on 4096-byte sectors (build 26300) the layout is the same in bytes: 1 KB records, update sequences every 512 bytes.
public enum FormatExNTFS {
    public static let recordSize = 1024
    public static let indexBlockSize = 4096
    /// Records the MFT starts with (16 KB, or one cluster when that is bigger): 0-10 are the system files,
    /// 11-15 reserved; the records past 15 of a bigger first cluster are free.
    public static let systemRecords = 16
    static let upcaseBytes: UInt64 = 0x20000

    public struct Layout: Equatable, Sendable {
        public var bytesPerSector: UInt32
        public var sectorsPerCluster: UInt32
        /// The boot sector's "total sectors": the partition's sectors but the last (the backup boot sector).
        public var totalSectors: UInt64
        public var mftLCN: UInt64
        public var mftMirrLCN: UInt64
        public var logFileLCN: UInt64
        public var logFileBytes: UInt64
        public var bitmapLCN: UInt64

        public var clusterBytes: UInt64 { UInt64(sectorsPerCluster) * UInt64(bytesPerSector) }
        public var clusterCount: UInt64 { totalSectors / UInt64(sectorsPerCluster) }
        public var volumeBytes: UInt64 { totalSectors * UInt64(bytesPerSector) }
        func clusters(_ bytes: UInt64) -> UInt64 { FormatEx.ceilDiv(bytes, clusterBytes) }
        /// $Boot (8 KB), $MFTMirr (4 records), $MFT's first allocation: at least one cluster each.
        public var bootBytes: UInt64 { max(8192, clusterBytes) }
        public var mftMirrBytes: UInt64 { max(4096, clusterBytes) }
        public var mftBytes: UInt64 { max(16384, clusterBytes) }
        public var upcaseLCN: UInt64 { mftMirrLCN + clusters(mftMirrBytes) }
        public var attrDefLCN: UInt64 { upcaseLCN + clusters(FormatExNTFS.upcaseBytes) }
        public var rootIndexLCN: UInt64 { attrDefLCN + clusters(UInt64(FormatExNTFSData.attrDef.count)) }
        /// Clusters 0 to here are used: $Boot, $MFTMirr, $UpCase, $AttrDef and the root index block.
        public var lowClusters: UInt64 { rootIndexLCN + clusters(UInt64(FormatExNTFS.indexBlockSize)) }
        /// $Bitmap's size: one bit per cluster, in whole 8-byte words.
        public var bitmapBytes: UInt64 { FormatEx.alignUp(FormatEx.ceilDiv(clusterCount, 8), 8) }
        public var mftBitmapLCN: UInt64 { mftLCN - 1 }
        public var mftRecords: Int { Int(mftBytes) / FormatExNTFS.recordSize }
        /// Clusters per MFT record / per index block in the boot sector: a count, or -log2(bytes) when smaller
        /// than a cluster.
        public var clustersPerRecord: Int8 { clusterBytes > 1024 ? -10 : Int8(1024 / clusterBytes) }
        public var clustersPerIndexBlock: Int8 { clusterBytes > 4096 ? -12 : Int8(4096 / clusterBytes) }
        /// $I30's "clusters per index block" field: in 512-byte blocks when the cluster is bigger than the block.
        public var indexBlockClustersField: UInt8 { clusterBytes > 4096 ? 8 : UInt8(4096 / clusterBytes) }
    }

    /// The cluster size FormatEx picks with 0: 4 KB up to 16 TB, then the smallest that keeps 2^32 clusters.
    public static func defaultClusterSize(volumeBytes: UInt64) -> UInt32 {
        var c: UInt64 = 4096
        while volumeBytes / c > 0xFFFF_FFFF && c < 2 * 1024 * 1024 { c *= 2 }
        return UInt32(c)
    }

    /// $LogFile's size (untfs FUN_18003e160): 1% of the volume up to 400 MB (at least 2 MB), then 4 MB plus
    /// 1/800 of the rest (at most 64 MB), rounded up to 16 KB; CreateDataAttribute() rounds it up to clusters.
    public static func logFileSize(volumeBytes: UInt64) -> UInt64 {
        let s: UInt64
        if volumeBytes <= 0x1900_0000 {
            s = max(volumeBytes / 100, 0x20_0000)
        } else {
            s = min(0x40_0000 + (volumeBytes - 0x1900_0000) / 800, 0x400_0000)
        }
        return (s + 0x3FFF) & ~0x3FFF
    }

    /// The layout FormatEx gives a partition, or the FormatExCallback() command that refuses it.
    public static func layout(partitionSize: UInt64, sectorSize: UInt32, clusterSize: UInt32) throws -> Layout {
        let bps = UInt64(sectorSize)
        // A partition too small for any layout gets the refusal the guard below gives, not an arithmetic trap
        guard partitionSize / bps > 1 else { throw FormatEx.Failure.clusterSizeTooBig }
        let total = partitionSize / bps - 1
        let cs = UInt64(clusterSize == 0 ? defaultClusterSize(volumeBytes: total * bps) : clusterSize)
        // Under a sector: too small; not a power of two (only reachable from a hand-made job, the cluster size list
        // offers none): refused as FAT and exFAT refuse it, before any arithmetic assumes one
        let spc = try FormatEx.sectorsPerCluster(UInt32(cs), bps)
        guard (total * bps) / cs <= 0xFFFF_FFFF else { throw FormatEx.Failure.clusterSizeTooSmall }
        // CreateElementaryStructures(): a third of the partition below 2 GB, 1 GB below 6 GB, then 3 GB
        let sectors = partitionSize / bps
        let mft: UInt64
        if sectors >= 0x8000_0000 / bps {
            mft = (sectors < 0x1_8000_0000 / bps ? 0x4000_0000 : 0xC000_0000) / cs
        } else {
            mft = (sectors / 3) / spc
        }
        var l = Layout(bytesPerSector: sectorSize, sectorsPerCluster: UInt32(spc), totalSectors: total, mftLCN: mft,
                       mftMirrLCN: FormatEx.ceilDiv(8192, cs), logFileLCN: 0, logFileBytes: 0, bitmapLCN: 0)
        l.logFileBytes = FormatEx.alignUp(logFileSize(volumeBytes: total * bps), cs)
        // Below the MFT, going down: the MFT's bitmap, $Bitmap, $LogFile, all above the low clusters (checked
        // before subtracting: on a few clusters the MFT starts at 0 or 1)
        guard l.mftLCN > 1 + l.clusters(l.bitmapBytes) + l.clusters(l.logFileBytes) + l.lowClusters,
              l.mftLCN + l.clusters(l.mftBytes) <= l.clusterCount else { throw FormatEx.Failure.clusterSizeTooBig }
        l.bitmapLCN = l.mftBitmapLCN - l.clusters(l.bitmapBytes)
        l.logFileLCN = l.bitmapLCN - l.clusters(l.logFileBytes)
        return l
    }

    /// The 64-bit volume serial number: SUPERAREA::ComputeVolId() of the system time, then of that.
    public static func volumeSerial(fileTime: UInt64) -> UInt64 {
        let lo = FormatEx.volumeSerial(fileTime: fileTime)
        let hi = FormatEx.volumeSerial(fileTime: UInt64(lo))
        return UInt64(hi) << 32 | UInt64(lo)
    }

    public static func validLabel(_ label: String) -> Bool { label.utf16.count <= 32 }

    // MARK: - Boot sector

    /// $Boot (bootBytes): the boot sector, then the rest of the boot code. The backup boot sector, on the
    /// partition's last sector, is its first sector.
    /// On FixedMedia, FormatEx also sets byte 0x26 to 0x80 (Windows 11, build 26300; 0 on RemovableMedia).
    public static func bootFile(_ l: Layout, hiddenSectors: UInt32, serial: UInt64, fixedMedia: Bool = false) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(l.bootBytes))
        b[0] = 0xEB; b[1] = 0x52; b[2] = 0x90
        b.replaceSubrange(3..<11, with: Array("NTFS    ".utf8))
        FormatEx.put16(&b, 0x0B, UInt16(l.bytesPerSector))
        b[0x0D] = UInt8(truncatingIfNeeded: l.sectorsPerCluster)
        b[0x15] = FormatEx.mediaDescriptor
        FormatEx.put16(&b, 0x18, FormatEx.sectorsPerTrack)
        FormatEx.put16(&b, 0x1A, FormatEx.heads)
        FormatEx.put32(&b, 0x1C, hiddenSectors)
        b[0x24] = FormatEx.driveNumber
        if fixedMedia { b[0x26] = 0x80 }
        FormatEx.put64(&b, 0x28, l.totalSectors)
        FormatEx.put64(&b, 0x30, l.mftLCN)
        FormatEx.put64(&b, 0x38, l.mftMirrLCN)
        b[0x40] = UInt8(bitPattern: l.clustersPerRecord)
        b[0x44] = UInt8(bitPattern: l.clustersPerIndexBlock)
        FormatEx.put64(&b, 0x48, serial)
        b.replaceSubrange(0x54..<(0x54 + FormatExNTFSData.bootCode.count), with: FormatExNTFSData.bootCode)
        return b
    }

    // MARK: - Up-case table

    public static func upcaseTable() -> [UInt16] {
        var t = (0...0xFFFF).map { UInt16($0) }
        for r in FormatExNTFSData.upcaseRuns {
            for k in 0..<Int(r.count) {
                let i = Int(r.first) + k * Int(r.stride)
                t[i] = UInt16(truncatingIfNeeded: i + Int(r.delta))
            }
        }
        return t
    }

    public static func upcaseFile() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(upcaseBytes))
        for (i, v) in upcaseTable().enumerated() { FormatEx.put16(&b, 2 * i, v) }
        return b
    }

    // MARK: - Bitmaps

    /// $Bitmap: the low clusters, $LogFile up to the end of the MFT's first allocation, and every bit past the
    /// last cluster.
    public static func bitmapFile(_ l: Layout) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(FormatEx.alignUp(l.bitmapBytes, l.clusterBytes)))
        func set(_ c: UInt64) { b[Int(c / 8)] |= 1 << UInt8(c % 8) }
        for c in 0..<l.lowClusters { set(c) }
        for c in l.logFileLCN..<(l.mftLCN + l.clusters(l.mftBytes)) { set(c) }
        for c in l.clusterCount..<(l.bitmapBytes * 8) { set(c) }
        return b
    }

    // MARK: - MFT

    /// The security descriptors untfs gives the system files (inline $SECURITY_DESCRIPTOR attributes: NTFS 1.2
    /// has no $Secure): SYSTEM and Administrators full control (0x89 for files, 0x19F for $Volume, $Quota and the
    /// reserved records), and the root's Everyone full control.
    static let fileSD = hex("01000480480000005400000000000000140000000200340002000000000014008900120001010000000000051200000000001800890012000102000000000005200000002002000001010000000000051200000001020000000000052000000020020000")
    static let volumeSD = hex("01000480480000005400000000000000140000000200340002000000000014009f011200010100000000000512000000000018009f0112000102000000000005200000002002000001010000000000051200000001020000000000052000000020020000")
    /// The root's descriptor on FixedMedia: owner and group SYSTEM; Administrators and SYSTEM full control,
    /// Authenticated Users modify, Users read and execute, each also inherited (Windows 11, build 26300).
    static let rootSDFixed = hex("01000480cc000000d800000000000000140000000200b8000800000000001800ff011f0001020000000000052000000020020000000b1800000000100102000000000005200000002002000000001400ff011f00010100000000000512000000000b14000000001001010000000000051200000000001400bf01130001010000000000050b000000000b1400000001e001010000000000050b00000000001800a900120001020000000000052000000021020000000b1800000000a001020000000000052000000021020000010100000000000512000000010100000000000512000000")
    static let rootSD = hex("01000480300000003c000000000000001400000002001c000100000000031400ff011f0001010000000000010000000001010000000000051200000001020000000000052000000020020000")

    static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    struct Attribute {
        var type: UInt32
        var id: UInt16
        var name: String = ""
        var value: [UInt8] = []
        var indexed = false
        /// Non-resident: (allocated, real, initialized) sizes, last VCN and the runs (LCN or nil for sparse, length).
        var nonResident: (alloc: UInt64, real: UInt64, initialized: UInt64, lastVCN: UInt64, runs: [(UInt64?, UInt64)])?
        /// The name offset of an unnamed attribute: untfs writes where the name would start, ntfs.sys 0 in the records
        /// it creates.
        var unnamedOffset: UInt16?

        func bytes() -> [UInt8] {
            let n = name.utf16.map { $0 }
            if let nr = nonResident {
                let nameOff = 0x40
                let runOff = (nameOff + 2 * n.count + 7) & ~7
                let rl = FormatExNTFS.mappingPairs(nr.runs)
                let len = (runOff + rl.count + 7) & ~7
                var b = [UInt8](repeating: 0, count: len)
                FormatEx.put32(&b, 0, type); FormatEx.put32(&b, 4, UInt32(len))
                b[8] = 1; b[9] = UInt8(n.count); FormatEx.put16(&b, 0x0A, n.isEmpty ? unnamedOffset ?? UInt16(nameOff) : UInt16(nameOff))
                FormatEx.put16(&b, 0x0E, id)
                FormatEx.put64(&b, 0x18, nr.lastVCN); FormatEx.put16(&b, 0x20, UInt16(runOff))
                FormatEx.put64(&b, 0x28, nr.alloc); FormatEx.put64(&b, 0x30, nr.real); FormatEx.put64(&b, 0x38, nr.initialized)
                for (k, c) in n.enumerated() { FormatEx.put16(&b, nameOff + 2 * k, c) }
                b.replaceSubrange(runOff..<(runOff + rl.count), with: rl)
                return b
            }
            let valueOff = (0x18 + 2 * n.count + 7) & ~7
            let len = (valueOff + value.count + 7) & ~7
            var b = [UInt8](repeating: 0, count: len)
            FormatEx.put32(&b, 0, type); FormatEx.put32(&b, 4, UInt32(len))
            b[9] = UInt8(n.count); FormatEx.put16(&b, 0x0A, n.isEmpty ? unnamedOffset ?? 0x18 : 0x18); FormatEx.put16(&b, 0x0E, id)
            FormatEx.put32(&b, 0x10, UInt32(value.count)); FormatEx.put16(&b, 0x14, UInt16(valueOff))
            b[0x16] = indexed ? 1 : 0
            for (k, c) in n.enumerated() { FormatEx.put16(&b, 0x18 + 2 * k, c) }
            b.replaceSubrange(valueOff..<(valueOff + value.count), with: value)
            return b
        }
    }

    /// Mapping pairs: each run's length and LCN delta as the fewest signed little-endian bytes, then a 0.
    static func mappingPairs(_ runs: [(UInt64?, UInt64)]) -> [UInt8] {
        func signed(_ v: Int64) -> [UInt8] {
            var out: [UInt8] = []
            var x = v
            repeat {
                out.append(UInt8(truncatingIfNeeded: x))
                x >>= 8
            } while !((x == 0 && out.last! & 0x80 == 0) || (x == -1 && out.last! & 0x80 != 0))
            return out
        }
        var b: [UInt8] = []
        var prev: Int64 = 0
        for (lcn, len) in runs {
            let lb = signed(Int64(len))
            var ob: [UInt8] = []
            if let lcn {
                ob = signed(Int64(lcn) - prev)
                prev = Int64(lcn)
            }
            b.append(UInt8(ob.count << 4 | lb.count))
            b += lb + ob
        }
        return b + [0]
    }

    static func standardInformation(_ time: UInt64, attributes: UInt32) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 48)
        for i in 0..<4 { FormatEx.put64(&b, 8 * i, time) }
        FormatEx.put32(&b, 32, attributes)
        return b
    }

    /// A $FILE_NAME value (also the key of a directory index entry): parent 5, the duplicated information,
    /// a Win32 & DOS name.
    static func fileName(_ name: String, time: UInt64?, alloc: UInt64, real: UInt64, attributes: UInt32) -> [UInt8] {
        let n = Array(name.utf16)
        var b = [UInt8](repeating: 0, count: 66 + 2 * n.count)
        FormatEx.put64(&b, 0, 5 | 5 << 48)
        if let time { for i in 0..<4 { FormatEx.put64(&b, 8 + 8 * i, time) } }
        FormatEx.put64(&b, 0x28, alloc); FormatEx.put64(&b, 0x30, real); FormatEx.put32(&b, 0x38, attributes)
        b[0x40] = UInt8(n.count); b[0x41] = 3
        for (k, c) in n.enumerated() { FormatEx.put16(&b, 0x42 + 2 * k, c) }
        return b
    }

    /// A FILE record: header, attributes, end marker, then the update sequence array applied (USN `usn`).
    static func record(number: Int, sequence: UInt16, links: UInt16, flags: UInt16, nextID: UInt16, usn: UInt16,
                       attributes: [Attribute]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: recordSize)
        b.replaceSubrange(0..<4, with: Array("FILE".utf8))
        FormatEx.put16(&b, 4, 0x30); FormatEx.put16(&b, 6, UInt16(recordSize / 512 + 1))
        FormatEx.put16(&b, 0x10, sequence); FormatEx.put16(&b, 0x12, links); FormatEx.put16(&b, 0x14, 0x38)
        FormatEx.put16(&b, 0x16, flags)
        var o = 0x38
        for a in attributes {
            let ab = a.bytes()
            b.replaceSubrange(o..<(o + ab.count), with: ab)
            o += ab.count
        }
        FormatEx.put32(&b, o, 0xFFFF_FFFF)
        FormatEx.put32(&b, 0x18, UInt32(o + 8)); FormatEx.put32(&b, 0x1C, UInt32(recordSize))
        FormatEx.put16(&b, 0x28, nextID); FormatEx.put32(&b, 0x2C, UInt32(number))
        protect(&b, usaOffset: 0x30, usn: usn)
        return b
    }

    /// Applies the update sequence array: the last 2 bytes of every 512-byte block go to the array, the USN
    /// takes their place.
    static func protect(_ b: inout [UInt8], usaOffset: Int, usn: UInt16) {
        FormatEx.put16(&b, usaOffset, usn)
        for k in 1...(b.count / 512) {
            b[usaOffset + 2 * k] = b[k * 512 - 2]; b[usaOffset + 2 * k + 1] = b[k * 512 - 1]
            FormatEx.put16(&b, k * 512 - 2, usn)
        }
    }

    /// The system files and their record numbers.
    static let systemFiles: [(name: String, record: Int)] = [
        ("$MFT", 0), ("$MFTMirr", 1), ("$LogFile", 2), ("$Volume", 3), ("$AttrDef", 4), (".", 5), ("$Bitmap", 6),
        ("$Boot", 7), ("$BadClus", 8), ("$Quota", 9), ("$UpCase", 10),
    ]

    /// The MFT's first allocation (mftBytes): records 0-15 and the free records of a bigger cluster.
    /// `notContentIndexed`: format.c's SetFileAttributes(root, FILE_ATTRIBUTE_NOT_CONTENT_INDEXED) after the format.
    /// `fixedMedia`: FormatEx' MediaType is FixedMedia, which gives the root another security descriptor.
    public static func mft(_ l: Layout, label: String, time t: UInt64, notContentIndexed: Bool, fixedMedia: Bool = false) -> [UInt8] {
        let sys: UInt32 = 0x06   // hidden | system
        func si(_ fa: UInt32 = sys) -> Attribute { Attribute(type: 0x10, id: 0, value: standardInformation(t, attributes: fa)) }
        func fn(_ name: String, _ id: UInt16, alloc: UInt64 = 0, real: UInt64 = 0, fa: UInt32 = sys) -> Attribute {
            Attribute(type: 0x30, id: id, value: fileName(name, time: t, alloc: alloc, real: real, attributes: fa), indexed: true)
        }
        func sd(_ v: [UInt8], _ id: UInt16) -> Attribute { Attribute(type: 0x50, id: id, value: v) }
        func data(_ id: UInt16, lcn: UInt64, bytes: UInt64, real: UInt64? = nil, type: UInt32 = 0x80, name: String = "") -> Attribute {
            let alloc = FormatEx.alignUp(bytes, l.clusterBytes)
            return Attribute(type: type, id: id, name: name,
                             nonResident: (alloc, real ?? bytes, real ?? bytes, alloc / l.clusterBytes - 1, [(lcn, alloc / l.clusterBytes)]))
        }
        func empty(_ id: UInt16) -> Attribute { Attribute(type: 0x80, id: id) }
        func rec(_ n: Int, seq: UInt16? = nil, links: UInt16 = 1, flags: UInt16 = 1, next: UInt16, usn: UInt16 = 1,
                 _ a: [Attribute]) -> [UInt8] {
            record(number: n, sequence: seq ?? UInt16(n), links: links, flags: flags, nextID: next, usn: usn, attributes: a)
        }
        let attrDefBytes = UInt64(FormatExNTFSData.attrDef.count)
        var vi = [UInt8](repeating: 0, count: 12)
        vi[8] = 1; vi[9] = 2; FormatEx.put16(&vi, 10, 0x0084)   // version 1.2, upgrade on mount | 0x80
        let labelValue = label.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let cs = l.clusterBytes

        var m: [UInt8] = []
        m += rec(0, seq: 1, next: 7, [si(), fn("$MFT", 3, alloc: l.mftBytes, real: l.mftBytes), sd(fileSD, 4),
                                      data(6, lcn: l.mftLCN, bytes: l.mftBytes),
                                      data(5, lcn: l.mftBitmapLCN, bytes: cs, real: 8, type: 0xB0)])
        m += rec(1, seq: 1, next: 4, [si(), fn("$MFTMirr", 2, alloc: l.mftMirrBytes, real: l.mftMirrBytes), sd(fileSD, 3),
                                      data(1, lcn: l.mftMirrLCN, bytes: l.mftMirrBytes)])
        m += rec(2, next: 4, [si(), fn("$LogFile", 2, alloc: l.logFileBytes, real: l.logFileBytes), sd(fileSD, 3),
                              data(1, lcn: l.logFileLCN, bytes: l.logFileBytes)])
        m += rec(3, next: 6, [si(), fn("$Volume", 1), sd(volumeSD, 2), Attribute(type: 0x60, id: 4, value: labelValue),
                              Attribute(type: 0x70, id: 5, value: vi), empty(3)])
        m += rec(4, next: 4, [si(), fn("$AttrDef", 2, alloc: FormatEx.alignUp(attrDefBytes, cs), real: attrDefBytes),
                              sd(fileSD, 3), data(1, lcn: l.attrDefLCN, bytes: attrDefBytes)])
        // The root: $I30's root holds only the end entry, pointing to the index block at VCN 0
        var ir = [UInt8](repeating: 0, count: 56)
        FormatEx.put32(&ir, 0, 0x30); FormatEx.put32(&ir, 4, 1); FormatEx.put32(&ir, 8, UInt32(indexBlockSize))
        ir[12] = l.indexBlockClustersField
        FormatEx.put32(&ir, 16, 16); FormatEx.put32(&ir, 20, 40); FormatEx.put32(&ir, 24, 40); ir[28] = 1
        FormatEx.put16(&ir, 40, 24); ir[44] = 3
        var ia = Attribute(type: 0xA0, id: 8, name: "$I30")
        let iaAlloc = FormatEx.alignUp(UInt64(indexBlockSize), cs)
        ia.nonResident = (iaAlloc, UInt64(indexBlockSize), UInt64(indexBlockSize), iaAlloc / cs - 1,
                          [(l.rootIndexLCN, iaAlloc / cs)])
        m += rec(5, flags: 3, next: 9, usn: 3,
                 [si(notContentIndexed ? sys | 0x2000 : sys), fn(".", 1, fa: 0x1000_0000 | sys), sd(fixedMedia ? rootSDFixed : rootSD, 2),
                  Attribute(type: 0x90, id: 6, name: "$I30", value: ir), ia,
                  Attribute(type: 0xB0, id: 7, name: "$I30", value: [1, 0, 0, 0, 0, 0, 0, 0])])
        m += rec(6, next: 5, usn: 2, [si(), fn("$Bitmap", 2, alloc: FormatEx.alignUp(l.bitmapBytes, cs), real: l.bitmapBytes),
                                      sd(fileSD, 3), data(4, lcn: l.bitmapLCN, bytes: l.bitmapBytes)])
        m += rec(7, next: 4, [si(), fn("$Boot", 2, alloc: l.bootBytes, real: l.bootBytes), sd(fileSD, 3),
                              data(1, lcn: 0, bytes: l.bootBytes)])
        var bad = Attribute(type: 0x80, id: 1, name: "$Bad")
        bad.nonResident = (l.clusterCount * cs, l.clusterCount * cs, 0, l.clusterCount - 1, [(nil, l.clusterCount)])
        m += rec(8, next: 5, [si(), fn("$BadClus", 3), sd(fileSD, 4), empty(2), bad])
        m += rec(9, next: 4, [si(), fn("$Quota", 2), sd(volumeSD, 3), empty(1)])
        m += rec(10, next: 4, [si(), fn("$UpCase", 2, alloc: upcaseBytes, real: upcaseBytes), sd(fileSD, 3),
                               data(1, lcn: l.upcaseLCN, bytes: upcaseBytes)])
        for n in 11..<l.mftRecords {
            m += rec(n, links: 0, flags: n < systemRecords ? 1 : 0, next: 3, [si(), sd(volumeSD, 2), empty(1)])
        }
        return m
    }

    /// The root directory's index block (VCN 0): every system file but $MFT with a bare key (no duplicated
    /// information), sorted by their up-cased names. With `notContentIndexed`, "." carries the duplicated information
    /// SetFileAttributes() leaves.
    public static func rootIndexBlock(_ l: Layout, time t: UInt64, notContentIndexed: Bool) -> [UInt8] {
        let up = upcaseTable()
        let files = systemFiles.sorted { a, b in
            a.name.utf16.map { up[Int($0)] }.lexicographicallyPrecedes(b.name.utf16.map { up[Int($0)] })
        }
        var b = [UInt8](repeating: 0, count: indexBlockSize)
        b.replaceSubrange(0..<4, with: Array("INDX".utf8))
        FormatEx.put16(&b, 4, 0x28); FormatEx.put16(&b, 6, UInt16(indexBlockSize / 512 + 1))
        let entries = 0x40
        var o = 0x18 + entries
        for f in files {
            let key: [UInt8]
            if f.record == 0 {
                key = fileName(f.name, time: t, alloc: l.mftBytes, real: l.mftBytes, attributes: 0x06)
            } else if f.record == 5 && notContentIndexed {
                key = fileName(f.name, time: t, alloc: 0, real: 0, attributes: 0x1000_2006)
            } else {
                key = fileName(f.name, time: nil, alloc: 0, real: 0, attributes: 0)
            }
            let len = (16 + key.count + 7) & ~7
            FormatEx.put64(&b, o, UInt64(f.record) | UInt64(f.record == 0 ? 1 : f.record) << 48)
            FormatEx.put16(&b, o + 8, UInt16(len)); FormatEx.put16(&b, o + 10, UInt16(key.count))
            b.replaceSubrange((o + 16)..<(o + 16 + key.count), with: key)
            o += len
        }
        FormatEx.put16(&b, o + 8, 16); b[o + 12] = 2
        o += 16
        FormatEx.put32(&b, 0x18, UInt32(entries)); FormatEx.put32(&b, 0x1C, UInt32(o - 0x18))
        FormatEx.put32(&b, 0x20, UInt32(indexBlockSize - 0x18))
        protect(&b, usaOffset: 0x28, usn: 9)
        return b
    }

    /// The MFT's $BITMAP: the 16 system records.
    public static func mftBitmap(_ l: Layout) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Int(l.clusterBytes))
        b[0] = 0xFF; b[1] = 0xFF
        return b
    }

    /// Everything FormatEx writes, as (offset in the partition, bytes), in the order untfs writes it; $LogFile
    /// (logFileLCN, logFileBytes) is filled with 0xFF separately.
    public static func structures(_ l: Layout, hiddenSectors: UInt32, label: String, fileTime t: UInt64,
                                  notContentIndexed: Bool, fixedMedia: Bool = false) -> [(offset: UInt64, data: [UInt8])] {
        let cs = l.clusterBytes
        let boot = bootFile(l, hiddenSectors: hiddenSectors, serial: volumeSerial(fileTime: t), fixedMedia: fixedMedia)
        let m = mft(l, label: label, time: t, notContentIndexed: notContentIndexed, fixedMedia: fixedMedia)
        var attrDef = FormatExNTFSData.attrDef
        attrDef += [UInt8](repeating: 0, count: Int(FormatEx.alignUp(UInt64(attrDef.count), cs)) - attrDef.count)
        var root = rootIndexBlock(l, time: t, notContentIndexed: notContentIndexed)
        root += [UInt8](repeating: 0, count: Int(FormatEx.alignUp(UInt64(root.count), cs)) - root.count)
        return [
            (l.upcaseLCN * cs, upcaseFile()),
            (l.attrDefLCN * cs, attrDef),
            (l.rootIndexLCN * cs, root),
            (l.bitmapLCN * cs, bitmapFile(l)),
            (l.mftBitmapLCN * cs, mftBitmap(l)),
            (l.mftLCN * cs, m),
            (l.mftMirrLCN * cs, Array(m.prefix(Int(l.mftMirrBytes)))),
            (l.totalSectors * UInt64(l.bytesPerSector), Array(boot.prefix(Int(l.bytesPerSector)))),
            (0, boot),
        ]
    }
}
