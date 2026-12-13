import Foundation
import Testing
@testable import RufusCore

/// A ReFS partition kept as its written blocks. Fixtures/ReFS/*.refs.xz: xz of "RFSX", u32 1, u64 partition bytes,
/// u32 run count, then runs (u64 offset, u32 length, bytes) of the partition's nonzero 4 KiB blocks.
/// windows-2g-{4k,64k}: `Format-Volume -FileSystem ReFS` (Windows 11 26300, refs.sys 10.0.26100.8875) of a 2 GB GPT
/// partition (2,130,640,896 bytes), labels REFS2G and REFS2G64. The MLog's records (LSN 1 to 8 or 10, below the
/// checkpoint's LSN, so never replayed) were left out: they carry kernel pool contents.
struct ReFSImage {
    var size: UInt64
    var blocks: [UInt64: [UInt8]] = [:]

    init(size: UInt64) { self.size = size }

    init(fixture name: String) throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/ReFS/\(name)", withExtension: "refs.xz"))
        let b = [UInt8](try (Data(contentsOf: url) as NSData).decompressed(using: .lzma) as Data)
        #expect(Array(b[0..<4]) == Array("RFSX".utf8))
        size = ReFS.get64(b, 8)
        var o = 20
        for _ in 0..<Int(ReFS.get32(b, 16)) {
            let off = ReFS.get64(b, o), n = Int(ReFS.get32(b, o + 8))
            o += 12
            for k in stride(from: 0, to: n, by: 4096) { blocks[off + UInt64(k)] = Array(b[(o + k)..<(o + k + 4096)]) }
            o += n
        }
    }

    func read(_ offset: UInt64, _ count: Int) -> [UInt8] {
        guard offset + UInt64(count) <= size else { return [] }
        var out = [UInt8](repeating: 0, count: count)
        var o = offset
        while o < offset + UInt64(count) {
            let blk = o & ~4095, inBlk = Int(o - blk), n = min(4096 - inBlk, Int(offset + UInt64(count) - o))
            if let b = blocks[blk] { out.replaceSubrange(Int(o - offset)..<(Int(o - offset) + n), with: b[inBlk..<(inBlk + n)]) }
            o += UInt64(n)
        }
        return out
    }

    mutating func write(_ offset: UInt64, _ data: [UInt8]) {
        var o = 0
        while o < data.count {
            let at = offset + UInt64(o), blk = at & ~4095, inBlk = Int(at - blk), n = min(4096 - inBlk, data.count - o)
            var b = blocks[blk] ?? [UInt8](repeating: 0, count: 4096)
            b.replaceSubrange(inBlk..<(inBlk + n), with: data[o..<(o + n)])
            blocks[blk] = b
            o += n
        }
    }

    func volume() throws -> ReFSVolume { try ReFSVolume(read: { o, n in self.read(o, n) }) }
}

@Suite struct ReFSReaderTests {
    @Test(arguments: [("windows-2g-4k", 4096, 31, "REFS2G"), ("windows-2g-64k", 65536, 31, "REFS2G64")])
    func windowsVolumesCheckClean(name: String, cluster: Int, containers: Int, label: String) throws {
        let img = try ReFSImage(fixture: name)
        let v = try img.volume()
        #expect(v.clusterBytes == cluster)
        #expect(v.sectors * UInt64(v.sectorBytes) == 2_080_374_784)
        #expect(v.containerStarts.count == containers)
        #expect(v.check() == [])
        let info = try #require(try v.objectTable(0x500))
        let name = try #require(info.rows.first { ReFS.get64($0.key, 0) == 0x510 })
        #expect(String(decoding: stride(from: 0, to: name.value.count, by: 2).map { UInt16(name.value[$0]) | UInt16(name.value[$0 + 1]) << 8 }, as: UTF16.self) == label)
    }

    @Test func checkFindsDamage() throws {
        var img = try ReFSImage(fixture: "windows-2g-4k")
        let v = try img.volume()
        // One byte of the root directory's page, and the backup boot sector
        let root = try #require(try v.objectTable(0x600))
        let lcn = root.pages[0].lcns[0]
        img.write(lcn * 4096 + 0x300, [0x5A])
        img.write((v.sectors - 1) * 512 + 0x40, [1])
        let p = try img.volume().check()
        #expect(p.contains { $0.contains("object 0x600") && $0.contains("checksum") })
        #expect(p.contains("backup boot sector"))
    }
}

