import Foundation
import Testing
@testable import RufusCore

/// Every expected value comes from a volume that Windows 11 FormatEx("NTFS") created in WinPE with Rufus' parameters
/// (removable drive, 512-byte sectors, quick format).
@Suite struct FormatExNTFSTests {
    // (partition bytes, cluster) → (total sectors, $MFT, $MFTMirr, $LogFile LCN, $LogFile bytes, $Bitmap LCN, $Bitmap bytes)
    static let layouts: [(UInt64, UInt32, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)] = [
        (7_319_552, 4096, 14295, 595, 2, 81, 2_097_152, 593, 224),                       // 8 MB
        (103_796_736, 4096, 202_727, 8447, 2, 7933, 2_097_152, 8445, 3168),               // 100 MB
        (267_366_400, 4096, 522_199, 21758, 2, 21099, 2_686_976, 21755, 8160),            // 256 MB
        (267_321_344, 65536, 522_111, 1359, 1, 1316, 2_686_976, 1357, 512),
        (998_932_480, 4096, 1_951_039, 81293, 2, 80080, 4_931_584, 81284, 30488),         // 1 GB
        (998_932_480, 8192, 1_951_039, 40646, 1, 40041, 4_931_584, 40643, 15248),
        (998_932_480, 16384, 1_951_039, 20323, 1, 20020, 4_931_584, 20321, 7624),
        (998_932_480, 32768, 1_951_039, 10161, 1, 10008, 4_947_968, 10159, 3816),
        (998_899_712, 65536, 1_950_975, 5080, 1, 5002, 4_980_736, 5078, 1912),
        (2_498_936_832, 4096, 4_880_735, 262_144, 2, 260_464, 6_799_360, 262_124, 76264),  // 2.5 GB: MFT at 1 GB
        (3_998_875_648, 65536, 7_810_303, 16384, 1, 16249, 8_716_288, 16382, 7632),
        (6_498_938_880, 4096, 12_693_239, 786_432, 2, 783_502, 11_796_480, 786_382, 198_336), // 6.5 GB: MFT at 3 GB
        (35_432_398_848, 16384, 69_203_903, 196_608, 1, 193_662, 47_972_352, 196_590, 270_328),
        (63_998_935_040, 4096, 124_997_919, 786_432, 2, 769_570, 67_108_864, 785_954, 1_953_096), // 64 MB $LogFile cap
        (63_998_918_656, 65536, 124_997_887, 49152, 1, 48125, 67_108_864, 49149, 122_072),
    ]

    @Test func layoutMatchesWindows() throws {
        for (size, cs, sectors, mft, mirr, log, logBytes, bitmap, bitmapBytes) in Self.layouts {
            let l = try FormatExNTFS.layout(partitionSize: size, sectorSize: 512, clusterSize: cs)
            #expect(l.totalSectors == sectors, "\(size)/\(cs)")
            #expect(l.mftLCN == mft, "\(size)/\(cs)")
            #expect(l.mftMirrLCN == mirr, "\(size)/\(cs)")
            #expect(l.logFileLCN == log, "\(size)/\(cs)")
            #expect(l.logFileBytes == logBytes, "\(size)/\(cs)")
            #expect(l.bitmapLCN == bitmap, "\(size)/\(cs)")
            #expect(l.bitmapBytes == bitmapBytes, "\(size)/\(cs)")
            #expect(l.mftBitmapLCN == mft - 1)
        }
    }

