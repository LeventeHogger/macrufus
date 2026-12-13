import Foundation
import Testing
@testable import RufusCore

/// Every expected value comes from a volume that Windows 11 FormatEx("UDF") created in WinPE with Rufus' parameters
/// (removable drive, 512-byte sectors, quick format).
@Suite struct FormatExUDFTests {
    // partition bytes → (last block, reserve VDS, partition blocks, bitmap bytes in the PD, root block, free blocks)
    static let layouts: [(UInt64, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
        (7_322_112, 14300, 14272, 13728, 2048, 36, 13722),                         // 8 MB
        (103_799_808, 202_733, 202_688, 202_176, 25600, 82, 202_124),              // 100 MB
        (998_936_064, 1_951_046, 1_951_008, 1_950_496, 244_224, 509, 1_950_017),   // 1 GB
        (35_432_409_600, 69_203_924, 69_203_904, 69_203_360, 8_650_752, 16928, 69_186_462),
        (63_998_936_064, 124_997_921, 124_997_888, 124_997_376, 15_624_704, 30549, 124_966_857),
    ]

    @Test func layoutMatchesWindows() throws {
        for (size, last, rvds, len, bitmap, root, free) in Self.layouts {
            let l = try FormatExUDF.layout(partitionSize: size, sectorSize: 512)
            #expect(l.lastBlock == last, "\(size)")
            #expect(l.reserveVDS == rvds, "\(size)")
            #expect(l.partitionLength == len, "\(size)")
            #expect(l.bitmapBlocks * 512 == bitmap, "\(size)")
            #expect(l.rootBlock == root, "\(size)")
            #expect(l.partitionLength - l.usedBlocks == free, "\(size)")
        }
    }

    @Test func unallocatedSpaceDescriptorExtents() throws {
        let a = try FormatExUDF.layout(partitionSize: 998_936_064, sectorSize: 512)
        #expect(a.unallocated.map { [$0.0, $0.1] } == [[76, 20], [112, 16], [144, 112], [257, 31], [1_950_784, 6],
                                                       [1_950_791, 217], [1_951_024, 22]])
        let b = try FormatExUDF.layout(partitionSize: 63_998_936_064, sectorSize: 512)
        #expect(b.unallocated.map { [$0.0, $0.1] }.suffix(3) == [[124_997_664, 1], [124_997_666, 222], [124_997_904, 17]])
    }

    @Test func timestampIsLocalTimeWithTheZone() {
        // A PVD recording time Windows wrote in WinPE (UTC-8) and the volume set identifier it derived from it
        let t = FormatExUDF.Timestamp(fileTime: 134_414_190_218_301_000, timeZoneMinutes: -480)
        #expect(t.bytes == [0x20, 0x1E, 0xEA, 0x07, 0x0C, 0x0A, 0x0F, 0x1E, 0x15, 0x53, 0x01, 0x00])
        #expect(t.volumeSetPrefix == "0F1E1553")
        #expect(FormatExUDF.Timestamp(fileTime: 116_444_736_000_000_000, timeZoneMinutes: 60).bytes.prefix(9)
                == [0x3C, 0x10, 0xB2, 0x07, 1, 1, 1, 0, 0])
    }

    @Test func partitionDescriptorTagMatchesWindows() throws {
        // The PD has no time fields: its tag (checksum, CRC) equals the 1 GB volume's
        let l = try FormatExUDF.layout(partitionSize: 998_936_064, sectorSize: 512)
        let t = FormatExUDF.Timestamp(fileTime: 134_414_190_218_301_000, timeZoneMinutes: -480)
        let vds = FormatExUDF.volumeDescriptors(l, label: "RUFUSTEST", times: .init(t), start: 96)
        #expect(Array(vds[512..<528]) == [0x05, 0x00, 0x03, 0x00, 0x31, 0x00, 0x01, 0x00, 0x67, 0x6F, 0xF0, 0x01,
                                          0x61, 0x00, 0x00, 0x00])
        #expect(vds.count == 16 * 512)
    }

    @Test func labelIsUncompressedUnicode() throws {
        // LVD Logical Volume Identifier of a 32-character label: compression ID 16, length byte 65
        let l = try FormatExUDF.layout(partitionSize: 998_936_064, sectorSize: 512)
        let label = "ABCDEFGHIJKLMNOPQRSTUVWXYZ012345"
        let vds = FormatExUDF.volumeDescriptors(l, label: label, times: .init(.init(fileTime: 0, timeZoneMinutes: 0)), start: 96)
        let lvid = Array(vds[1024 + 84..<1024 + 212])
        #expect(lvid[0] == 16 && lvid[1] == 0 && lvid[2] == 0x41 && lvid[127] == 65)
        let empty = FormatExUDF.volumeDescriptors(l, label: "", times: .init(.init(fileTime: 0, timeZoneMinutes: 0)), start: 96)
        #expect(empty[1024 + 84..<1024 + 212].allSatisfy { $0 == 0 })
        // The PVD's Volume Identifier is always "UDF Volume"
        #expect(Array(vds[24..<35]) == [8] + Array("UDF Volume".utf8))
    }

    /// A 4K-native drive: uudf's block numbers with 4 KB blocks, a block per recognition descriptor, every length
    /// in 4 KB blocks.
    /// Windows 11 (build 26300) on a 4K-native 1 GB drive (a partition of 261,888 sectors at LBA 256)
    @Test func fourKBlocks() throws {
        let l = try FormatExUDF.layout(partitionSize: 1_072_693_248, sectorSize: 4096)
        #expect(l.blockSize == 4096)
        #expect(l.lastBlock == 261_887 && l.secondAnchor == 261_631 && l.reserveVDS == 261_856)
        #expect(l.partitionLength == 261_312 && l.mainVDS == 32 && l.integritySequence == 64)
        #expect(l.recognitionBlock == 8 && l.recognitionEnd == 10)
        #expect(l.unallocated.map { [$0.0, $0.1] } == [[10, 22], [48, 16], [66, 190], [257, 31], [261_600, 31],
                                                       [261_632, 224], [261_872, 15]])
        #expect(l.bitmapBlocks == 8 && l.rootBlock == 40)
        let t = FormatExUDF.Times(.init(fileTime: 134_414_190_218_301_000, timeZoneMinutes: 60))
        let s = FormatExUDF.structures(l, label: "W4UDF", times: t)
        #expect(s.allSatisfy { $0.data.count % 4096 == 0 })
        // the recognition descriptors 2 KB apart, as on smaller blocks
        let vrs = try #require(s.first { $0.block == 8 }).data
        #expect(vrs.count == 2 * 4096 && Array(vrs[1..<6]) == Array("BEA01".utf8) && Array(vrs[2049..<2054]) == Array("NSR03".utf8)
                && Array(vrs[4097..<4102]) == Array("TEA01".utf8))
        let vds = FormatExUDF.volumeDescriptors(l, label: "W4UDF", times: t, start: 32)
        #expect(vds.count == 16 * 4096)
        #expect(FormatExNTFS.get32(vds, 2 * 4096 + 212) == 4096)        // LVD logical block size
        #expect(FormatExNTFS.get32(vds, 2 * 4096 + 432) == 8192 && FormatExNTFS.get32(vds, 2 * 4096 + 436) == 64)
        #expect(FormatExNTFS.get32(vds, 4096 + 64) == Int(l.bitmapBlocks) * 4096)
        let a = FormatExUDF.anchor(l, at: 256)
        #expect(a.count == 4096 && FormatExNTFS.get32(a, 16) == 16 * 4096 && FormatExNTFS.get32(a, 20) == 32)
        // UDF 2.01, as on 512-byte sectors; the integrity sequence 8 KB
        let lvid = FormatExUDF.integritySequence(l, times: t)
        #expect(lvid.count == 2 * 4096)
        #expect(FormatExNTFS.get16(lvid, 128) == 0x201 && FormatExNTFS.get16(lvid, 132) == 0x201)
        #expect(FormatExNTFS.get32(lvid, 80) == 261_302 && FormatExNTFS.get32(lvid, 84) == 261_312)
    }

    @Test func spaceBitmapMarksTheSystemBlocksUsed() throws {
        let l = try FormatExUDF.layout(partitionSize: 7_322_112, sectorSize: 512)
        let b = FormatExUDF.spaceBitmap(l)
        #expect(b.count == 2048)
        #expect(b[24] == 0xFE)                       // block 0: the FSD
        #expect(b[24 + 4] == 0xE0 && b[24 + 5] == 0xFF)   // blocks 32...36: the bitmap and the root
        #expect(b[24 + Int(l.partitionLength / 8) - 1] == 0xFF)
    }
}
