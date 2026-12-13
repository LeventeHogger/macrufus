import Foundation
import Testing
@testable import RufusCore

@Suite struct ReFSFilesTests {
    /// Records Windows 11 (refs.sys 10.0.26100) wrote on a 2 GB volume of 4 KB clusters: hello.txt (20 bytes, inline),
    /// zeros4k.bin (4096 bytes, one cluster) and rand300k.bin (300,000 bytes, three runs)
    static let windowsRecords: [String: String] = [
        "hello": """
            a80000002800010001000000e0010000e001000002000000000000000000000001000000000000004918f222318add014918f222318add01
            4918f222318add014918f222318add0120000000080000000483e76201000000140000000000000018000000000000000000000000000000
            0000000000000000000000000000000002000000000000000000000000000000000000000000000001000000000000000000000000000000
            28000000a00000000400000000020000a4000000010000000000000000000000a80000000000000078000000100010000000200054000000
            5400000000000000010000808000000000000000480000000c00000030000000000000000000000018000000000000001400000000000000
            140000000000000018000000000000000200000068656c6c6f2066726f6d2057696e646f77730d0a0000000000000000000000002800ffff
            """,
        "zeros4k": """
            a80000002800010001000000e0010000e00100000200000000000000000000000200000000000000ee04f322318add01ee04f322318add01
            ee04f322318add01ee04f322318add0120000000000000000483e76201000000001000000000000000100000000000000000000000000000
            0000000000000000000000000000000002000000000000000000000000000000000000000000000001000000000000000000000000000000
            28000000b80100000000000000020000b8010000020000000000000000000000c00100000000000060000000100028000000380028000000
            28000000000000000200008080000e0008000000000000000800000000000000010000000000000001100000000000000100000000000000
            000000000000000000000000000000000000000000000000300100001000280001003800f8000000f8000000000000000200008080000e00
            0010000000000000080000000000000000000000000000008800000028000100010000000002000000020000020000000000000000000000
            0100000000000000000000002800000000100000000000000010000000000000001000000000000000100000000000000100000000000000
            0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002800000040000000
            2c000000000e00006c0000000100000000000000000000007000000000000000800005000000000050001800000000000000000001000000
            0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000280000002800ffff8800ffff
            """,
        "rand300k": """
            a80000002800010001000000e0010000e00100000200000000000000000000000200000000000000dfe5f522318add012a34f622318add01
            2a34f622318add012a34f622318add0120000000000000000483e76201000000e09304000000000000a00400000000000000000000000000
            0000000000000000000000000000000002000000000000000000000000000000000000000000000001000000000000000000000000000000
            28000000c80100000000000000020000c8010000020000000000000000000000d00100000000000060000000100028000000380028000000
            28000000000000000200008080000e0008000000000000000800000000000000010000000000000001100000000000000100000000000000
            0000000000000000000000000000000000000000000000004001000010002800010038000801000008010000000000000200008080000e00
            0010000000000000080000000000000000000000000000008800000028000100010000000002000000020000020000000000000000000000
            0300000000000000000000002800000000a0040000000000e093040000000000e09304000000000000a00400000000000100000000000000
            0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000002800000070000000
            04000000000e0000740000000300000000000000000000008000000000000000810005000000000050001800000000000000000001000000
            08000500000000005000180001000000000000000c0000008200050000000000500018000d000000000000003d0000000800050028000000
            4000010058000d002800ffff8800ffff
            """,
    ]

    static func bytes(_ hex: String) -> [UInt8] {
        let s = Array(hex.utf8.filter { $0 != 0x20 && $0 != 0x0A })
        return stride(from: 0, to: s.count, by: 2).map { UInt8(String(decoding: s[$0..<($0 + 2)], as: UTF8.self), radix: 16)! }
    }