    /// A 4K-native drive: what Windows 11 (build 26300) reported for a 1023 MB partition it formatted on a 4096-byte
    /// sector NVMe disk (fsutil fsinfo ntfsinfo): 1 KB records, the MFT a third of the way in, its mirror at cluster 2.
    @Test func fourKSectorLayoutMatchesWindows() throws {
        let l = try FormatExNTFS.layout(partitionSize: 1_072_693_248, sectorSize: 4096, clusterSize: 0)
        #expect(l.bytesPerSector == 4096 && l.sectorsPerCluster == 1)
        #expect(l.totalSectors == 261_887 && l.clusterCount == 261_887)
        #expect(l.mftLCN == 0x15500 && l.mftMirrLCN == 2)
        #expect(l.clustersPerRecord == -10)   // 1 KB records
        #expect(ClusterMap(l).zone == 0x15500..<0x1D4E0)
        // the same bytes as on a 512-byte sector drive of that size, with one sector (4 KB) kept for the backup
        let e = try FormatExNTFS.layout(partitionSize: 1_072_693_248 - 3584, sectorSize: 512, clusterSize: 4096)
        #expect((l.mftLCN, l.mftMirrLCN, l.logFileLCN, l.logFileBytes, l.bitmapLCN, l.bitmapBytes)
                == (e.mftLCN + 1, e.mftMirrLCN, e.logFileLCN + 1, e.logFileBytes, e.bitmapLCN + 1, e.bitmapBytes))
        let boot = FormatExNTFS.bootFile(l, hiddenSectors: 256, serial: 0)
        #expect(boot.count == 8192 && FormatExNTFS.get16(boot, 0x0B) == 4096 && boot[0x0D] == 1)
        #expect(FormatExNTFS.get64(boot, 0x28) == 261_887 && FormatExNTFS.get64(boot, 0x30) == 0x15500)
        // every structure on whole sectors, as a 4K-native drive takes them
        let w = FormatExNTFS.structures(l, hiddenSectors: 256, label: "W4NTFS", fileTime: 134_414_002_921_718_256,
                                        notContentIndexed: true)
        #expect(w.allSatisfy { $0.offset % 4096 == 0 && $0.data.count % 4096 == 0 })
        let u = try #require(FormatExNTFS.upgrade(l, label: "W4NTFS", fileTime: 134_414_002_921_718_256, notContentIndexed: true,
                                                  mount: .init(134_414_002_921_718_256), guid: [UInt8](repeating: 0, count: 16)))
        #expect(u.allSatisfy { $0.offset % 4096 == 0 && $0.data.count % 4096 == 0 })
    }

    @Test func smallClustersPutTheSystemFilesWhereWindowsDoes() throws {
        // 1 GB: $UpCase, $AttrDef and the root index after $MFTMirr
        let a = try FormatExNTFS.layout(partitionSize: 998_932_480, sectorSize: 512, clusterSize: 4096)
        #expect((a.upcaseLCN, a.attrDefLCN, a.rootIndexLCN) == (3, 35, 36))
        let b = try FormatExNTFS.layout(partitionSize: 998_932_480, sectorSize: 512, clusterSize: 8192)
        #expect((b.upcaseLCN, b.attrDefLCN, b.rootIndexLCN) == (2, 18, 19))
        let c = try FormatExNTFS.layout(partitionSize: 998_899_712, sectorSize: 512, clusterSize: 65536)
        #expect((c.upcaseLCN, c.attrDefLCN, c.rootIndexLCN) == (2, 4, 5))
        #expect(c.mftBytes == 65536)
    }

    @Test func defaultClusterSizeIs4K() {
        #expect(FormatExNTFS.defaultClusterSize(volumeBytes: 998_936_064) == 4096)
        #expect(FormatExNTFS.defaultClusterSize(volumeBytes: 63_998_935_040) == 4096)
    }

    @Test func volumeSerialHighHalfIsComputeVolIdOfTheLowHalf() {
        // Serials Windows wrote: the high 32 bits are ComputeVolId() of the low 32 bits
        for serial: UInt64 in [0x02B8_43C4_B843_B4C7, 0x4E40_40EF_4040_DEF9, 0x0A3C_5CAA_3C5C_9315] {
            let lo = serial & 0xFFFF_FFFF
            #expect(UInt64(FormatEx.volumeSerial(fileTime: lo)) == serial >> 32)
        }
        // and the low 32 bits are ComputeVolId() of the time, as on FAT and exFAT
        #expect(FormatExNTFS.volumeSerial(fileTime: 134_414_189_529_348_710) & 0xFFFF_FFFF
                == UInt64(FormatEx.volumeSerial(fileTime: 134_414_189_529_348_710)))
    }

    @Test func bootSectorFields() throws {
        let l = try FormatExNTFS.layout(partitionSize: 63_998_918_656, sectorSize: 512, clusterSize: 65536)
        let b = FormatExNTFS.bootFile(l, hiddenSectors: 673_187_840, serial: 0x0A3C_5CAA_3C5C_9315)
        func u(_ o: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[o + $1]) << (8 * UInt64($1)) } }
        #expect(Array(b[0..<11]) == [0xEB, 0x52, 0x90] + Array("NTFS    ".utf8))
        #expect(u(0x0B, 2) == 512 && b[0x0D] == 128 && b[0x15] == 0xF8)
        #expect(u(0x18, 2) == 63 && u(0x1A, 2) == 255 && u(0x1C, 4) == 673_187_840 && b[0x24] == 0x80)
        #expect(u(0x28, 8) == 124_997_887 && u(0x30, 8) == 49152 && u(0x38, 8) == 1)
        #expect(b[0x40] == 0xF6 && b[0x44] == 0xF4)   // 1 KB records, 4 KB index blocks
        #expect(u(0x48, 8) == 0x0A3C_5CAA_3C5C_9315)
        #expect(b[510] == 0x55 && b[511] == 0xAA)
        let small = try FormatExNTFS.layout(partitionSize: 998_932_480, sectorSize: 512, clusterSize: 4096)
        #expect(FormatExNTFS.bootFile(small, hiddenSectors: 2048, serial: 0)[0x44] == 1)
    }

    /// FixedMedia (Windows 11 build 26300, FormatEx on a fixed USB disk): byte 0x26 of the boot sector and the root's
    /// security descriptor differ from RemovableMedia; nothing else does.
    @Test func fixedMediaBootSectorAndRootDescriptor() throws {
        let l = try FormatExNTFS.layout(partitionSize: 8_588_886_016, sectorSize: 512, clusterSize: 4096)
        let removable = FormatExNTFS.bootFile(l, hiddenSectors: 2048, serial: 1)
        var fixed = FormatExNTFS.bootFile(l, hiddenSectors: 2048, serial: 1, fixedMedia: true)
        #expect(removable[0x26] == 0 && fixed[0x26] == 0x80)
        fixed[0x26] = 0
        #expect(fixed == removable)
        func root(_ fixedMedia: Bool) -> [UInt8] {
            var r = Array(FormatExNTFS.mft(l, label: "T", time: 1, notContentIndexed: true, fixedMedia: fixedMedia)[5120..<6144])
            FormatExNTFS.unprotect(&r, usaOffset: 0x30)
            return r
        }
        let header = FormatExNTFS.hex("50000000000100000000180000000200e400000018000000")
        let r = root(true)
        let at = try #require((0..<(r.count - header.count)).first { Array(r[$0..<($0 + header.count)]) == header })
        #expect(Array(r[(at + 24)..<(at + 24 + 228)]) == FormatExNTFS.rootSDFixed)
        #expect(FormatExNTFS.get32(r, 0x18) - FormatExNTFS.get32(root(false), 0x18)
                == 256 - (24 + FormatExNTFS.rootSD.count + 7) / 8 * 8)   // the attribute grows, nothing moves
    }

    @Test func logFileSize() {
        #expect(FormatExNTFS.logFileSize(volumeBytes: 7_318_528) == 2_097_152)          // 2 MB minimum
        #expect(FormatExNTFS.logFileSize(volumeBytes: 267_365_888) == 2_686_976)        // 1/100, 16 KB aligned
        #expect(FormatExNTFS.logFileSize(volumeBytes: 998_931_968) == 4_931_584)        // 4 MB + (size - 400 MB) / 800
        #expect(FormatExNTFS.logFileSize(volumeBytes: 63_998_934_528) == 67_108_864)    // 64 MB maximum
    }

    @Test func upcaseTableIsWindows() {
        let t = FormatExNTFS.upcaseTable()
        #expect(t.count == 65536)
        #expect(t[0x61] == 0x41 && t[0x7A] == 0x5A && t[0xE9] == 0xC9 && t[0xFF] == 0x178 && t[0x3B1] == 0x391)
        #expect(t[0x41] == 0x41 && t[0xDF] == 0xDF && t[0xFFFF] == 0xFFFF)
        #expect(FormatExNTFS.upcaseFile().count == 131_072)
        #expect(FormatExNTFSData.attrDef.count == 2400 && FormatExNTFSData.bootCode.count == 4790)
    }

    @Test func labelLimit() {
        #expect(FormatExNTFS.validLabel(String(repeating: "A", count: 32)))
        #expect(!FormatExNTFS.validLabel(String(repeating: "A", count: 33)))
    }
}
