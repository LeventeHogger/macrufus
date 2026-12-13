import CNTFS3G
import Foundation
import Testing
@testable import RufusCore

/// Files written through libntfs-3g (Sources/CNTFS3G, `vol->ntfssys`) get what ntfs.sys gives them. Every expected
/// value comes from the same calls replayed through ntfs.sys (Windows 11 build 26100, WinPE) on a FormatEx volume.
@Suite(.serialized) struct NTFSWriteTests {
    static let size: UInt64 = 998_932_480
    static let time: UInt64 = 134_414_002_921_718_256

    /// A FormatEx volume (upgraded to NTFS 3.1, not content indexed) in a sparse file.
    static func volume() throws -> (String, FormatExNTFS.Layout) {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ntfswrite-\(UUID().uuidString).img").path
        #expect(FileManager.default.createFile(atPath: path, contents: nil))
        let h = try #require(FileHandle(forWritingAtPath: path))
        defer { try? h.close() }
        try h.truncate(atOffset: size)
        let l = try FormatExNTFS.layout(partitionSize: size, sectorSize: 512, clusterSize: 4096)
        try h.seek(toOffset: l.logFileLCN * l.clusterBytes)
        try h.write(contentsOf: Data(repeating: 0xFF, count: Int(l.logFileBytes)))
        let parts = FormatExNTFS.structures(l, hiddenSectors: 2048, label: "TEST", fileTime: time, notContentIndexed: true)
        let upgrade = try #require(FormatExNTFS.upgrade(l, label: "TEST", fileTime: time, notContentIndexed: true, mount: .init(time),
                                                        guid: FormatExNTFS.hex("daf4098a12f5f1118074525400123456")))
        for p in parts + upgrade {
            try h.seek(toOffset: p.offset)
            try h.write(contentsOf: Data(p.data))
        }
        return (path, l)
    }

    struct Attr { let type: UInt32; let id: Int; let nonResident: Bool; let value: [UInt8]; let runs: [(Int64, Int64)]
        let sizes: [Int] }  // non-resident: allocated, data, initialized
    struct Record { let used: Int; let nextID: Int; let endFill: Int; let attrs: [Attr]
        func first(_ t: UInt32) -> Attr? { attrs.first { $0.type == t } }
        func all(_ t: UInt32) -> [Attr] { attrs.filter { $0.type == t } }
    }

    static func record(_ path: String, _ l: FormatExNTFS.Layout, _ n: Int) throws -> Record {
        let h = try #require(FileHandle(forReadingAtPath: path))
        defer { try? h.close() }
        try h.seek(toOffset: l.mftLCN * l.clusterBytes + UInt64(n) * 1024)
        var r = [UInt8](try #require(try h.read(upToCount: 1024)))
        FormatExNTFS.unprotect(&r, usaOffset: 0x30)
        func g(_ o: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(r[o + $1]) << (8 * $1) } }
        var attrs: [Attr] = [], o = g(0x14, 2)
        while g(o, 4) != 0xFFFF_FFFF {
            let len = g(o + 4, 4), nr = r[o + 8] != 0
            var runs: [(Int64, Int64)] = []
            if nr {
                var p = o + g(o + 0x20, 2), lcn: Int64 = 0
                while r[p] != 0 {
                    let ln = Int(r[p] & 15), lo = Int(r[p] >> 4)
                    let count = Int64(g(p + 1, ln))
                    var delta = Int64(g(p + 1 + ln, lo))
                    if lo > 0, r[p + ln + lo] & 0x80 != 0 { delta -= Int64(1) << (8 * lo) }
                    lcn += delta
                    runs.append((lcn, count))
                    p += 1 + ln + lo
                }
            }
            let value = nr ? [] : Array(r[(o + g(o + 0x14, 2))..<(o + g(o + 0x14, 2) + g(o + 0x10, 4))])
            attrs.append(Attr(type: UInt32(g(o, 4)), id: g(o + 0x0E, 2), nonResident: nr, value: value, runs: runs,
                              sizes: nr ? [g(o + 0x28, 8), g(o + 0x30, 8), g(o + 0x38, 8)] : []))
            o += len
        }
        return Record(used: g(0x18, 4), nextID: g(0x28, 2), endFill: g(g(0x18, 4) - 4, 4), attrs: attrs)
    }

    /// The update sequence number of an MFT record or an index block at a byte offset of the volume.
    static func usn(_ path: String, _ offset: UInt64) throws -> UInt64 {
        let h = try #require(FileHandle(forReadingAtPath: path))
        defer { try? h.close() }
        try h.seek(toOffset: offset)
        let b = [UInt8](try #require(try h.read(upToCount: 0x40)))
        return le(b, Int(le(b, 4, 2)), 2)
    }

    static func le(_ b: [UInt8], _ o: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[o + $1]) << (8 * $1) } }

    static func write(_ v: OpaquePointer, _ path: String, _ bytes: Int, hint: Bool = true) throws {
        let f = try #require(mr_ntfs_create(v, path, hint ? UInt64(bytes) : 0))
        let data = [UInt8](repeating: 0x5A, count: bytes)
        #expect(data.withUnsafeBytes { mr_ntfs_write(f, $0.baseAddress, Int64(bytes)) } == Int64(bytes))
        #expect(mr_ntfs_close(f) == 0)
    }

    @Test func filesGetWhatNtfsSysGivesThem() throws {
        let (path, l) = try Self.volume()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let v = try #require(mr_ntfs_mount(path, 0))
        for d in ["BOOT", "EFI", "EFI/BOOT", "many"] { #expect(mr_ntfs_mkdir(v, d) == 0) }
        try Self.write(v, "EFI/BOOT/BOOTX64.EFI", 300_000)
        // syslinux.c: CreateFile(..., READONLY | SYSTEM | HIDDEN, ...), one WriteFile
        try Self.write(v, "ldlinux.sys", 69_145, hint: false)
        #expect(mr_ntfs_set_create_attributes(v, "ldlinux.sys", 0x07) == 0)
        for i in 1...120 { try Self.write(v, String(format: "many/f%04d.dat", i), 100 + i) }
        #expect(mr_ntfs_umount(v) == 0)

        // Records from 24 on (24-35: the upgrade's), in order
        let boot = try Self.record(path, l, 36), efi = try Self.record(path, l, 37), many = try Self.record(path, l, 39)
        let x64 = try Self.record(path, l, 40), ld = try Self.record(path, l, 41), f1 = try Self.record(path, l, 42)
        // $STANDARD_INFORMATION v3 with the $Secure id of ntfs.sys' descriptor, no $SECURITY_DESCRIPTOR
        for (r, id) in [(boot, 0x105), (efi, 0x105), (many, 0x105), (x64, 0x106), (ld, 0x106), (f1, 0x106)] {
            let si = try #require(r.first(0x10))
            #expect(si.value.count == 72)
            #expect(Self.le(si.value, 0x34, 4) == UInt64(id))
            #expect(r.first(0x50) == nil)
        }
        // Attributes: NOT_CONTENT_INDEXED from the root, archive on files, a new directory keeps the I30 bit in its
        // standard information until something is added to it; the file name keeps the creation attributes and sizes 0
        #expect(Self.le(try #require(boot.first(0x10)).value, 0x20, 4) == 0x1000_2000)
        #expect(Self.le(try #require(efi.first(0x10)).value, 0x20, 4) == 0x2000)
        #expect(Self.le(try #require(boot.first(0x30)).value, 0x38, 4) == 0x1000_2000)
        #expect(Self.le(try #require(x64.first(0x10)).value, 0x20, 4) == 0x2020)
        let xfn = try #require(x64.first(0x30)).value
        #expect(Self.le(xfn, 0x38, 4) == 0x2020 && Self.le(xfn, 0x28, 8) == 0 && Self.le(xfn, 0x30, 8) == 0)
        #expect(Self.le(try #require(ld.first(0x10)).value, 0x20, 4) == 0x2027)
        #expect(Self.le(try #require(ld.first(0x30)).value, 0x38, 4) == 0x2027)
        // Instances: SI 0, DATA 1, FN 2; data made non-resident gets a new one; a pushed-down index root is re-created
        #expect(x64.attrs.map { "\($0.type):\($0.id)" } == ["16:0", "48:2", "128:3"] && x64.nextID == 4)
        #expect(f1.attrs.map { "\($0.type):\($0.id)" } == ["16:0", "48:2", "128:1"] && f1.nextID == 3)
        #expect(many.attrs.map { "\($0.type):\($0.id)" } == ["16:0", "48:2", "144:6", "160:3", "176:4"])
        // Clusters: next fit from the first free one, the preallocated file in one run
        let sec = try Self.record(path, l, 9)
        #expect(sec.used == 912 && sec.attrs.map { "\($0.type):\($0.id)" } == ["16:0", "48:7", "128:8", "144:11", "144:5", "160:9", "176:10"])
        #expect(try #require(sec.first(0xA0)).runs.map { [$0.0, $0.1] } == [[1415, 1]])
        // $SDS: the descriptors of an elevated administrator's files, owner BUILTIN\Administrators and the group
        // S-1-5-21-<machine>-513 of one random machine, at the $Secure ids above
        let sds = try #require(sec.first(0x80)).runs.first.map { r -> [UInt8] in
            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(r.0) * l.clusterBytes)
            return [UInt8](try h.read(upToCount: Int(l.clusterBytes)) ?? Data())
        }
        let admins: [UInt8] = [1, 2, 0, 0, 0, 0, 0, 5, 0x20, 0, 0, 0, 0x20, 2, 0, 0]
        var machines: Set<[UInt8]> = []
        var at = 0
        if let sds { while at + 20 <= sds.count, Self.le(sds, at + 16, 4) > 20 {
            let len = Int(Self.le(sds, at + 16, 4)), sd = Array(sds[(at + 20)..<(at + len)])
            if Self.le(sds, at + 4, 4) >= 0x105 {
                #expect(sd.count == 92 && Array(sd[48..<64]) == admins)
                #expect(Array(sd[64..<76]) == [1, 5, 0, 0, 0, 0, 0, 5, 21, 0, 0, 0] && Self.le(sd, 88, 4) == 513)
                machines.insert(Array(sd[76..<88]))
            }
            at = (at + len + 15) & ~15
        } }
        #expect(machines.count == 1)
        #expect(try #require(x64.first(0x80)).runs.map { [$0.0, $0.1] } == [[1416, 74]])
        #expect(try #require(ld.first(0x80)).runs.map { [$0.0, $0.1] } == [[1490, 17]])
        #expect(try #require(many.first(0xA0)).runs.map { [$0.0, $0.1] } == [[1507, 7]])
        // Times move in clock ticks of 15.625 ms
        let stamps = try [boot, efi, many, x64, ld, f1].flatMap { r in
            let si = try #require(r.first(0x10)).value
            return (0..<4).map { Int64(bitPattern: Self.le(si, 8 * $0, 8)) }
        }
        #expect(stamps.allSatisfy { ($0 - stamps[0]) % 156_250 == 0 })
        // Written back once per mount, as ntfs.sys' cache does: records and index blocks changed many times carry 2
        let mft = l.mftLCN * l.clusterBytes
        for n in [36, 39, 40, 41, 42] { #expect(try Self.usn(path, mft + UInt64(n) * 1024) == 2) }
        #expect(try Self.usn(path, 1507 * 4096) == 2 && Self.usn(path, 1415 * 4096) == 2)
    }

    @Test func freedRecordsAreReusedAndRenamesLeaveNoTail() throws {
        let (path, l) = try Self.volume()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let v = try #require(mr_ntfs_mount(path, 0))
        try Self.write(v, "lower.txt", 100)
        try Self.write(v, "README.TXT", 600)
        #expect(mr_ntfs_mkdir(v, "many") == 0)
        #expect(mr_ntfs_unlink(v, "README.TXT") == 0)
        try Self.write(v, "new1.bin", 20_000)
        #expect(mr_ntfs_rename(v, "lower.txt", "many/moved.txt") == 0)
        #expect(mr_ntfs_umount(v) == 0)
        // new1.bin reuses README.TXT's record 37
        let h = try #require(FileHandle(forReadingAtPath: path))
        defer { try? h.close() }
        try h.seek(toOffset: l.mftLCN * l.clusterBytes + 37 * 1024)
        var r = [UInt8](try #require(try h.read(upToCount: 1024)))
        FormatExNTFS.unprotect(&r, usaOffset: 0x30)
        #expect(Self.le(r, 0x10, 2) == 2)
        let fn = try #require(try Self.record(path, l, 37).first(0x30)).value
        #expect(String(decoding: (0..<Int(fn[0x40])).map { UInt16(Self.le(fn, 0x42 + 2 * $0, 2)) }, as: UTF16.self) == "new1.bin")
        // The renamed file's record: the new name (instance 3, current sizes) and nothing after the end
        try h.seek(toOffset: l.mftLCN * l.clusterBytes + 36 * 1024)
        r = [UInt8](try #require(try h.read(upToCount: 1024)))
        FormatExNTFS.unprotect(&r, usaOffset: 0x30)
        let moved = try Self.record(path, l, 36)
        #expect(moved.attrs.map { "\($0.type):\($0.id)" } == ["16:0", "48:3", "128:1"])
        #expect(r[moved.used..<1024].allSatisfy { $0 == 0 })
    }
    @Test func indexesAndTheMFTGrowAsNtfsSysGrowsThem() throws {
        let (path, l) = try Self.volume()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let v = try #require(mr_ntfs_mount(path, 0))
        #expect(mr_ntfs_mkdir(v, "rnd") == 0)
        // A value that would fill the record to 1024 bytes goes non-resident, one that leaves 8 bytes stays
        let long = String(repeating: "a", count: 50)
        try Self.write(v, "rnd/" + long, 640)
        try Self.write(v, "rnd/" + String(repeating: "b", count: 50), 648)
        // Names of random length in random order, enough for a few dozen index blocks and to grow the MFT
        var x: UInt32 = 12345
        func next() -> UInt32 { x = x &* 1_103_515_245 &+ 12345; return (x >> 16) & 0x7FFF }
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        for _ in 0..<300 {
            let name = String((0..<(4 + Int(next() % 48))).map { _ in chars[Int(next()) % chars.count] })
            try Self.write(v, "rnd/" + name, 100)
        }
        #expect(mr_ntfs_umount(v) == 0)

        let a = try Self.record(path, l, 37), b = try Self.record(path, l, 38)
        let aData = try #require(a.first(0x80)), bData = try #require(b.first(0x80))
        #expect(a.used == 1016 && !aData.nonResident)
        #expect(b.used < 1016 && bData.nonResident)
        // New records end in ntfs.sys' end marker
        #expect(a.endFill == 0x1147_7982 && b.endFill == 0x1147_7982)
        // The index allocation: 1 block at a time up to 8, then a third of it rounded down to a power of two
        let rnd = try Self.record(path, l, 36)
        let ia = try #require(rnd.first(0xA0)), bmp = try #require(rnd.first(0xB0))
        let blocks = ia.sizes[0] / 4096, used = bmp.value.reduce(0) { $0 + $1.nonzeroBitCount }
        func grown(_ n: Int) -> Int {
            var step = 1
            while n >= 8 && step * 2 <= n / 3 { step *= 2 }
            return n + step
        }
        let before = try #require((0..<blocks).first { grown($0) == blocks })
        #expect(blocks > 8 && used > before && used <= blocks)
        #expect(ia.sizes[1] == ia.sizes[0] && ia.sizes[2] == ia.sizes[0])
        // $MFT: its data takes the whole allocation, its standard information keeps its times and security id
        let mft = try Self.record(path, l, 0)
        let data = try #require(mft.first(0x80))
        #expect(data.sizes[0] > 64 * 1024 && data.sizes[1] == data.sizes[0] && data.sizes[2] == data.sizes[0])
        let si = try #require(mft.first(0x10)).value
        #expect(Self.le(si, 0, 8) == Self.time && Self.le(si, 8, 8) == Self.time && Self.le(si, 0x34, 4) == 0x100)
    }
}
