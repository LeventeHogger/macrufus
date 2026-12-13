import Foundation
import Testing
@testable import RufusCore

/// Every expected value comes from a MacRufus FormatEx volume that Windows 11 (build 26100) mounted, and so upgraded
/// to NTFS 3.1, in WinPE.
@Suite struct FormatExNTFSUpgradeTests {
    // (partition bytes, cluster) → (first new record, the MFT bitmap's second cluster, $Deleted's index allocation,
    // $SDS, $Tops:$T, $TxfLog.blf, the two containers, container bytes); 0: none
    static let allocations: [(UInt64, UInt32, Int, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)] = [
        (7_319_552, 4096, 24, 37, 38, 832, 897, 0, 0, 0, 0),                             // 8 MB: no TxF log
        (15_708_160, 4096, 24, 37, 38, 54, 119, 375, 391, 1760, 1_048_576),               // the MFT zone in the way
        (49_254_400, 4096, 24, 37, 38, 54, 119, 375, 391, 903, 2_097_152),
        (998_932_480, 4096, 24, 37, 38, 54, 119, 375, 391, 903, 2_097_152),
        (998_932_480, 8192, 24, 0, 20, 28, 61, 189, 197, 453, 2_097_152),
        (998_932_480, 16384, 24, 0, 12, 16, 33, 97, 101, 229, 2_097_152),
        (998_932_480, 32768, 32, 0, 8, 10, 19, 51, 53, 117, 2_097_152),                 // MFT of 32 records
        (7_998_930_944, 65536, 24, 0, 6, 7, 12, 28, 29, 93, 4_194_304),                  // MFT of 64: not extended
        (32_998_920_192, 4096, 24, 37, 38, 54, 119, 375, 391, 2951, 10_485_760),
        (255_998_935_040, 4096, 24, 37, 38, 54, 119, 375, 391, 2951, 10_485_760),
    ]

    static let time: UInt64 = 134_414_002_921_718_256

