import Foundation
import Testing
@testable import RufusCore

/// Every expected value comes from a volume that Windows 11 FormatEx() created in WinPE with Rufus' parameters
/// (removable drive, 512-byte sectors, partition at 1 MB unless noted). Sizes are the partition's sectors.
@Suite struct FormatExTests {
    /// The rotate-and-add checksum (exFAT's TableChecksum) of a Windows reference sector.
    static func sum(_ b: some Collection<UInt8>) -> UInt32 { FormatEx.exfatTableChecksum(Array(b)) }

    /// Every layout either returns or refuses with a FormatEx callback, whatever the size and cluster size: tiny
    /// partitions trapped on unsigned subtractions (NTFS below about six clusters: mftLCN - 1; FAT32 below 32 sectors;
    /// UDF below 63), and FAT on terabytes counted its FAT size up one sector at a time.
    @Test func layoutsNeverTrap() {
        var sizes: [UInt64] = [0, 1, 511, 512, 513, 1023, 1024, 4095, 4096, 4097, 32 * 512, 33 * 512, 62 * 512, 63 * 512,
                               1026 * 512, 64 * 512 * 63, 1 << 20, 3 << 20, 7_322_112, 8 << 20, 16 << 20, 33 << 20]
        for e in stride(from: 21, through: 62, by: 3) { sizes += [1 << UInt64(e), (1 << UInt64(e)) - 1, (1 << UInt64(e)) + 4095] }
        sizes.append(UInt64.max)
        // Every multiple of 4 KB up to 2 MB, where the small layouts give way
        sizes += stride(from: 4096 as UInt64, through: 2 << 20, by: 4096)
        let clusters: [UInt32] = [0, 1, 256, 511, 512, 1000, 1024, 2048, 4096, 4097, 8192, 65536, 131_072, 1 << 21,
                                  1 << 25, 1 << 26, 1 << 31, UInt32.max]
        func check(_ what: String, _ body: () throws -> Void) {
            do { try body() } catch is FormatEx.Failure {} catch { Issue.record("\(what): \(error)") }
        }
        for bps: UInt32 in [512, 4096] {
            for size in sizes {
                check("UDF \(size)") { _ = try FormatExUDF.layout(partitionSize: size, sectorSize: bps) }
                for cs in clusters {
                    check("NTFS \(size) \(cs)") { _ = try FormatExNTFS.layout(partitionSize: size, sectorSize: bps, clusterSize: cs) }
                    check("exFAT \(size) \(cs)") { _ = try FormatEx.exfatLayout(partitionSize: size, sectorSize: bps, clusterSize: cs) }
                    for fs: FileSystemType in [.fat16, .fat32] {
                        check("\(fs) \(size) \(cs)") { _ = try FormatEx.fatLayout(fs: fs, partitionSize: size, sectorSize: bps, clusterSize: cs) }
                    }
                }
            }
        }
        // The smallest NTFS volume FormatEx takes, and the refusal just below it
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatExNTFS.layout(partitionSize: 4096, sectorSize: 512, clusterSize: 4096) }
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatExNTFS.layout(partitionSize: 24 * 1024, sectorSize: 512, clusterSize: 4096) }
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatEx.fatLayout(fs: .fat32, partitionSize: 16 * 512, clusterSize: 512) }
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatExUDF.layout(partitionSize: 62 * 512, sectorSize: 512) }
        // FAT12 that leaves no cluster: too small whatever the cluster size, or a cluster too big for it
        for size: UInt64 in [512, 20 * 512, 40 * 512] {
            #expect(throws: FormatEx.Failure.volumeTooSmall) { try FormatEx.fatLayout(fs: .fat16, partitionSize: size, clusterSize: 0) }
            #expect(throws: FormatEx.Failure.volumeTooSmall) { try FormatEx.fatLayout(fs: .fat16, partitionSize: size, clusterSize: 4096) }
        }
        #expect((try? FormatEx.fatLayout(fs: .fat16, partitionSize: 41 * 512, clusterSize: 0))?.clusterCount == 1)
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatEx.fatLayout(fs: .fat16, partitionSize: 120 * 512, clusterSize: 65536) }
        // A cluster size that is not a power of two (a hand-made job): refused, as FAT and exFAT refuse it
        for cs: UInt32 in [1536, 3072, 4097, 12288, 40960] {
            #expect(throws: FormatEx.Failure.clusterSizeTooBig) { try FormatExNTFS.layout(partitionSize: 1 << 30, sectorSize: 512, clusterSize: cs) }
        }
    }

    @Test func volumeSerialMixesTheFileTime() {
        // FILETIME at the format → the serial Windows wrote
        #expect(FormatEx.volumeSerial(fileTime: 134_414_130_137_312_722) == 0x306F_A0EF)   // FAT, 100 MB
        #expect(FormatEx.volumeSerial(fileTime: 134_414_130_759_660_440) == 0x5494_B90E)   // FAT32, 1 GB
        #expect(FormatEx.volumeSerial(fileTime: 134_414_131_399_741_910) == 0xCCBA_DFED)   // exFAT, 1 GB
        #expect(FormatEx.volumeSerial(fileTime: 134_414_130_607_931_312) == 0x408B_ADCE)   // FAT12, 7 MB
        #expect(FormatEx.fileTime(Date(timeIntervalSince1970: 0)) == 116_444_736_000_000_000)
    }

    // (fs, sectors, cluster) → (FAT bits, sectors per cluster, reserved sectors, FAT sectors, clusters)
    static let fatLayouts: [(FileSystemType, UInt64, UInt32, Int, UInt32, UInt32, UInt32, UInt32)] = [
        (.fat16, 59346, 0, 16, 1, 4, 230, 58850),            // 30 MB, default
        (.fat16, 202_732, 2048, 16, 4, 4, 198, 50575),       // 100 MB
        (.fat16, 14301, 0, 12, 4, 2, 11, 3561),              // 7 MB, default: FAT12
        (.fat16, 2048, 512, 12, 1, 4, 6, 2000),              // 1 MB
        (.fat16, 16384, 0, 12, 4, 8, 12, 4080),              // 8 MB, default
        (.fat16, 16384, 2048, 12, 4, 8, 16, 4078),           // same clusters given: FAT12 with a FAT sized for FAT16
        (.fat16, 16384, 512, 16, 1, 8, 64, 16216),
        (.fat16, 32744, 4096, 12, 8, 8, 16, 4084),
        (.fat16, 32752, 4096, 16, 8, 8, 16, 4085),
        (.fat16, 32768, 0, 16, 1, 2, 127, 32480),            // 16 MB: FAT16 from here on
        (.fat16, 66078, 512, 16, 1, 8, 256, 65526),          // most FAT16 clusters seen
        (.fat16, 67584, 0, 16, 2, 8, 132, 33640),            // 33 MB, default
        (.fat16, 2_097_152, 0, 16, 32, 8, 256, 65518),       // 1 GB, default
        (.fat16, 4_194_304, 0, 16, 128, 8, 128, 32765),      // 2 GB, default
        (.fat16, 7_615_104, 65536, 16, 128, 6, 233, 59489),  // 3.7 GB
        (.fat32, 1_951_040, 4096, 32, 8, 4396, 1898, 242_856),
        (.fat32, 1_951_040, 512, 32, 1, 2794, 14987, 1_918_272),
        (.fat32, 131_072, 0, 32, 1, 6270, 961, 122_880),     // 64 MB, default
        (.fat32, 262_144, 0, 32, 2, 6206, 993, 126_976),     // 128 MB, default
        (.fat32, 524_287, 0, 32, 4, 6174, 1009, 129_023),
        (.fat32, 16_777_215, 0, 32, 8, 8270, 16345, 2_092_031),
        (.fat32, 16_777_216, 0, 32, 16, 8214, 8181, 1_047_040),  // 8 GB, default
        (.fat32, 33_554_432, 0, 32, 32, 8202, 8187, 1_047_808),  // 16 GB, default
        (.fat32, 73719, 512, 32, 1, 7168, 512, 65527),       // fewest FAT32 clusters
        (.fat32, 4_251_648, 512, 32, 1, 8446, 32641, 4_177_920),  // most FAT32 clusters
    ]

    @Test func fatLayoutsMatchWindows() throws {
        for (fs, sectors, cluster, bits, spc, rsv, fz, clusters) in Self.fatLayouts {
            let l = try FormatEx.fatLayout(fs: fs, partitionSize: sectors * 512, clusterSize: cluster)
            #expect(l.fatBits == bits && l.sectorsPerCluster == spc && l.reservedSectors == rsv && l.fatSectors == fz
                    && l.clusterCount == clusters, "\(fs) \(sectors) \(cluster): \(l)")
            #expect(l.totalSectors == UInt32(sectors) && l.rootEntries == (fs == .fat32 ? 0 : 512))
        }
    }

    static let fatRefusals: [(FileSystemType, UInt64, UInt32, FormatEx.Failure)] = [
        (.fat16, 59344, 8192, .clusterSizeTooBig),           // 30 MB
        (.fat16, 202_732, 1024, .clusterSizeTooSmall),       // 100 MB
        (.fat16, 202_688, 32768, .clusterSizeTooBig),
        (.fat16, 32768, 8192, .clusterSizeTooBig),
        (.fat16, 67584, 512, .clusterSizeTooSmall),
        (.fat16, 1_951_040, 8192, .clusterSizeTooSmall),     // 1 GB
        (.fat16, 1_950_976, 131_072, .clusterSizeTooBig),
        (.fat32, 73718, 512, .clusterSizeTooBig),
        (.fat32, 4_253_728, 512, .clusterSizeTooSmall),
        (.fat32, 202_732, 2048, .clusterSizeTooBig),         // 100 MB
        (.fat32, 1_951_040, 16384, .clusterSizeTooBig),      // 1 GB
        (.fat32, 1_951_040, 32768, .clusterSizeTooBig),
        (.fat32, 15_622_928, 1024, .clusterSizeTooSmall),    // 8 GB
        (.fat32, 62_302_584, 4096, .clusterSizeTooSmall),    // 31.9 GB
        (.fat32, 15_622_912, 131_072, .clusterSizeTooBig),
    ]

    @Test func fatRefusalsMatchWindows() {
        for (fs, sectors, cluster, failure) in Self.fatRefusals {
            #expect(throws: failure, "\(fs) \(sectors) \(cluster)") {
                try FormatEx.fatLayout(fs: fs, partitionSize: sectors * 512, clusterSize: cluster)
            }
        }
    }

    @Test func fatDefaultClusterSizes() {
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 64 * MB) == 512)
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 128 * MB - 512) == 1024)
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 256 * MB) == 2048)
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 8 * GB - 512) == 4096)
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 16 * GB - 512) == 8192)
        #expect(FormatEx.fat32DefaultClusterSize(partitionSize: 16 * GB) == 16384)
        #expect(FormatEx.exfatDefaultClusterSize(partitionSize: 256 * MB - 512) == 4096)
        #expect(FormatEx.exfatDefaultClusterSize(partitionSize: 256 * MB) == 32768)
        #expect(FormatEx.exfatDefaultClusterSize(partitionSize: 32 * GB - 512) == 32768)
        #expect(FormatEx.exfatDefaultClusterSize(partitionSize: 32 * GB) == 131_072)
    }

    @Test func fatBootSectorsMatchWindows() throws {
        // FAT16, 100 MB, 2 KB clusters, serial 306F-A0EF
        let f16 = try FormatEx.fatLayout(fs: .fat16, partitionSize: 202_732 * 512, clusterSize: 2048)
        #expect(Self.sum(FormatEx.fatBootSector(f16, hiddenSectors: 2048, serial: 0x306F_A0EF)) == 0xA9EF_74E9)
        // FAT12, 7 MB, default cluster, serial 408B-ADCE
        let f12 = try FormatEx.fatLayout(fs: .fat16, partitionSize: 14301 * 512, clusterSize: 0)
        #expect(Self.sum(FormatEx.fatBootSector(f12, hiddenSectors: 2048, serial: 0x408B_ADCE)) == 0x411F_5B9D)
        // FAT32, 1 GB, 4 KB clusters, serial 5494-B90E: sectors 0/6, 1 (label written), 7, 2/8 and 12
        let f32 = try FormatEx.fatLayout(fs: .fat32, partitionSize: 1_951_040 * 512, clusterSize: 4096)
        let boot = FormatEx.fatBootSector(f32, hiddenSectors: 2048, serial: 0x5494_B90E)
        #expect(Self.sum(boot) == 0x7084_DB75)
        #expect(Self.sum(FormatEx.fat32FSInfo(sectorSize: 512, freeCount: f32.clusterCount - 1, nextFree: 3)) == 0x8005_4C18)
        #expect(Self.sum(FormatEx.fat32FSInfo(sectorSize: 512)) == 0x801E_D818)
        #expect(Self.sum(FormatEx.fat32EmptyBootSector(sectorSize: 512)) == 0x8000_00D4)
        #expect(Self.sum(FormatEx.fat32BootCodeSector(sectorSize: 512)) == 0xE2C6_EA92)
        #expect(Array(boot[0..<11]) == [0xEB, 0x58, 0x90] + Array("MSDOS5.0".utf8))
        #expect(Array(boot[71..<90]) == Array("NO NAME    FAT32   ".utf8))
    }

    @Test func fatFirstSectors() throws {
        let f16 = try FormatEx.fatLayout(fs: .fat16, partitionSize: 202_732 * 512, clusterSize: 2048)
        #expect(Array(FormatEx.fatFirstSector(f16, labelWritten: true)[0..<5]) == [0xF8, 0xFF, 0xFF, 0xFF, 0])
        let f12 = try FormatEx.fatLayout(fs: .fat16, partitionSize: 14301 * 512, clusterSize: 0)
        #expect(Array(FormatEx.fatFirstSector(f12, labelWritten: true)[0..<4]) == [0xF8, 0xFF, 0xFF, 0])
        let f32 = try FormatEx.fatLayout(fs: .fat32, partitionSize: 1_951_040 * 512, clusterSize: 4096)
        #expect(Array(FormatEx.fatFirstSector(f32, labelWritten: true)[0..<12])
                == [0xF8, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F])
        #expect(FormatEx.fatFirstSector(f32, labelWritten: false)[7] == 0x0F)
    }

    @Test func fatLabelEntryMatchesWindows() {
        // written 2026-12-10 13:50:14 (local time) → wtime 0x6E47, wdate 0x5D8A
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 13, minute: 50, second: 14))!
        #expect(Self.sum(fatVolumeLabelEntry("RUFUSTEST", date: d, calendar: c) + [UInt8](repeating: 0, count: 480))
                == 0x1983_465B)
    }

    // sectors, cluster → (sectors per cluster, FAT offset, FAT length, cluster heap, clusters, root cluster)
    static let exfatLayouts: [(UInt64, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
        (1_951_040, 4096, 8, 128, 1912, 2048, 243_624, 12),          // 1 GB
        (524_287, 0, 8, 128, 520, 768, 65439, 6),                    // 256 MB - 512, default
        (524_288, 0, 64, 128, 128, 256, 8188, 4),                    // 256 MB, default
        (8_388_607, 4096, 8, 128, 8200, 8448, 1_047_519, 36),        // under 4 GB: 64 KB alignment
        (8_388_608, 4096, 8, 2048, 8200, 12288, 1_047_040, 36),      // 4 GB: 1 MB alignment
        (67_108_864, 0, 256, 2048, 2304, 6144, 262_120, 4),          // 32 GB, default
        (16384, 512, 1, 128, 129, 384, 16000, 18),                   // 8 MB
        (2048, 4096, 8, 128, 8, 256, 224, 5),                        // 1 MB
        (24576, 1 << 20, 2048, 2048, 2048, 4096, 10, 4),             // fewest clusters
        (786_432, 32 << 20, 65536, 65536, 65536, 131_072, 10, 4),
        (268_433_361, 512, 1, 2048, 2_097_136, 2_099_200, 266_334_161, 65037),  // 128 GB
    ]

    @Test func exfatLayoutsMatchWindows() throws {
        for (sectors, cluster, spc, fo, fl, heap, count, root) in Self.exfatLayouts {
            let l = try FormatEx.exfatLayout(partitionSize: sectors * 512, clusterSize: cluster)
            #expect(l.sectorsPerCluster == spc && l.fatOffset == fo && l.fatLength == fl && l.clusterHeapOffset == heap
                    && l.clusterCount == count && l.rootCluster == root, "\(sectors) \(cluster): \(l)")
        }
        #expect(throws: FormatEx.Failure.notDone) { try FormatEx.exfatLayout(partitionSize: 22528 * 512, clusterSize: 1 << 20) }
        #expect(throws: FormatEx.Failure.notDone) { try FormatEx.exfatLayout(partitionSize: 256 * MB, clusterSize: 32 << 20) }
        #expect(throws: FormatEx.Failure.notDone) { try FormatEx.exfatLayout(partitionSize: 202_728 * 512, clusterSize: 32 << 20) }
    }

    @Test func exfatStructuresMatchWindows() throws {
        // 1 GB, 4 KB clusters, serial CCBA-DFED, label RUFUSTEST
        let l = try FormatEx.exfatLayout(partitionSize: 1_951_040 * 512, clusterSize: 4096)
        let r = FormatEx.exfatBootRegion(l, partitionOffsetSectors: 2048, serial: 0xCCBA_DFED,
                                         oemParameters: [UInt8](repeating: 0, count: 512))
        #expect(Self.sum(r[0..<512]) == 0xE6A6_894A)
        #expect(Self.sum(r[512..<1024]) == 0x5CC5_DDA0)
        #expect(Self.sum(r[1024..<1536]) == 0xE870_4B0D)
        #expect(Self.sum(r[1536..<2048]) == 0x8000_00D4)
        #expect(Self.sum(r[5120..<5632]) == 0)
        // the boot checksum Windows wrote, repeated over sector 11
        #expect(Array(r[5632..<5640]) == [0x6D, 0x9D, 0xD9, 0x48, 0x6D, 0x9D, 0xD9, 0x48])
        #expect(Self.sum(r[5632..<6144]) == 0xEEEE_EEEC)
        #expect(FormatEx.exfatTableChecksum(FormatEx.exfatUpcaseTable) == 0xE619_D30D && FormatEx.exfatUpcaseTable.count == 5836)
        #expect(Array(FormatEx.exfatFAT(l)[0..<52]) == Self.hex(
            "f8ffffffffffffff03000000040000000500000006000000070000000800000009000000ffffffff0b000000ffffffffffffffff"))
        #expect(Array(FormatEx.exfatRootDirectory(l, label: "RUFUSTEST")[0..<96]) == Self.hex(
            "8309520055004600550053005400450053005400000000000000000000000000810000000000000000000000000000000000000002000000"
            + "f576000000000000820000000dd319e60000000000000000000000000a000000cc16000000000000"))
        #expect(Array(FormatEx.exfatBitmap(l)[0..<3]) == [0xFF, 0x07, 0x00] && FormatEx.exfatBitmap(l).count == 8 * 4096)
        // no label: an empty label entry (100 MB, 4 KB clusters)
        let n = try FormatEx.exfatLayout(partitionSize: 202_728 * 512, clusterSize: 4096)
        #expect(Array(FormatEx.exfatRootDirectory(n, label: "")[0..<96]) == Self.hex(
            "0300000000000000000000000000000000000000000000000000000000000000810000000000000000000000000000000000000002000000"
            + "5a0c000000000000820000000dd319e600000000000000000000000003000000cc16000000000000"))
    }

    @Test func labels() {
        #expect(FormatEx.validLabel("ABCDEFGHIJK", fs: .exfat))
        #expect(!FormatEx.validLabel("ABCDEFGHIJKL", fs: .exfat))
        #expect(FormatEx.validLabel("", fs: .fat32))
    }

    /// exFAT's ClusterCount is at most 2^32 - 11 (exFAT specification 3.1.9): one cluster more is FormatEx'
    /// FCC_CLUSTER_SIZE_TOO_SMALL ("Unsupported cluster size"), not a truncated count.
    @Test func exfatClusterCountLimit() throws {
        // 512-byte clusters: 4328790005 sectors leave a heap of exactly 0xFFFFFFF5 clusters after 33822720 sectors
        let max = try FormatEx.exfatLayout(partitionSize: 4_328_790_005 * 512, clusterSize: 512)
        #expect(max.clusterHeapOffset == 33_822_720 && max.clusterCount == 0xFFFF_FFF5)
        #expect(throws: FormatEx.Failure.clusterSizeTooSmall) {
            try FormatEx.exfatLayout(partitionSize: 4_328_790_006 * 512, clusterSize: 512)
        }
        // 3 TiB (the review's sparse image): 512-byte clusters are refused, the default 128 KB ones fit
        #expect(throws: FormatEx.Failure.clusterSizeTooSmall) { try FormatEx.exfatLayout(partitionSize: 3 * TB - MB, clusterSize: 512) }
        let d = try FormatEx.exfatLayout(partitionSize: 3 * TB - MB, clusterSize: 0)
        #expect(d.sectorsPerCluster == 256 && UInt64(d.clusterCount) == ((3 * TB - MB) / 512 - UInt64(d.clusterHeapOffset)) / 256)
    }

    /// A cluster smaller than a sector (or not a power of two) leaves no sectors per cluster: refused before any
    /// division, as "Unsupported cluster size".
    @Test func clusterSizeAgainstSectorSize() {
        for fs in [FileSystemType.fat16, .fat32] {
            #expect(throws: FormatEx.Failure.clusterSizeTooSmall) {
                try FormatEx.fatLayout(fs: fs, partitionSize: GB, sectorSize: 4096, clusterSize: 2048)
            }
            #expect(throws: FormatEx.Failure.clusterSizeTooBig) {
                try FormatEx.fatLayout(fs: fs, partitionSize: GB, sectorSize: 512, clusterSize: 3072)
            }
        }
        #expect(throws: FormatEx.Failure.clusterSizeTooSmall) {
            try FormatEx.exfatLayout(partitionSize: GB, sectorSize: 4096, clusterSize: 512)
        }
        #expect(throws: FormatEx.Failure.clusterSizeTooBig) {
            try FormatEx.exfatLayout(partitionSize: GB, sectorSize: 512, clusterSize: 6144)
        }
    }

    /// 4K-native sectors, as Windows' format writes them on a 4Kn drive (measured on a 1023 MB partition: FAT16,
    /// FAT32 with 4 KB clusters, exFAT). The boot sector and FAT32's boot code sector carry 0x55AA at 510 only,
    /// FAT32's empty third boot sector at the end of the sector only; exFAT's boot code stays in 512-byte pieces in
    /// sector 0, and its extended boot sectors end with 0xAA550000 (exFAT specification 3.2.1).
    @Test func fourKSectorBootSignatures() throws {
        for fs in [FileSystemType.fat16, .fat32] {
            let l = try FormatEx.fatLayout(fs: fs, partitionSize: (fs == .fat16 ? 512 : 4096) * MB, sectorSize: 4096,
                                           clusterSize: 0)
            #expect(l.bytesPerSector == 4096 && l.sectorsPerCluster >= 1)
            var sectors = [FormatEx.fatBootSector(l, hiddenSectors: 256, serial: 1)]
            if fs == .fat32 { sectors.append(FormatEx.fat32BootCodeSector(sectorSize: 4096)) }
            for s in sectors {
                #expect(s.count == 4096 && Array(s[510..<512]) == [0x55, 0xAA] && Array(s[4094..<4096]) == [0, 0])
            }
            if fs == .fat32 {
                let empty = FormatEx.fat32EmptyBootSector(sectorSize: 4096)
                #expect(empty.count == 4096 && Array(empty[510..<512]) == [0, 0] && Array(empty[4094..<4096]) == [0x55, 0xAA])
                #expect(empty.filter { $0 != 0 }.count == 2)
            }
            #expect(Array(sectors[0][11..<13]) == [0x00, 0x10])
            let info = FormatEx.fat32FSInfo(sectorSize: 4096)
            #expect(Array(info[508..<512]) == [0, 0, 0x55, 0xAA])
        }
        // The FAT follows both boot regions (24 sectors): with 4K sectors the 64 KB boundary of small volumes is
        // 16 sectors, the FAT starts at the next one (32), the cluster heap stays aligned to it
        for size in [64 * MB, 1000 * MB, 4 * GB - MB, 4 * GB, 64 * GB] {
            let l = try FormatEx.exfatLayout(partitionSize: size, sectorSize: 4096, clusterSize: 0)
            let boundary: UInt32 = size < FormatEx.exfatLargeAlignmentFrom ? 16 : 256
            #expect(l.fatOffset >= 24 && l.fatOffset % boundary == 0, "\(size)")
            #expect(l.clusterHeapOffset >= l.fatOffset + l.fatLength && l.clusterHeapOffset % boundary == 0, "\(size)")
            #expect(UInt64(l.clusterHeapOffset) + UInt64(l.clusterCount) * UInt64(l.sectorsPerCluster) <= size / 4096)
        }
        #expect(try FormatEx.exfatLayout(partitionSize: 1000 * MB, sectorSize: 4096, clusterSize: 0).fatOffset == 32)
        // 512-byte sectors are unchanged: the FAT at the boundary
        #expect(try FormatEx.exfatLayout(partitionSize: 1000 * MB, clusterSize: 0).fatOffset == 128)
        let x = try FormatEx.exfatLayout(partitionSize: 4 * GB, sectorSize: 4096, clusterSize: 0)
        let r = FormatEx.exfatBootRegion(x, partitionOffsetSectors: 256, serial: 1)
        #expect(r.count == 12 * 4096 && r[108] == 12 && Array(r[510..<512]) == [0x55, 0xAA])
        // Sector 0: the main code and both extended pieces, each 512-byte piece ending with 0x55AA
        #expect(Array(r[512..<520]) == [0x66, 0x50, 0xB0, 0x46, 0xE8, 0x48, 0xFF, 0x66])
        #expect(Array(r[1024..<1032]) == [0x66, 0x50, 0xB0, 0x41, 0xE8, 0x48, 0xFD, 0x66])
        #expect(Array(r[1022..<1024]) == [0x55, 0xAA] && Array(r[1534..<1536]) == [0x55, 0xAA])
        #expect(r[1536..<4096].allSatisfy { $0 == 0 })
        for i in 1...8 {
            let o = i * 4096
            #expect(Array(r[o + 4092..<o + 4096]) == [0, 0, 0x55, 0xAA], "sector \(i)")
            #expect(r[o..<o + 4092].allSatisfy { $0 == 0 }, "sector \(i)")
        }
        let sum = FormatEx.exfatBootChecksum(Array(r[0..<(11 * 4096)]), sectorSize: 4096)
        #expect(Array(r[(11 * 4096)..<(11 * 4096 + 4)]) == [UInt8(sum & 0xFF), UInt8(sum >> 8 & 0xFF), UInt8(sum >> 16 & 0xFF), UInt8(sum >> 24)])
    }

    static func hex(_ s: String) -> [UInt8] { FormatExNTFS.hex(s) }
}