    @Test(arguments: ["hello", "zeros4k", "rand300k"])
    func recordsEncodeAsWindows(name: String) throws {
        var win = Self.bytes(Self.windowsRecords[name]!)
        // Windows left stale bytes in the free room of rand300k's map (between its records and their key index)
        if name == "rand300k" { win.replaceSubrange(608..<612, with: [0, 0, 0, 0]) }
        let rec = try #require(ReFS.FileRecord(win))
        let enc = rec.encoded()
        #expect(enc == win, "first difference at \(zip(enc, win).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1), \(enc.count) vs \(win.count)")
        // The same record made from its parts
        var made = ReFS.FileRecord(time: rec.created, attributes: rec.attributes, securityId: rec.securityId, fileId: rec.fileId,
                                   data: rec.inline.map { Array($0.prefix(Int(rec.size))) } ?? [UInt8](repeating: 0, count: Int(rec.size)),
                                   extents: rec.extents, clusterBytes: 4096)
        made.modified = rec.modified; made.changed = rec.changed; made.accessed = rec.accessed
        #expect(made == rec)
    }

    @Test func securityDescriptorOfWindowsFiles() {
        // Windows' descriptor of the files above (created as SYSTEM): the same DACL, SYSTEM as owner and group
        let win = Self.bytes("""
            0100048074000000800000000000000014000000020060000400000000001800ff011f000102000000000005200000002002000000001400
            ff011f0001010000000000051200000000001400bf01130001010000000000050b00000000001800a9001200010200000000000520000000
            21020000010100000000000512000000010100000000000512000000
            """)
        #expect(ReFS.securityHash(win) == 0x62E7_8304)
        let sd = ReFS.fileSecurityDescriptor(machine: (1, 2, 3))
        #expect(sd.count == 0xA0)
        #expect(Array(sd[0..<0x74]) == Array(win[0..<0x74]).enumerated().map { $0.offset == 8 ? 0x84 : $0.element })
        // Owner BUILTIN\Administrators, group S-1-5-21-1-2-3-513
        #expect(Array(sd[0x74...]) == Self.bytes("0102000000000005200000002002000001050000000000051500000001000000020000000300000001020000"))
    }

    static let ico = (0..<34494).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8) }
    static let inf = Array("; Created by Rufus\r\n[autorun]\r\nicon  = autorun.ico\r\nlabel = X\r\n".utf16).flatMap { ReFS.le16($0) }

    @Test(arguments: [(1088, 4096), (2032, 4096), (2032, 65536), (40 << 10, 4096), (40 << 10, 65536)])
    func autorunFilesCheckClean(mib: UInt64, cluster: Int) throws {
        var img = try FormatExReFSTests.format(mib << 20, cluster: cluster)
        let free0 = try freeClusters(img.volume())
        let dataContainer = ReFS.get64(try img.volume().table(root: 1).root.bytes, 0x50 + 0x84)
        for (name, data) in [("autorun.inf", Self.inf), ("autorun.ico", Self.ico)] {
            let v = try img.volume()
            let w = try ReFSFileWriter.addRootFile(v, name: name, data: data, attributes: 0x2020, time: 0x01DD_8A30_0000_0000,
                                                   security: ReFS.fileSecurityDescriptor(machine: (1, 2, 3)))
            for x in w { img.write(x.offset, x.bytes) }
        }
        let v = try img.volume()
        #expect(v.check() == [])
        let files = try v.rootFiles()
        #expect(files.map(\.name) == ["autorun.ico", "autorun.inf"])
        #expect(try v.data(of: files[0].record) == Self.ico)
        #expect(try v.data(of: files[1].record) == Self.inf)
        #expect(files[1].record.inline != nil && files[0].record.inline == nil)
        #expect(files.map(\.record.fileId) == [3, 2])
        #expect(files.allSatisfy { $0.record.attributes == 0x2020 })
        // One security descriptor more, the icon's clusters taken from the free ones
        #expect(try v.objectTable(0x530)?.rows.count == 3)
        #expect(try freeClusters(v) == free0 - UInt64((Self.ico.count + cluster - 1) / cluster))
        // From 32 GiB the icon starts its volume's data container, which is no longer marked empty
        if mib >= 32 << 10 {
            #expect(try v.physical(files[0].record.extents[0].vlcn) == dataContainer)
            let id = files[0].record.extents[0].vlcn >> UInt64(v.containerClusters.trailingZeroBitCount + 1)
            for root in [7, 8] {
                let row = try v.table(root: root).rows.first { ReFS.get64($0.key, 0) == id }
                #expect(row.map { ReFS.get32($0.value, 0x14) & 0x2000 } == 0)
            }
        }
        #expect(throws: ReFSFileWriter.Failure.self) {
            try ReFSFileWriter.addRootFile(v, name: "AUTORUN.INF", data: [1], attributes: 0x20, time: 0, security: ReFS.fileSecurityDescriptor(machine: (1, 2, 3)))
        }
    }

    /// The medium allocator's free clusters (descriptor 0x38)
    func freeClusters(_ v: ReFSVolume) throws -> UInt64 { ReFS.get64(try v.table(root: 1).root.bytes, 0x50 + 0x38) }

    @Test func runsSplitAsWindows() {
        #expect(ReFSFileWriter.runs(1).map { [$0.0, $0.1] } == [[0, 1]])
        #expect(ReFSFileWriter.runs(9).map { [$0.0, $0.1] } == [[0, 1], [1, 8]])
        #expect(ReFSFileWriter.runs(600).map { [$0.0, $0.1] } == [[0, 1], [1, 63], [64, 192], [256, 256], [512, 88]])
    }
}