    static func upgraded(_ size: UInt64, _ cs: UInt32) throws -> (FormatExNTFS.Layout, [(offset: UInt64, data: [UInt8])]) {
        let l = try FormatExNTFS.layout(partitionSize: size, sectorSize: 512, clusterSize: cs)
        let w = try #require(FormatExNTFS.upgrade(l, label: "TEST", fileTime: time, notContentIndexed: true, mount: .init(time),
                                                  guid: FormatExNTFS.hex("daf4098a12f5f1118074525400123456")))
        return (l, w)
    }

    /// The records the upgrade writes, fixups undone.
    static func records(_ l: FormatExNTFS.Layout, _ w: [(offset: UInt64, data: [UInt8])]) throws -> [[UInt8]] {
        let m = try #require(w.first { $0.offset == l.mftLCN * l.clusterBytes }).data
        return stride(from: 0, to: m.count, by: 1024).map { o in
            var r = Array(m[o..<(o + 1024)])
            if Array(r.prefix(4)) == Array("FILE".utf8) { FormatExNTFS.unprotect(&r, usaOffset: 0x30) }
            return r
        }
    }

    /// (type, name, first LCN of a non-resident attribute or nil, value or allocated size)
    static func attributes(_ r: [UInt8]) -> [(UInt32, String, UInt64?, [UInt8], UInt64)] {
        var out: [(UInt32, String, UInt64?, [UInt8], UInt64)] = []
        var o = FormatExNTFS.get16(r, 0x14)
        while UInt32(FormatExNTFS.get32(r, o)) != 0xFFFF_FFFF {
            let len = FormatExNTFS.get32(r, o + 4), nl = Int(r[o + 9]), no = FormatExNTFS.get16(r, o + 10)
            let name = String(decoding: (0..<nl).map { UInt16(FormatExNTFS.get16(r, o + no + 2 * $0)) }, as: UTF16.self)
            if r[o + 8] != 0 {
                let ro = o + FormatExNTFS.get16(r, o + 0x20)
                var lcn: UInt64?
                if r[ro] != 0 {
                    let ln = Int(r[ro] & 0xF), off = Int(r[ro] >> 4)
                    var v: UInt64 = 0
                    for k in 0..<off { v |= UInt64(r[ro + 1 + ln + k]) << (8 * UInt64(k)) }
                    lcn = v
                }
                out.append((UInt32(FormatExNTFS.get32(r, o)), name, lcn, [], FormatExNTFS.get64(r, o + 0x28)))
            } else {
                let vo = o + FormatExNTFS.get16(r, o + 0x14)
                out.append((UInt32(FormatExNTFS.get32(r, o)), name, nil, Array(r[vo..<(vo + FormatExNTFS.get32(r, o + 0x10))]), 0))
            }
            o += len
        }
        return out
    }

    @Test func allocatesWhereWindowsDoes() throws {
        for (size, cs, first, bmp2, del, sds, t, blf, c1, c2, cb) in Self.allocations {
            let (l, w) = try Self.upgraded(size, cs)
            let r = try Self.records(l, w)
            func lcn(_ n: Int, _ type: UInt32, _ name: String = "") -> UInt64? {
                Self.attributes(r[n]).first { $0.0 == type && $0.1 == name }?.2
            }
            let at = "\(size)/\(cs)"
            #expect(Self.attributes(r[first]).contains { $0.0 == 0x90 && $0.1 == "$Q" }, "\(at)")
            #expect(lcn(first + 5, 0xA0, "$I30") == del, "\(at)")
            #expect(lcn(9, 0x80, "$SDS") == sds, "\(at)")
            #expect(lcn(first + 8, 0x80, "$T") == t, "\(at)")
            if blf != 0 {
                #expect(lcn(first + 9, 0x80) == blf, "\(at)")
                #expect(lcn(first + 10, 0x80) == c1, "\(at)")
                #expect(lcn(first + 11, 0x80) == c2, "\(at)")
                #expect(Self.attributes(r[first + 11]).first { $0.0 == 0x80 }?.4 == cb, "\(at)")
            } else {
                #expect(r[first + 9][0x16] == 0, "\(at): the log's record is free")
            }
            // the MFT's $BITMAP: a second cluster from the free space on 4 KB clusters
            let b = Self.attributes(r[0]).first { $0.0 == 0xB0 }!
            #expect(b.4 == FormatEx.alignUp(cs < 65536 ? 0x1008 : 8, UInt64(cs)), "\(at)")
            let mb = r[0].firstIndex(of: 0xB0).map { _ in FormatExNTFS.mappingPairs([(l.mftBitmapLCN, 1), (bmp2, 1)]) }!
            if bmp2 != 0 { #expect(r[0].indices.contains { Array(r[0][$0..<min($0 + mb.count, 1024)]) == mb }, "\(at)") }
        }
    }

    @Test func versionAndSecurity() throws {
        let (l, w) = try Self.upgraded(998_932_480, 4096)
        let r = try Self.records(l, w)
        let vi = try #require(Self.attributes(r[3]).first { $0.0 == 0x70 }).3
        #expect(vi == [0, 0, 0, 0, 0, 0, 0, 0, 3, 1, 0x80, 0])
        // the system files' security descriptors went to $Secure: SI of 72 bytes with the security id
        for (n, sid) in [(0, 0x100), (1, 0x100), (2, 0x100), (3, 0x101), (4, 0x100), (6, 0x100), (8, 0x100), (10, 0x100),
                         (9, 0x101), (11, 0x101), (24, 0x101), (27, 0x102), (33, 0x103), (34, 0x104)] {
            let a = Self.attributes(r[n])
            #expect(!a.contains { $0.0 == 0x50 }, "record \(n)")
            let si = try #require(a.first { $0.0 == 0x10 }).3
            #expect(si.count == 72 && FormatExNTFS.get32(si, 0x34) == sid, "record \(n)")
        }
        // the root and $Boot keep their NTFS 1.2 attributes
        for n in [5, 7] { #expect(Self.attributes(r[n]).contains { $0.0 == 0x50 }, "record \(n)") }
        // update sequence numbers: how often ntfs.sys wrote each record
        #expect(r.prefix(16).map { UInt16(FormatExNTFS.get16($0, 0x30)) } == [2, 2, 2, 2, 2, 4, 3, 2, 2, 2, 2, 2, 1, 1, 1, 1])
        #expect(r[24..<36].map { UInt16(FormatExNTFS.get16($0, 0x30)) } == [2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3])
        // what $Extend's deleted entry left past the end of record 11
        let u = FormatExNTFS.get32(r[11], 0x18)
        #expect(Array(r[11][u..<(u + 0x68)]) == Array(r[11][(u - 0x68)..<u]))
        // the root's index: $Secure in $Quota's place, $Extend
        let root = try #require(w.first { $0.offset == l.rootIndexLCN * l.clusterBytes }).data
        var ib = Array(root.prefix(4096))
        FormatExNTFS.unprotect(&ib, usaOffset: 0x28)
        var names: [String] = []
        var o = 0x18 + FormatExNTFS.get32(ib, 0x18)
        while ib[o + 12] & 2 == 0 {
            let k = Array(ib[(o + 16)..<(o + 16 + FormatExNTFS.get16(ib, o + 10))])
            names.append(String(decoding: (0..<Int(k[0x40])).map { UInt16(FormatExNTFS.get16(k, 0x42 + 2 * $0)) }, as: UTF16.self))
            o += FormatExNTFS.get16(ib, o + 8)
        }
        #expect(names == ["$AttrDef", "$BadClus", "$Bitmap", "$Boot", "$Extend", "$LogFile", "$MFT", "$MFTMirr", "$Secure",
                          "$UpCase", "$Volume", "."])
    }

    /// The CLFS log of a measured volume (4 MB containers): its blocks' CRC32s come out as Windows wrote them.
    @Test func txfLogChecksums() {
        let f = FormatExNTFS.txfLogFile(guid: FormatExNTFS.hex("daf4098a12f5f1118074525400123456"), containerBytes: 4 << 20,
                                         volume: 12)
        #expect(FormatExNTFS.get32(f, 0x0C) == 0xC64C_824B)
        #expect(FormatExNTFS.get32(f, 0x80C) == 0xE3B6_D95C)
        #expect(FormatExNTFS.get32(f, 0x820C) == 0x7D5C_779A)
        #expect(FormatExNTFS.get32(f, 0xFC0C) == 0x94E1_0FCD)
    }

    /// On a 4K-native drive (Windows 11 build 26300, 1 GB, the log of HarddiskVolume52): $TxfLog.blf and the
    /// container's first 12 KB, compared by their CRC-32 with Windows' bytes.
    @Test func txfLogOnFourKSectorsIsWindows() {
        let guid = FormatExNTFS.hex("4d70265579f6f11183e08842a0c9c601")
        let f = FormatExNTFS.txfLogFile(guid: guid, containerBytes: 2_097_152, volume: 52, sectorSize: 4096)
        #expect(f.count == 0x10000 && CRC32.checksum(f) == 0x45E8_F42A)
        var c = [UInt8](repeating: 0, count: 0x600)
        for (o, h) in FormatExNTFSUpgradeData.containerHeader {
            let d = FormatExNTFS.hex(h)
            c.replaceSubrange(o..<(o + d.count), with: d)
        }
        c.replaceSubrange(0xA4..<0xB4, with: FormatExNTFS.hex("4e70265579f6f11183e08842a0c9c601"))
        for o in [0x370, 0x4F0] { c.replaceSubrange(o..<(o + 16), with: FormatExNTFS.hex("4f70265579f6f11183e08842a0c9c601")) }
        let c4 = FormatExNTFS.CLFS4K.containerStart(c)
        #expect(c4.count == 0x3000 && CRC32.checksum(c4) == 0x198F_FA99)
    }

    /// The log's path names the volume: its symbol moves to the hash bucket of its new name, the other symbols stay.
    @Test func txfLogVolumeNumber() {
        let guid = FormatExNTFS.hex("daf4098a12f5f1118074525400123456")
        var f = FormatExNTFS.txfLogFile(guid: guid, containerBytes: 1 << 20, volume: 6)
        for base in [0x800, 0x8200] {
            _ = FormatExNTFS.CLFS.decode(&f, at: base)
            let s = FormatExNTFS.CLFS.symbols(f, at: base)
            #expect(s.map { String(decoding: $0.name, as: UTF16.self) } == [
                "\\Device\\HarddiskVolume6\\$Extend\\$RmMetadata\\$TxfLog\\$TxfLog.blf", "TxfLog",
                "%BLF%\\$TxfLogContainer00000000000000000001", "%BLF%\\$TxfLogContainer00000000000000000002", "KtmLog"])
            #expect(FormatExNTFS.CLFS.hash(s[0].name) == 0x087C_E6C6)
            #expect(FormatExNTFS.get64(f, base + 0x88 + 8 * 9) == 0x1338 && FormatExNTFS.get64(f, base + 0x88 + 8 * 6) == 0)
            #expect(FormatExNTFS.get64(s[2].context, 8) == 1 << 20 && FormatExNTFS.get64(s[3].context, 8) == 1 << 20)
            #expect(FormatExNTFS.get32(f, base + 0x1398) == 0x438)   // a character shorter: 8 bytes less
        }
        // Without containers: the two clients TxF registered before adding them
        var g = FormatExNTFS.txfLogFile(guid: guid, containerBytes: 0, volume: 6)
        _ = FormatExNTFS.CLFS.decode(&g, at: 0x800)
        #expect(FormatExNTFS.CLFS.symbols(g, at: 0x800).map(\.isClient) == [true, true])
        #expect(FormatExNTFS.get32(g, 0x800 + 0x194) == 2 && FormatExNTFS.get32(g, 0x800 + 0x19C) == 0 && g[0x800 + 0x13A4] == 2)
        #expect(FormatExNTFS.get64(g, 0x800 + 0xE0) == 0 && FormatExNTFS.get32(g, 0x800 + 0x398) == 0)
    }

    /// Where TxF keeps its log without containers (Windows 11 build 26300, partitions in bytes): from 8,167,424 bytes
    /// on 4 KB clusters, from 8,159,232 on 1 KB clusters, where the volume has 4,258,816 bytes or more free without it.
    @Test func logKeptFromAbout8MB() throws {
        for (size, cs, kept) in [(8_163_328, 4096, false), (8_167_424, 4096, true), (8_155_136, 1024, false),
                                 (8_159_232, 1024, true), (7_901_184, 4096, false), (10_403_840, 4096, true)] as [(UInt64, UInt32, Bool)] {
            let (l, w) = try Self.upgraded(size, cs)
            #expect(FormatExNTFS.txfContainerBytes(volumeBytes: l.volumeBytes) == 0)
            let r = try Self.records(l, w)
            #expect((r[24 + 9][0x16] == 1) == kept, "\(size) \(cs)")
        }
    }

    /// 8.2 to 10.5 MB: TxF keeps its log without containers (measured, Windows 11 build 26300)
    @Test func logWithoutContainers() throws {
        // Windows' $TxfLog.blf of a 9.5 MB volume (HarddiskVolume72), by its CRC-32
        let windows = FormatExNTFS.txfLogFile(guid: FormatExNTFS.hex("0371265579f6f11183e08842a0c9c601"), containerBytes: 0, volume: 72)
        #expect(CRC32.checksum(windows) == 0x8975_BBBB)
        let (l, w) = try Self.upgraded(10_000_384, 4096)
        #expect(FormatExNTFS.txfContainerBytes(volumeBytes: l.volumeBytes) == 0)
        let r = try Self.records(l, w)
        let blf = 24 + 9
        #expect(r[blf][0x16] == 1)                                     // in use
        #expect(r[blf + 1].allSatisfy { $0 == 0 } && r[blf + 2].allSatisfy { $0 == 0 })
        let a = Self.attributes(r[blf])
        let lcn = try #require(a.first { $0.0 == 0x80 }?.2)
        let f = try #require(w.first { $0.offset == lcn * 4096 }).data
        #expect(Array(f.prefix(0x10000)) == FormatExNTFS.txfLogFile(guid: FormatExNTFS.hex("daf4098a12f5f1118074525400123456"),
                                                                    containerBytes: 0))
        // $TxfLog's index: $Tops and the log
        let dir = Self.attributes(r[24 + 6]).first { $0.0 == 0x90 }!.3
        func has(_ n: String) -> Bool {
            let u = Array(n.utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            return dir.indices.contains { Array(dir[$0...].prefix(u.count)) == u }
        }
        #expect(has("$Tops") && has("$TxfLog.blf") && !has("$TxfLogContainer"))
        // the log's entry: 64 KB allocated, no size
        let e = try #require(dir.indices.first { Array(dir[$0...].prefix(22)) == Array("$TxfLog.blf".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } })
        #expect(FormatExNTFS.get64(dir, e - 2 - 0x40 + 0x28) == 0x10000 && FormatExNTFS.get64(dir, e - 2 - 0x40 + 0x30) == 0)
        let bitmap = try #require(w.first { $0.offset == l.mftBitmapLCN * 4096 }).data
        #expect(bitmap[3] == 0xFF && bitmap[4] == 0x03)                // records 24–33: through the log, no containers
    }

    @Test func containerSizes() {
        // volume bytes (total sectors × 512) → MB, as Windows sized $TxfLogContainer…
        let measured: [(UInt64, UInt64)] = [
            (7_319_040, 0), (11_513_344, 1), (10_997_248, 1), (40_865_280, 1), (44_027_392, 2), (49_253_888, 2),
            (3_998_936_576, 2), (4_294_950_400, 3), (4_998_934_016, 3), (5_998_935_552, 3), (6_998_937_088, 4),
            (7_998_938_624, 4), (11_998_940_672, 6), (15_998_942_720, 8), (19_998_944_768, 10), (23_998_946_816, 10),
            (255_998_934_528, 10),
        ]
        for (v, mb) in measured { #expect(FormatExNTFS.txfContainerBytes(volumeBytes: v) == mb << 20, "\(v)") }
    }

    @Test func guidIsTimeBased() {
        let g = MachineIdentity.timeGUID(fileTime: Self.time, clockSequence: 0x1234, node: [0x52, 0x54, 0, 0x12, 0x34, 0x56])
        #expect(g[7] >> 4 == 1)          // version 1
        #expect(g[8] & 0xC0 == 0x80)     // RFC 4122 variant
        #expect(g[8] & 0x3F == 0x12 && g[9] == 0x34)
        #expect(Array(g[10...]) == [0x52, 0x54, 0, 0x12, 0x34, 0x56])   // the network card's address, as it is
        let ts = UInt64(FormatExNTFS.get32(g, 0)) | UInt64(FormatExNTFS.get16(g, 4)) << 32
            | UInt64(FormatExNTFS.get16(g, 6) & 0xFFF) << 48
        #expect(ts == Self.time + 0x0146_BF33_E42C_000)
        // the Mac's node: its network address, or a random multicast one
        #expect(MachineIdentity.node.count == 6)
    }

    /// The groups of files the upgrade creates carry the clock readings of their events, as Windows' (build 26300):
    /// (created; modified, MFT changed, accessed) of $STANDARD_INFORMATION, the same in the parent's index entry.
    @Test func mountTimes() throws {
        let l = try FormatExNTFS.layout(partitionSize: 998_932_480, sectorSize: 512, clusterSize: 4096)
        var k: UInt64 = 0
        let times = FormatExNTFS.MountTimes.reading { k += 1; return Self.time + 1000 * k }
        #expect(times.created < times.txf && times.txf < times.log && times.log < times.container1
                && times.container1 < times.container2 && times.container2 < times.container2Written
                && times.container2Written < times.logWritten)
        let w = try #require(FormatExNTFS.upgrade(l, label: "TEST", fileTime: Self.time, notContentIndexed: true, mount: times,
                                                  guid: [UInt8](repeating: 0, count: 16)))
        let r = try Self.records(l, w)
        func si(_ n: Int) throws -> [UInt64] {
            let v = try #require(Self.attributes(r[n]).first { $0.0 == 0x10 }).3
            return (0..<4).map { FormatExNTFS.get64(v, 8 * $0) }
        }
        let t = Self.time, q = 24
        for n in [3, 9, 11] { #expect(try si(n) == [t, t, t, t]) }                     // format time
        for n in q..<(q + 6) { #expect(try si(n) == [times.created, times.created, times.created, times.created]) }
        #expect(try si(q + 6) == [times.created, times.container2, times.container2, times.container2])   // $TxfLog
        for n in [q + 7, q + 8] { #expect(try si(n) == [times.txf, times.txf, times.txf, times.txf]) }
        #expect(try si(q + 9) == [times.log, times.logWritten, times.logWritten, times.logWritten])
        #expect(try si(q + 10) == [times.container1, times.logWritten, times.logWritten, times.logWritten])
        #expect(try si(q + 11) == [times.container2, times.container2Written, times.container2Written, times.container2Written])
        // $TxfLog's index: each entry the times of its file
        let ir = try #require(Self.attributes(r[q + 6]).first { $0.0 == 0x90 }).3
        var o = 16 + FormatExNTFS.get32(ir, 16)
        var seen: [Int: [UInt64]] = [:]
        while ir[o + 12] & 2 == 0 {
            seen[Int(FormatExNTFS.get64(ir, o) & 0xFFFF_FFFF_FFFF)] = (0..<4).map { FormatExNTFS.get64(ir, o + 16 + 8 + 8 * $0) }
            o += FormatExNTFS.get16(ir, o + 8)
        }
        for n in [q + 8, q + 9, q + 10, q + 11] { #expect(try seen[n] == si(n)) }
    }

    /// 512 B–2 KB clusters, as Windows 11 (build 26300) formatted 1023 MB partitions (sectors in the table): the MFT
    /// bitmap takes 8 KB, the first cluster where FormatEx put it and the rest from the free space; $SDS is sized for
    /// three descriptors and, on 512-byte clusters, grows by a cluster after $TxfLog.blf for the log's.
    /// (partition sectors, cluster, the MFT bitmap's runs, $Deleted, $SDS's runs, $Tops:$T, $TxfLog.blf, the containers)
    static let smallClusters: [(UInt64, UInt32, [(UInt64?, UInt64)], UInt64, [(UInt64?, UInt64)], UInt64, UInt64, UInt64, UInt64)] = [
        (2_095_065, 512, [(698_354, 1), (293, 15)], 308, [(436, 513), (3125, 1)], 949, 2997, 3126, 7222),
        (2_095_064, 1024, [(349_176, 1), (147, 7)], 154, [(218, 257)], 475, 1499, 1563, 3611),
        (2_095_064, 2048, [(174_587, 1), (74, 3)], 77, [(109, 129)], 238, 750, 782, 1806),
    ]

    @Test(arguments: 0..<3) func upgradesSmallClusters(k: Int) throws {
        let (sectors, cs, bitmapRuns, deleted, sdsRuns, tops, blf, c1, c2) = Self.smallClusters[k]
        let (l, w) = try Self.upgraded(sectors * 512, cs)
        let c = UInt64(cs)
        let r = try Self.records(l, w)
        // the mapping pairs of the first attribute of that type
        func runs(_ n: Int, _ type: UInt32) throws -> [UInt8] {
            var o = FormatExNTFS.get16(r[n], 0x14)
            while UInt32(FormatExNTFS.get32(r[n], o)) != type {
                try #require(UInt32(FormatExNTFS.get32(r[n], o)) != 0xFFFF_FFFF)
                o += FormatExNTFS.get32(r[n], o + 4)
            }
            let ro = o + FormatExNTFS.get16(r[n], o + 0x20)
            var end = ro
            while r[n][end] != 0 { end += 1 + Int(r[n][end] & 0xF) + Int(r[n][end] >> 4) }
            return Array(r[n][ro...end])
        }
        let mftBitmap = try runs(0, 0xB0)
        #expect(mftBitmap == FormatExNTFS.mappingPairs(bitmapRuns), "\(mftBitmap)")
        #expect(try runs(9, 0x80) == FormatExNTFS.mappingPairs(sdsRuns))
        let first = 24
        #expect(Self.attributes(r[first + 5]).first { $0.0 == 0xA0 }?.2 == deleted)
        #expect(Self.attributes(r[first + 8]).first { $0.0 == 0x80 && $0.1 == "$T" }?.2 == tops)
        #expect(Self.attributes(r[first + 9]).first { $0.0 == 0x80 }?.2 == blf)
        #expect(Self.attributes(r[first + 10]).first { $0.0 == 0x80 }?.2 == c1)
        #expect(Self.attributes(r[first + 11]).first { $0.0 == 0x80 }?.2 == c2)
        #expect(w.allSatisfy { $0.offset % c == 0 && $0.data.count % Int(cs) == 0 })
        let bitmap = w.filter { $0.offset == l.mftBitmapLCN * c }
        #expect(bitmap.count == 1 && bitmap[0].data.count == Int(cs))
        #expect(bitmap[0].data[0] == 0xFF && bitmap[0].data[1] == 0xFF && bitmap[0].data[3] == 0xFF)
        let spans = w.map { $0.offset..<($0.offset + UInt64($0.data.count)) }.sorted { $0.lowerBound < $1.lowerBound }
        for (a, b) in zip(spans, spans.dropFirst()) { #expect(a.upperBound <= b.lowerBound, "\(a) \(b)") }
        // $SDS's copy at 256 KB: on 512-byte clusters its second half is in the cluster $SDS grew into
        let sds = try #require(w.first { $0.offset == sdsRuns[0].0! * c }).data
        if sdsRuns.count > 1 {
            #expect(w.contains { $0.offset == sdsRuns[1].0! * c && $0.data == Array(sds.suffix(Int(cs))) })
        }
        // small volumes: upgraded, or left at 1.2 when the new files do not fit, never a trap
        for mb in stride(from: 1, through: 48, by: 1) {
            guard let l = try? FormatExNTFS.layout(partitionSize: UInt64(mb) << 20, sectorSize: 512, clusterSize: cs) else { continue }
            _ = FormatExNTFS.upgrade(l, label: "T", fileTime: Self.time, notContentIndexed: true, mount: .init(Self.time),
                                     guid: [UInt8](repeating: 0, count: 16))
        }
    }
}
