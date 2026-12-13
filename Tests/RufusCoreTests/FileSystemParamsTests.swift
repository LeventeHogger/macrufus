import Foundation
import Testing
@testable import RufusCore

@Suite struct FileSystemParamsTests {
    @Test func nbStepsAndLargeFAT32Dispatch() {
        // rufus.c: const int nb_steps[FS_MAX] = { 5, 5, 12, 1, 10, 1, 1, 1, 1 };
        #expect(rufusNbSteps == [5, 5, 12, 1, 10, 1, 1, 1, 1])
        // format.c:673: DiskSize > LARGE_FAT32_SIZE (strictly), Alt-L, or FP_LARGE_FAT32
        #expect(!RufusFormat.usesLargeFAT32(fs: .fat32, diskSize: 32 * GB, forceLargeFAT32: false, flagLargeFAT32: false))
        #expect(RufusFormat.usesLargeFAT32(fs: .fat32, diskSize: 32 * GB + 512, forceLargeFAT32: false, flagLargeFAT32: false))
        #expect(RufusFormat.usesLargeFAT32(fs: .fat32, diskSize: 4 * GB, forceLargeFAT32: true, flagLargeFAT32: false))
        #expect(RufusFormat.usesLargeFAT32(fs: .fat32, diskSize: 4 * GB, forceLargeFAT32: false, flagLargeFAT32: true))
        #expect(!RufusFormat.usesLargeFAT32(fs: .exfat, diskSize: 64 * GB, forceLargeFAT32: true, flagLargeFAT32: true))
    }

    @Test func udfDurationEstimate() {
        // dur_secs = DiskSize / 1 GiB / 3.1; only > 20 s is shown
        #expect(RufusFormat.udfDuration(diskSize: 32 * GB) == (0, 0))       // 10 s
        #expect(RufusFormat.udfDuration(diskSize: 128 * GB) == (0, 41))     // 41.29 s
        #expect(RufusFormat.udfDuration(diskSize: 1024 * GB) == (5, 30))    // 330.3 s
    }