@Suite struct FormatExReFSTests {
    static func format(_ size: UInt64, cluster: Int, label: String = "X", time: UInt64 = 0x01DD_8A30_0000_0000) throws -> ReFSImage {
        var seed: UInt64 = 0x1234_5678
        let o = FormatExReFS.Options(partitionBytes: size, sectorBytes: 512, clusterBytes: cluster, label: label, time: time)
        let v = try FormatExReFS.make(o) { seed = seed &* 6_364_136_223_846_793_005 &+ 1; return seed }
        var img = ReFSImage(size: size)
        for w in v.writes { img.write(w.offset, w.bytes) }
        return img
    }

    /// The same partition formatted by Windows and here: the same tables, rows and page places; only the serial,
    /// GUIDs and checksums differ
    @Test(arguments: [("windows-2g-4k", 4096, "REFS2G"), ("windows-2g-64k", 65536, "REFS2G64")])
    func matchesWindows(name: String, cluster: Int, label: String) throws {
        let win = try ReFSImage(fixture: name).volume()
        let info = try #require(try win.objectTable(0x500)?.rows.first { ReFS.get64($0.key, 0) == 0x520 })
        let gen = try Self.format(2_130_640_896, cluster: cluster, label: label, time: ReFS.get64(info.value, 0xA0)).volume()
        #expect(gen.check() == [])
        #expect(gen.checkpointLCNs == win.checkpointLCNs)
        #expect(gen.containerStarts == win.containerStarts)
        func same(_ a: ReFSVolume.Table, _ b: ReFSVolume.Table, refs: Bool, _ what: String) {
            #expect(a.pages.map(\.lcns) == b.pages.map(\.lcns), "\(what) pages")
            #expect(a.rows.map(\.key) == b.rows.map(\.key), "\(what) keys")
            // Rows holding page references differ in the referenced pages' checksums; Windows' times are a few ms apart
            let strip = { (r: ReFS.Row) -> [UInt8] in
                var v = refs ? Array(r.value.prefix(0x48)) : r.value
                let times = r.flags == 1 ? [0x28, 0x30, 0x38, 0x40] : r.key == ReFS.le64(0x520) ? [0x90, 0xA0] : []
                for t in times where t + 8 <= v.count { ReFS.put64(&v, t, 0) }
                return v
            }
            #expect(a.rows.map(strip) == b.rows.map(strip), "\(what) rows")
        }
        for i in 0..<13 { same(try gen.table(root: i), try win.table(root: i), refs: [0, 5].contains(i), ReFSVolume.rootNames[i]) }
        for (id, _) in try win.objects() {
            same(try #require(try gen.objectTable(id)), try #require(try win.objectTable(id)), refs: false, "object \(id)")
        }
    }

    /// Container layouts and checkpoints of Windows' own formats (Format-Volume, Windows 11 26300)
    static let layouts: [(Int, Int, String, UInt64, UInt64)] = [
        (18, 4096, "MLMLLLLAAbrrrr...M", 0xBA8, 0x8A5C), (24, 4096, "MLMLLLLAAbrrrr.........M", 0xF7C, 0xB870),
        (40, 4096, "MLMbMLLLLAArrrr" + String(repeating: ".", count: 24) + "M", 0x19BC, 0x13350),
        (64, 4096, "MLMbrrrMLLLLLLLLAAr" + String(repeating: ".", count: 44) + "M", 0x2918, 0x1EBA4),
        (96, 4096, "MLLLLLLLLLMMAAbrrrr" + String(repeating: ".", count: 76) + "M", 0x3D94, 0x2E164),
        (31, 65536, "MLMMLLLLAAbrrrr" + String(repeating: ".", count: 15) + "M", 0x161, 0xF00),
    ]

    @Test(arguments: layouts)
    func layout(containers: Int, cluster: Int, map: String, c1: UInt64, c2: UInt64) {
        var l = FormatExReFS.Layout(n: containers, cb: cluster)
        l.build()
        let sym: [FormatExReFS.Class: Character] = [.metadata: "M", .log: "L", .allocator: "A", .medium5: "b", .medium9: "r", .free: "."]
        #expect(String(l.cls.map { sym[$0!]! }) == map)
        #expect(l.c1 == c1 && l.c2 == c2)
    }

    @Test(arguments: [(1088, 4096), (1088, 65536), (5 << 10, 4096), (40 << 10, 4096), (40 << 10, 65536), (300 << 10, 4096)])
    func generatedVolumesCheckClean(mib: UInt64, cluster: Int) throws {
        let v = try Self.format(mib << 20, cluster: cluster).volume()
        #expect(v.clusters == (mib << 20) / UInt64(cluster))
        #expect(v.check() == [])
    }

    /// Table shapes of Windows' own large formats: rows per page, level by level (container allocator: leaves of three
    /// rows from its splits; containers: index nodes of 184 rows, the last one taking the rest)
    @Test func largeTablesSplitAsWindows() throws {
        func shape(_ t: ReFSVolume.Table) -> [Int: [Int]] {
            Dictionary(grouping: t.pages, by: { Int($0.node.level) }).mapValues { $0.map(\.node.rows.count) }
        }
        let v = try Self.format(4_194_304 << 20, cluster: 4096).volume()
        #expect(v.check() == [])
        let cal = shape(try v.table(root: 2))
        #expect(cal[1] == [109] && cal[0] == Array(repeating: 3, count: 108) + [5])
        #expect(shape(try v.table(root: 12))[0] == [4, 3, 7])
        #expect(shape(try v.table(root: 7))[1] == [184, 184, 184, 193])
        // 64 GiB: the medium allocator's leaves
        #expect(shape(try Self.format(65536 << 20, cluster: 4096).volume().table(root: 1))[0] == [13, 8])
        // 1 TiB at 64 KB: the band (descriptor 0x68) and the containers' leaves of 263 rows
        let w = try Self.format(1_048_576 << 20, cluster: 65536).volume()
        #expect(ReFS.get64(try w.table(root: 1).root.bytes, 0x50 + 0x68) == 0x31 * 1024)
        #expect(shape(try w.table(root: 7))[0] == Array(repeating: 263, count: 62) + [78])
    }

    /// The medium allocator of Windows' 4 KB formats: rows per leaf after its leaves were split, coalesced (232 GiB:
    /// containers 1 to 0x1D in one row) and merged
    @Test(arguments: [(229_376, [26, 8]), (237_568, [6, 8]), (1_572_864, [131, 5, 7]), (2_359_296, [134, 8]),
                      (3_670_016, [124, 7, 7])])
    func mediumAllocatorAsWindows(mib: Int, leaves: [Int]) throws {
        let t = try Self.format(UInt64(mib) << 20, cluster: 4096).volume().table(root: 1)
        #expect(t.pages.filter { $0.node.level == 0 }.map(\.node.rows.count) == leaves)
        let cpc: UInt64 = 0x4000
        if mib == 237_568 { #expect(t.rows.contains { ReFS.get64($0.value, 0) == cpc && ReFS.get64($0.value, 8) == 0x1D * cpc }) }
    }

    /// Windows' large volumes: checkpoints, small allocator containers, the 64 KB band
    @Test func largeLayoutsAsWindows() {
        func layout(_ n: Int, _ cb: Int) -> FormatExReFS.Layout { var l = FormatExReFS.Layout(n: n, cb: cb); l.build(); return l }
        let t2 = layout(32768, 65536)
        #expect(t2.c1 == 0x51EDB && t2.c2 == 0x3D70C3)
        #expect([(5120, 4096), (40960, 4096), (57344, 4096), (65536, 4096), (32768, 65536), (49152, 65536), (65536, 65536)]
            .map { layout($0.0, $0.1).small.count } == [1, 8, 11, 13, 9, 14, 18])
        #expect(layout(639, 65536).band5 == 0x18 && layout(65536, 65536).band5 == 0x94)
    }

    /// 2.5 GiB at 4 KB: the band before the log, whose medium row takes the allocators' containers after it
    @Test func logRowTakesTheAllocators() throws {
        let rows = try Self.format(2560 << 20, cluster: 4096).volume().table(root: 1).rows
        let cpc: UInt64 = 0x4000
        #expect(rows.contains { ReFS.get64($0.value, 0) == 5 * cpc && ReFS.get64($0.value, 8) == 6 * cpc })
    }

    @Test func refusesTooSmall() {
        #expect(throws: FormatExReFS.Failure.self) { try Self.format(1087 << 20, cluster: 4096) }
    }
}
