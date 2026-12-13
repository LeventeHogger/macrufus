import Foundation
import Testing
@testable import RufusCore

@Suite struct PartitionPlan {
    let size8G: UInt64 = 8 * 1024 * 1024 * 1024
    let track: UInt64 = 63 * 512

    @Test func matchesValidatedLayoutForMainAndUEFINTFS() throws {
        // Offsets and sizes validated against Rufus on Windows: (main offset, main size, UEFI:NTFS offset, size)
        let validated: [PartitionStyle: [UInt64]] = [
            .mbr: [1_048_576, 8_587_804_672, 8_588_869_632, 1_064_448],
            .gpt: [1_048_576, 8_587_771_904, 8_588_837_376, 1_064_448],
        ]
        for style in [PartitionStyle.mbr, .gpt] {
            let old = validated[style]!
            let new = try RufusPartitionPlan.compute(style: style, fileSystem: .ntfs, bootable: true, extra: .uefiNTFS,
                                                     diskSize: size8G, sectorSize: 512, clusterSize: 4096,
                                                     oldBIOSFixes: false, writeAsESP: false, persistenceSize: 0,
                                                     uefiNTFSSize: 1 * MB)
            #expect(new.partitions.map(\.offset) == [old[0], old[2]])
            #expect(new.partitions.map(\.size) == [old[1], old[3]])
            #expect(new.uefiNTFSIndex == 1)
        }
    }