/// The production flow: a non-bootable ReFS drive with "Create extended label and icon files" (format.c:1918)
@Suite(.serialized) struct ReFSAutorunFlowTests {
    typealias H = HelperEntryTests

    @Test(.enabled(if: H.helper != nil), arguments: [(PartitionStyle.gpt, UInt32(4096)), (.mbr, 65536)])
    func setAutorunWritesBothFiles(style: PartitionStyle, cluster: UInt32) throws {
        let img = try H.attach(mb: 1200)
        defer { img.eject() }
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .nonBootable
        job.partitionStyle = style
        job.targetType = style == .gpt ? .uefi : .bios
        job.fileSystem = .refs
        job.clusterSize = cluster
        job.label = "Ünïcode label"
        job.extendedLabel = true
        job.useVDS = true     // Rufus formats ReFS through VDS only (rufus.c:416-418)
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (_, o) = try H.run(H.helper!, ["--pipe"], input: line)
        let m = H.messages(o)
        #expect(m.last?.t == .done && m.last?.code == 0, "\(m.suffix(12).compactMap(\.msg))")
        #expect(m.contains { $0.msg == "Created: autorun.inf" })
        #expect(m.contains { $0.msg == "Created: autorun.ico" })
        _ = try? H.run("/usr/sbin/diskutil", ["unmountDisk", img.disk])
        // Read the drive back: the ReFS partition, its files
        guard let fh = FileHandle(forReadingAtPath: "/dev/r" + img.disk) else { Issue.record("cannot open"); return }
        defer { try? fh.close() }
        func pread(_ o: UInt64, _ n: Int) -> [UInt8] {
            let a = o / 4096 * 4096, e = (o + UInt64(n) + 4095) / 4096 * 4096
            try? fh.seek(toOffset: a)
            let d = [UInt8](fh.readData(ofLength: Int(e - a)))
            return d.count == Int(e - a) ? Array(d[Int(o - a)..<(Int(o - a) + n)]) : []
        }
        var base: UInt64 = 0
        for lba in 1..<(64 << 11) as Range<UInt64> where pread(lba * 512 + 3, 4) == Array("ReFS".utf8) { base = lba * 512; break }
        try #require(base > 0)
        let v = try ReFSVolume(read: { o, n in pread(base + o, n) })
        #expect(v.check() == [])
        let files = try v.rootFiles()
        #expect(files.map(\.name) == ["autorun.ico", "autorun.inf"])
        let inf = try v.data(of: files[1].record).dropFirst(2)
        let text = String(decoding: stride(from: inf.startIndex, to: inf.endIndex - 1, by: 2).map { UInt16(inf[$0]) | UInt16(inf[$0 + 1]) << 8 }, as: UTF16.self)
        #expect(text.hasSuffix("[autorun]\r\nicon  = autorun.ico\r\nlabel = Ünïcode label\r\n"))
        let ico = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/autorun.ico")
        #expect(try v.data(of: files[0].record) == [UInt8](Data(contentsOf: ico)))
        // Not content indexed, as the root (format.c:1863)
        #expect(files.allSatisfy { $0.record.attributes == 0x2020 })
    }
}