    @Test func largeFAT32GeometryByHand() throws {
        // 4 GiB - 1 MiB partition at 1 MiB, 4 KiB clusters:
        // FatSize = (8386560 - 0 + 2*8) / (8*512/4 + 2) + 1 = 8175
        // SystemArea = 32 + 2*8175 = 16382 → 16384 (1 MiB aligned) → reserved = 34
        // Clusters = (8386560 - 34 - 16350) / 8 = 1046272
        let g = try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 4 * GB - MB, bytesPerSector: 512, clusterSize: 4096)
        #expect(g.totalSectors == 8_386_560)
        #expect(g.fatSize == 8175)
        #expect(g.reservedSectors == 34)
        #expect(g.clusterCount == 1_046_272)
        #expect(g.freeCount == 1_046_271)
        #expect(g.hiddenSectors == 2048)
        #expect(g.rootDirSector == 16384)
        let bs = g.bootSector(volumeID: 0x1D02_3578)
        #expect(Array(bs[0..<11]) == [0xEB, 0x58, 0x90] + Array("MSWIN4.1".utf8))
        #expect(bs[13] == 8 && bs[14] == 34 && bs[16] == 2 && bs[21] == 0xF8 && bs[24] == 63 && bs[26] == 255)
        #expect(bs[64] == 0x80 && bs[66] == 0x29 && bs[67] == 0x78 && bs[70] == 0x1D)
        #expect(String(decoding: bs[71..<90], as: UTF8.self) == "NO NAME    FAT32   ")
        #expect(bs[510] == 0x55 && bs[511] == 0xAA)
        let fsi = g.fsInfoSector()
        #expect(Array(fsi[0..<4]) == [0x52, 0x52, 0x61, 0x41] && Array(fsi[484..<488]) == [0x72, 0x72, 0x41, 0x61])
        #expect(Array(fsi[492..<496]) == [3, 0, 0, 0] && Array(fsi[508..<512]) == [0, 0, 0x55, 0xAA])
        #expect(Array(g.firstFATSector()[0..<12]) == [0xF8, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, 0x0F])
    }

    @Test func largeFAT32DefaultsAndLimits() {
        #expect(LargeFAT32Geometry.defaultClusterSize(partitionLength: 63 * MB) == 512)
        #expect(LargeFAT32Geometry.defaultClusterSize(partitionLength: 7 * GB) == 4096)
        #expect(LargeFAT32Geometry.defaultClusterSize(partitionLength: 64 * GB) == 32768)
        #expect(LargeFAT32Geometry.defaultClusterSize(partitionLength: 2 * TB) == 65536)
        // < 65536 sectors
        #expect(throws: LargeFAT32Geometry.Failure.tooSmall) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 30 * MB, bytesPerSector: 512, clusterSize: 512)
        }
        // 64 KiB clusters on 1 GiB: < 65536 clusters
        #expect(throws: LargeFAT32Geometry.Failure.tooFewClusters) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: GB, bytesPerSector: 512, clusterSize: 65536)
        }
        #expect(throws: LargeFAT32Geometry.Failure.tooBig) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 2 * TB, bytesPerSector: 512, clusterSize: 0)
        }
    }

    /// Cluster sizes that leave no valid bSecPerClus: Rufus divides by zero (smaller than a sector) or wraps the BYTE
    /// (over 128 sectors); MacRufus refuses them with the cluster count messages and their error codes.
    @Test func largeFAT32ClusterSizeAgainstSectorSize() throws {
        #expect(throws: LargeFAT32Geometry.Failure.tooManyClusters) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 100 * GB, bytesPerSector: 4096, clusterSize: 2048)
        }
        // 100 GB with 128 KB clusters (the review's case, a crash before)
        #expect(throws: LargeFAT32Geometry.Failure.tooFewClusters) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 100 * GB, bytesPerSector: 512, clusterSize: 131_072)
        }
        // 128 sectors per cluster is the largest: 64 KB on 512-byte sectors, 512 KB on 4K sectors
        let g = try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 100 * GB, bytesPerSector: 512, clusterSize: 65536)
        #expect(g.sectorsPerCluster == 128 && g.bootSector(volumeID: 0)[13] == 128)
        let g4 = try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 2 * TB, bytesPerSector: 4096, clusterSize: 512 * 1024)
        #expect(g4.sectorsPerCluster == 128)
        #expect(throws: LargeFAT32Geometry.Failure.tooFewClusters) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 2 * TB, bytesPerSector: 4096, clusterSize: 1024 * 1024)
        }
        // 2.1 TB on 512-byte sectors: over 0xFFFFFFFF sectors
        #expect(throws: LargeFAT32Geometry.Failure.tooBig) {
            try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 2200 * GB, bytesPerSector: 512, clusterSize: 0)
        }
    }

    /// 4K sectors: the boot signature at 510 (where Windows checks it) and at the end of the sector
    /// (format_fat32.c:333-346); FSInfo keeps its trail signature at 508.
    @Test func largeFAT32FourKSectors() throws {
        let g = try LargeFAT32Geometry.compute(partitionOffset: MB, partitionLength: 64 * GB, bytesPerSector: 4096, clusterSize: 0)
        #expect(g.bytesPerSector == 4096 && g.sectorsPerCluster == 8 && g.hiddenSectors == 256)
        // 1 MB alignment is 256 sectors: SystemArea = 32 + 2 * FatSize rounded up to it
        #expect((UInt64(g.reservedSectors) + 2 * UInt64(g.fatSize)) % 256 == 0)
        let b = g.bootSector(volumeID: 0)
        #expect(b.count == 4096 && Array(b[510..<512]) == [0x55, 0xAA] && Array(b[4094..<4096]) == [0x55, 0xAA])
        #expect(Array(g.fsInfoSector()[508..<512]) == [0, 0, 0x55, 0xAA])
    }

    @Test func volumeIDFromFATSpecExample() {
        // format_fat32.c comment: 26 Dec 95, 9:55 PM and 41.94 s → serial 3578:1d02 ... as Rufus computes it:
        // lo = 0x0C1A + 0x295E = 0x3578, hi = 0x1537 + 0x07CB = 0x1D02
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: 1995, month: 12, day: 26, hour: 21, minute: 55, second: 41, nanosecond: 945_000_000))!
        #expect(fatVolumeID(d, calendar: c) == 0x1D02_3578)
    }

    @Test func fatLabelEntry() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        let d = c.date(from: DateComponents(year: 2024, month: 3, day: 5, hour: 13, minute: 7, second: 9))!
        let e = fatVolumeLabelEntry("MY LABEL", date: d, calendar: c)
        #expect(e.count == 32)
        #expect(String(decoding: e[0..<11], as: UTF8.self) == "MY LABEL   ")
        #expect(e[11] == 0x08)
        // time 13:07:08 → 13<<11 | 7<<5 | 4 = 0x68E4; date (44<<9 | 3<<5 | 5) = 0x5865
        #expect(e[22] == 0xE4 && e[23] == 0x68 && e[24] == 0x65 && e[25] == 0x58)
    }
}

@Test func mkntfsArgumentsMatchFormatEx() {
    let a = FormatExNTFS.mkntfsArguments(device: "/dev/rdisk4s1", offset: 1_048_576, sectorSize: 512, clusterSize: 4096,
                                         label: "CCCOMA_X64FRE_EN-US_DV9", quick: true, disableIndexing: true)
    #expect(a == ["mkntfs", "-F", "-v", "-f", "-s", "512", "-p", "2048", "-H", "255", "-S", "63", "-c", "4096",
                  "-L", "CCCOMA_X64FRE_EN-US_DV9", "-I", "/dev/rdisk4s1"])
    let b = FormatExNTFS.mkntfsArguments(device: "x", offset: 4096 * 256, sectorSize: 4096, clusterSize: 0, label: "",
                                         quick: false, disableIndexing: false)
    #expect(b == ["mkntfs", "-F", "-v", "-s", "4096", "-p", "256", "-H", "255", "-S", "63", "x"])
}

@Test func extRulesMatchFormatExtFs() {
    #expect(FormatExtFs.effectiveName(.ext2).name == "ext2" && FormatExtFs.effectiveName(.ext2).note == nil)
    #expect(FormatExtFs.effectiveName(.ext4) == ("ext3", "ext4 file system is not supported, defaulting to ext3"))
}