    @Test func oldBIOSFixesMatchValidatedLayout() throws {
        let new = try RufusPartitionPlan.compute(style: .mbr, fileSystem: .fat32, bootable: true, extra: .compat,
                                                 diskSize: size8G, sectorSize: 512, clusterSize: 0, oldBIOSFixes: true,
                                                 writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        // Cylinder-aligned main partition (two tracks in) and a one-track extra partition at the end
        #expect(new.partitions.map(\.offset) == [64_512, 8_589_901_824])
        #expect(new.partitions.map(\.size) == [8_589_837_312, 32_256])
        #expect(new.partitions.map(\.mbrType) == [0x0C, 0xEA])
        #expect(new.partitions[0].bootIndicator)
    }

    @Test func persistenceAndUEFINTFSOrder() throws {
        // CreatePartition(): extras are laid out from the end in reverse order: [main][casper][uefi:ntfs]
        let persistence: UInt64 = 1 * GB + 12345
        let p = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .fat32, bootable: true, extra: [.persistence, .uefiNTFS],
                                               diskSize: size8G, sectorSize: 512, clusterSize: 0, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: persistence, uefiNTFSSize: 1 * MB)
        #expect(p.partitions.map(\.name) == ["Main Data Partition", "Linux Persistence", "UEFI:NTFS"])
        let last = size8G - 33 * 512
        let uSize = (1 * MB + track - 1) / track * track
        let uOff = (last - uSize) / track * track
        let cSize = (persistence + track - 1) / track * track
        let cOff = (uOff - cSize) / track * track
        #expect(p.partitions[2].offset == uOff && p.partitions[2].size == uSize)
        #expect(p.partitions[1].offset == cOff && p.partitions[1].size == cSize)
        #expect(p.partitions[0].size == (cOff - 1 * MB) / track * track / 512 * 512)
        #expect(p.partitions.map(\.gptType) == [RufusPartitionPlan.microsoftData, RufusPartitionPlan.linuxData,
                                                RufusPartitionPlan.microsoftData])
        #expect(p.partitions[2].gptAttributes == RufusPartitionPlan.noDriveLetter)
        #expect(p.casperIndex == 1 && p.uefiNTFSIndex == 2)
    }

    @Test func espAndMSRUpFront() throws {
        let p = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .ntfs, bootable: true, extra: [.esp, .msr],
                                               diskSize: size8G, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        #expect(p.partitions.map(\.name) == ["EFI System Partition", "Microsoft Reserved Partition", "Main Data Partition"])
        let msrOff = (1 * MB + 260 * MB + track - 1) / track * track / 4096 * 4096
        #expect(p.partitions[1].offset == msrOff)
        let mainOff = (msrOff + 128 * MB + track - 1) / track * track / 4096 * 4096
        #expect(p.partitions[2].offset == mainOff && p.mainIndex == 2 && p.espIndex == 0)
    }

    @Test func mbrTypesPerFileSystem() throws {
        let expected: [(FileSystemType, UInt8)] = [(.fat16, 0x0E), (.fat32, 0x0C), (.ntfs, 0x07), (.exfat, 0x07),
                                                   (.udf, 0x07), (.ext2, 0x83), (.ext3, 0x83), (.ext4, 0x83)]
        for (fs, t) in expected {
            let p = try RufusPartitionPlan.compute(style: .mbr, fileSystem: fs, bootable: false, extra: [],
                                                   diskSize: size8G, sectorSize: 512, clusterSize: 0, oldBIOSFixes: false,
                                                   writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
            #expect(p.main.mbrType == t)
            #expect(!p.main.bootIndicator)
        }
    }

    @Test func writeAsESPCapsAt1GB() throws {
        let p = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .fat32, bootable: true, extra: [],
                                               diskSize: size8G, sectorSize: 512, clusterSize: 0, oldBIOSFixes: false,
                                               writeAsESP: true, persistenceSize: 0, uefiNTFSSize: 0)
        #expect(p.main.name == "EFI System Partition" && p.main.gptType == RufusPartitionPlan.genericESP)
        #expect(p.main.size == (1 * GB) / track * track / 512 * 512)
    }

    @Test func gptTablesAreConsistent() throws {
        let p = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .ntfs, bootable: true, extra: .uefiNTFS,
                                               diskSize: size8G, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 1 * MB)
        let (pri, bak) = p.gptAreas(diskGUID: UUID(), partGUIDs: [UUID(), UUID()])
        #expect(pri.count == 34 * 512 && bak.count == 33 * 512)
        #expect(pri[512..<520] == Data("EFI PART".utf8))
        #expect(bak[(32 * 512)..<(32 * 512 + 8)] == Data("EFI PART".utf8))
        #expect(pri[0x1C2] == 0xEE && pri[510] == 0x55 && pri[511] == 0xAA)
    }

    @Test func extraPartitionRules() {
        var r = ImgReport(); r.hasEFI = 1; r.hasBootmgr = true
        var j = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 16 * GB, mediaName: ""))
        j.bootType = .image; j.fileSystem = .ntfs; j.targetType = .uefi; j.partitionStyle = .gpt
        #expect(RufusPartitionPlan.Extra.forJob(j, report: r) == .uefiNTFS)
        j.targetType = .bios; j.partitionStyle = .mbr
        #expect(RufusPartitionPlan.Extra.forJob(j, report: r) == [])          // Windows installer, BIOS target
        j.allowDualUEFIBIOS = true
        #expect(RufusPartitionPlan.Extra.forJob(j, report: r) == .uefiNTFS)   // Alt-E dual mode
        j.fileSystem = .fat32
        #expect(RufusPartitionPlan.Extra.forJob(j, report: r) == [])
        j.oldBIOSFixes = true
        #expect(RufusPartitionPlan.Extra.forJob(j, report: r) == .compat)
        var l = ImgReport(); l.hasEFI = 1; l.slVersion = 0x0603; l.isISO = true
        var k = FormatJob(device: j.device); k.bootType = .image; k.fileSystem = .fat32; k.persistenceSize = 1 * GB
        #expect(RufusPartitionPlan.Extra.forJob(k, report: l) == .persistence)
        k.writeAsImage = true
        #expect(RufusPartitionPlan.Extra.forJob(k, report: l) == [])
        var u = FormatJob(device: j.device); u.bootType = .uefiNTFS
        #expect(RufusPartitionPlan.Extra.forJob(u, report: ImgReport()) == .uefiNTFS)
    }

    @Test func ntfsLabel() {
        #expect(sanitizedNTFSLabel("Win.11\tx") == "Win_11_x")
        #expect(sanitizedNTFSLabel(String(repeating: "a", count: 40)).count == 32)
        #expect(sanitizedFATLabel("ab😀cd") == "AB__CD")
    }
}

/// 4K-native drives: CreatePartition() works in bytes and the tables in 4096-byte LBAs (drive.c:2432, 2582-2583)
@Suite struct PartitionPlanFourK {
    func le<T: FixedWidthInteger>(_ b: [UInt8], _ o: Int, _: T.Type) -> T {
        (0..<MemoryLayout<T>.size).reduce(T(0)) { $0 | T(b[o + $1]) << (8 * $1) }
    }

    @Test(arguments: [PartitionStyle.mbr, .gpt])
    func tablesInFourKSectors(style: PartitionStyle) throws {
        let ss: UInt64 = 4096, size: UInt64 = 64 * GB
        let p = try RufusPartitionPlan.compute(style: style, fileSystem: .ntfs, bootable: true, extra: [.uefiNTFS],
                                               diskSize: size, sectorSize: ss, clusterSize: 0, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 1 * MB)
        // 1 MB aligned main partition, every partition on whole 4K sectors, before the backup GPT
        #expect(p.partitions[p.mainIndex].offset == 1 * MB)
        for q in p.partitions { #expect(q.offset % ss == 0 && q.size % ss == 0 && q.offset + q.size <= size) }
        if style == .gpt { #expect(p.partitions.allSatisfy { $0.offset + $0.size <= size - 33 * ss }) }
        let guids = p.partitions.map { _ in UUID() }
        let bytes: [UInt8]
        if style == .mbr {
            let s = [UInt8](p.mbrSector(signature: 0x1234_5678))
            #expect(s.count == 4096 && s[510] == 0x55 && s[511] == 0xAA)
            for (i, q) in p.partitions.enumerated() {
                #expect(le(s, 0x1BE + 16 * i + 8, UInt32.self) == UInt32(q.offset / ss))
                #expect(le(s, 0x1BE + 16 * i + 12, UInt32.self) == UInt32(q.size / ss))
            }
            bytes = s + [UInt8](repeating: 0, count: 4096)   // parse() reads LBA 0 and 1
        } else {
            let (pri, bak) = p.gptAreas(diskGUID: UUID(), partGUIDs: guids)
            let a = [UInt8](pri), b = [UInt8](bak)
            let lastLBA = size / ss - 1
            // Protective MBR, header at LBA 1, 128 entries (16 KB: 4 sectors) from LBA 2; backup: entries then header
            #expect(a.count == Int(6 * ss) && b.count == Int(5 * ss))
            #expect(Array(a[4096..<4104]) == Array("EFI PART".utf8))
            #expect(Array(b[16384..<16392]) == Array("EFI PART".utf8))
            #expect(le(a, 0x1BE + 12, UInt32.self) == UInt32(lastLBA))
            let headers: [([UInt8], UInt64, UInt64, UInt64)] = [(Array(a[4096..<8192]), 1, lastLBA, 2),
                                                                (Array(b[16384..<20480]), lastLBA, 1, lastLBA - 4)]
            for (h, current, backup, entries) in headers {
                #expect(le(h, 24, UInt64.self) == current && le(h, 32, UInt64.self) == backup)
                #expect(le(h, 40, UInt64.self) == 34 && le(h, 48, UInt64.self) == lastLBA - 33)
                #expect(le(h, 72, UInt64.self) == entries)
                var z = Array(h[0..<92]); z.replaceSubrange(16..<20, with: [0, 0, 0, 0])
                #expect(le(h, 16, UInt32.self) == CRC32.checksum(z))
                #expect(le(h, 88, UInt32.self) == CRC32.checksum(Array(a[8192..<(8192 + 16384)])))
            }
            #expect(Array(b[0..<16384]) == Array(a[8192..<(8192 + 16384)]))
            for (i, q) in p.partitions.enumerated() {
                let e = 8192 + 128 * i
                #expect(le(a, e + 32, UInt64.self) == q.offset / ss)
                #expect(le(a, e + 40, UInt64.self) == (q.offset + q.size) / ss - 1)
            }
            bytes = a
        }
        // Read back as the BCD code reads a drive's layout
        let id = try #require(DiskIdentity.parse(bytes, sectorSize: Int(ss)))
        #expect(id.partitions.map(\.offset) == p.partitions.map(\.offset))
    }
}
