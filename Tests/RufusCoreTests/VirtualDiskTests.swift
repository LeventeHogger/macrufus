import Foundation
import Testing
import CryptoKit
@testable import RufusCore

/// VHD and VHDX inputs that Windows' virtual disk service attaches: differencing chains, sector bitmaps and VHDX
/// logs that were not replayed. References: VirtualBox (the fixture chain) and qemu-img (`convert -O raw`).
@Suite struct VirtualDiskTests {
    static let qemuImg = "/opt/homebrew/bin/qemu-img", qemuIO = "/opt/homebrew/bin/qemu-io"
    static var hasQemu: Bool {
        FileManager.default.isExecutableFile(atPath: qemuImg) && FileManager.default.isExecutableFile(atPath: qemuIO)
    }

    static func inflate(_ b64: String) throws -> Data {
        let z = try #require(Data(base64Encoded: b64, options: .ignoreUnknownCharacters))
        return try (z as NSData).decompressed(using: .zlib) as Data
    }

    /// The whole virtual disk, in reads that straddle block and sector boundaries
    static func readAll(_ v: VirtualDiskReader, chunk: Int = (1 << 20) + 3 * 4096 + 512) throws -> Data {
        var out = Data(count: Int(v.size))
        var off = 0
        while off < out.count {
            let n = min(chunk, out.count - off)
            try out.withUnsafeMutableBytes { try v.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[off..<off + n]), at: UInt64(off)) }
            off += n
        }
        return out
    }

    static func sha256(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    static func qemuRaw(_ img: String, format: String) throws -> Data {
        let out = img + ".raw"
        try Fixture.run(qemuImg, ["convert", "-f", format, "-O", "raw", img, out])
        defer { try? FileManager.default.removeItem(atPath: out) }
        return try Data(contentsOf: URL(fileURLWithPath: out))
    }

    static func write(_ d: Data, _ dir: URL, _ name: String) throws -> String {
        let p = dir.appendingPathComponent(name).path
        try d.write(to: URL(fileURLWithPath: p))
        return p
    }

    // MARK: VHD

    /// The VirtualBox chain reads as VirtualBox reads it, its parents found through the relative W2ru locators.
    @Test func differencingVHDChain() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        _ = try Self.write(Self.inflate(VirtualDiskFixtures.parent), dir, "parent.vhd")
        let child = try Self.write(Self.inflate(VirtualDiskFixtures.child), dir, "child.vhd")
        let grand = try Self.write(Self.inflate(VirtualDiskFixtures.grand), dir, "grand.vhd")
        let c = try VirtualDiskReader(path: child)
        #expect(c.kind == .vhdDifferencing && c.parent?.kind == .vhdDynamic)
        #expect(Self.sha256(try Self.readAll(c)) == VirtualDiskFixtures.childSHA256)
        let g = try VirtualDiskReader(path: grand)
        #expect(g.parent?.parent?.path == dir.appendingPathComponent("parent.vhd").path)
        #expect(Self.sha256(try Self.readAll(g)) == VirtualDiskFixtures.grandSHA256)
        #expect(Self.sha256(try Self.readAll(g, chunk: 512)) == VirtualDiskFixtures.grandSHA256)
        // Nothing local in the fixtures: the W2ku paths are Windows ones
        for f in [VirtualDiskFixtures.parent, VirtualDiskFixtures.child, VirtualDiskFixtures.grand] {
            let d = try Self.inflate(f)
            #expect(d.range(of: "/private".data(using: .utf16LittleEndian)!) == nil)
        }
    }

    /// Rewrites a differencing VHD's W2ru and W2ku locators (and the dynamic header checksum).
    static func setLocators(_ d: inout Data, w2ru: String, w2ku: String) {
        for i in 0..<8 {
            let e = 512 + 576 + 24 * i
            let code = String(decoding: d[e..<e + 4], as: UTF8.self)
            guard code == "W2ru" || code == "W2ku" else { continue }
            let off = Int(d.be64(e + 16)), space = Int(d.be32(e + 4))
            let s = (code == "W2ru" ? w2ru : w2ku).data(using: .utf16LittleEndian)!
            d.replaceSubrange(off..<off + space, with: Data(count: space))
            d.replaceSubrange(off..<off + s.count, with: s)
            for k in 0..<4 { d[e + 8 + k] = UInt8(s.count >> (8 * (3 - k)) & 0xFF) }
        }
        for k in 0..<4 { d[512 + 36 + k] = 0 }
        let sum = ~d[512..<1536].reduce(UInt32(0)) { $0 &+ UInt32($1) }
        for k in 0..<4 { d[512 + 36 + k] = UInt8(sum >> (8 * (3 - k)) & 0xFF) }
    }

    /// Windows tries W2ru, then W2ku; a parent that is not the one the child was made from is refused.
    @Test func vhdParentLookup() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let elsewhere = dir.appendingPathComponent("images")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let parentData = try Self.inflate(VirtualDiskFixtures.parent)
        let parent = try Self.write(parentData, elsewhere, "parent.vhd")
        var childData = try Self.inflate(VirtualDiskFixtures.child)
        let child = try Self.write(childData, dir, "child.vhd")
        // W2ru names "parent.vhd" next to the child: not there, and W2ku is a Windows path
        #expect(throws: VirtualDiskReader.Failure.self) { try VirtualDiskReader(path: child) }
        // The absolute W2ku is used when the relative W2ru does not lead to the parent
        Self.setLocators(&childData, w2ru: "missing.vhd", w2ku: parent)
        try childData.write(to: URL(fileURLWithPath: child))
        #expect(Self.sha256(try Self.readAll(VirtualDiskReader(path: child))) == VirtualDiskFixtures.childSHA256)
        // Windows-style relative paths
        Self.setLocators(&childData, w2ru: ".\\images\\parent.vhd", w2ku: "C:\\x.vhd")
        try childData.write(to: URL(fileURLWithPath: child))
        #expect(try VirtualDiskReader(path: child).parent?.path == parent)
        // Another disk at the parent's place: its unique ID differs
        var other = parentData
        for o in [68, parentData.count - 512 + 68] { other[o] ^= 0xFF }
        try other.write(to: URL(fileURLWithPath: parent))
        #expect(throws: VirtualDiskReader.Failure.self) { try VirtualDiskReader(path: child) }
        // The privileged helper opens every file of the chain through its opener (as the user)
        try parentData.write(to: URL(fileURLWithPath: parent))
        var opened: [String] = []
        _ = try VirtualDiskReader(path: child) { p in opened.append(p); return try VirtualDiskReader.plainOpen(p) }
        #expect(opened == [child, parent])
    }

    /// VHD specification, "Sector Bitmap": a dynamic disk's sector whose bit is clear is unused and reads as zeroes.
    @Test func dynamicVHDSectorBitmap() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        var d = try Self.inflate(VirtualDiskFixtures.parent)
        let path = try Self.write(d, dir, "p.vhd")
        var s = Data(count: 8192)
        try s.withUnsafeMutableBytes { try VirtualDiskReader(path: path).read(into: $0, at: 0) }
        #expect(s.allSatisfy { $0 == 0x5A })
        // Block 0's bitmap: clear sectors 0-7 (most significant bit first) and sector 9
        let bat = Int(d.be64(512 + 16)), block0 = Int(d.be32(bat)) * 512
        d[block0] = 0
        d[block0 + 1] &= ~0x40
        try d.write(to: URL(fileURLWithPath: path))
        try s.withUnsafeMutableBytes { try VirtualDiskReader(path: path).read(into: $0, at: 0) }
        #expect(s[0..<4096].allSatisfy { $0 == 0 })
        #expect(s[4096..<4608].allSatisfy { $0 == 0x5A } && s[4608..<5120].allSatisfy { $0 == 0 })
        #expect(s[5120...].allSatisfy { $0 == 0x5A })
    }

    @Test(.enabled(if: VirtualDiskTests.hasQemu)) func qemuImagesMatch() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        for (fmt, ext, opts) in [("vpc", "vhd", "subformat=dynamic"), ("vpc", "vhd", "subformat=fixed"),
                                 ("vhdx", "vhdx", "block_size=1M"), ("vhdx", "vhdx", "block_size=8M,log_size=1M")] {
            let p = dir.appendingPathComponent("q.\(ext)").path
            try? FileManager.default.removeItem(atPath: p)
            try Fixture.run(Self.qemuImg, ["create", "-q", "-f", fmt, "-o", opts, p, "40M"])
            try Fixture.run(Self.qemuIO, ["-c", "write -P 0x41 0 1536k", "-c", "write -P 0x42 9M 4k",
                                          "-c", "write -P 0x43 20971008 1024", "-c", "write -z 1M 4k", p])
            let raw = try Self.qemuRaw(p, format: fmt)
            let mine = try Self.readAll(VirtualDiskReader(path: p))
            // qemu sizes some VHDs by their CHS geometry: compare what both have
            let n = min(raw.count, mine.count)
            #expect(n >= 40 << 20 - 1 << 20 && raw.prefix(n) == mine.prefix(n), "\(opts)")
            #expect(mine[(1 << 20)..<((1 << 20) + 4096)].allSatisfy { $0 == 0 })
        }
    }

    // MARK: VHDX

    static func putLE(_ d: inout Data, _ o: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { d[o + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }

    static func setChecksum(_ d: inout Data, _ start: Int, _ len: Int) {
        putLE(&d, start + 4, 0, 4)
        putLE(&d, start + 4, UInt64(VirtualDiskReader.crc32c(d.subdata(in: start..<start + len))), 4)
    }

    /// The current header (valid checksum, highest sequence number) of a VHDX
    static func currentHeader(_ d: Data) -> Int {
        [64 * 1024, 128 * 1024].filter { VirtualDiskReader.checksumOK(d.subdata(in: $0..<$0 + 4096), at: 4) }
            .max { d.le64($0 + 8) < d.le64($1 + 8) }!
    }

    /// MS-VHDX 2.3.3: a log qemu wrote (its entries' checksums are qemu's) whose header still names it and whose
    /// BAT is the one before the logged update. Only a replay shows the data; the file is not written.
    @Test(.enabled(if: VirtualDiskTests.hasQemu)) func vhdxLogReplay() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("l.vhdx").path
        try Fixture.run(Self.qemuImg, ["create", "-q", "-f", "vhdx", "-o", "block_size=1M,log_size=1M", p, "32M"])
        let pristine = try Data(contentsOf: URL(fileURLWithPath: p))
        try Fixture.run(Self.qemuIO, ["-c", "write -P 0x61 0 1M", "-c", "write -P 0x62 3M 64k", "-c", "write -P 0x63 17M 512", p])
        let expected = try Self.qemuRaw(p, format: "vhdx")
        var d = try Data(contentsOf: URL(fileURLWithPath: p))
        // qemu's own header checksums validate with our CRC-32C
        let h = Self.currentHeader(d)
        #expect(VirtualDiskReader.checksumOK(d.subdata(in: h..<h + 4096), at: 4))
        #expect(d.subdata(in: h + 48..<h + 64) == Data(count: 16))
        // The log entries qemu left: take the newest one's GUID
        let logOff = Int(d.le64(h + 72)), logLen = Int(d.le32(h + 68))
        var guid = Data(), best: UInt64 = 0
        for s in stride(from: logOff, to: logOff + logLen, by: 4096) where d[s..<s + 4] == Data("loge".utf8) && d.le64(s + 16) >= best {
            best = d.le64(s + 16); guid = d.subdata(in: s + 32..<s + 48)
        }
        try #require(best > 0)
        d.replaceSubrange(h + 48..<h + 64, with: guid)
        Self.setChecksum(&d, h, 4096)
        // Back to the BAT before the writes (region table entry for the BAT)
        let rt = 192 * 1024
        var batOff = 0, batLen = 0
        for i in 0..<Int(d.le32(rt + 8)) where d.subdata(in: rt + 16 + 32 * i..<rt + 32 + 32 * i) == VirtualDiskReader.guidLE("2DC27766-F623-4200-9D64-115E9BFD4A08") {
            batOff = Int(d.le64(rt + 32 + 32 * i)); batLen = Int(d.le32(rt + 40 + 32 * i))
        }
        d.replaceSubrange(batOff..<batOff + batLen, with: pristine.subdata(in: batOff..<batOff + batLen))
        try d.write(to: URL(fileURLWithPath: p))
        let v = try VirtualDiskReader(path: p)
        #expect(try Self.readAll(v) == expected)
        #expect(try Data(contentsOf: URL(fileURLWithPath: p)) == d)
        // Without the GUID the stale BAT shows nothing
        var stale = d
        stale.replaceSubrange(h + 48..<h + 64, with: Data(count: 16))
        Self.setChecksum(&stale, h, 4096)
        let sp = try Self.write(stale, dir, "stale.vhdx")
        #expect(try Self.readAll(VirtualDiskReader(path: sp)).allSatisfy { $0 == 0 })
        // A log GUID no entry carries: the log cannot be replayed
        var bad = d
        bad[h + 48] ^= 0xFF
        Self.setChecksum(&bad, h, 4096)
        let bp = try Self.write(bad, dir, "bad.vhdx")
        #expect(throws: VirtualDiskReader.Failure.self) { try VirtualDiskReader(path: bp) }
    }

    /// Builds a differencing VHDX (MS-VHDX 2.2-2.6): 1 MB blocks, 512-byte sectors, the parent locator, a BAT with
    /// the chunk's sector bitmap entry. `blocks`: payload BAT entry state and data per block.
    static func differencingVHDX(size: UInt64, locator: [String: String], blocks: [Int: (state: UInt64, data: Data?)],
                                 bitmap: Data?) -> Data {
        let mb = 1 << 20
        var f = Data(count: 7 * mb)
        f.replaceSubrange(0..<8, with: Data("vhdxfile".utf8))
        for (i, h) in [64 * 1024, 128 * 1024].enumerated() {
            f.replaceSubrange(h..<h + 4, with: Data("head".utf8))
            putLE(&f, h + 8, UInt64(i + 1), 8)
            f.replaceSubrange(h + 32..<h + 48, with: VirtualDiskReader.guidLE(UUID().uuidString))
            putLE(&f, h + 66, 1, 2); putLE(&f, h + 68, UInt64(mb), 4); putLE(&f, h + 72, UInt64(mb), 8)
            setChecksum(&f, h, 4096)
        }
        let rt = 192 * 1024
        f.replaceSubrange(rt..<rt + 4, with: Data("regi".utf8))
        putLE(&f, rt + 8, 2, 4)
        f.replaceSubrange(rt + 16..<rt + 32, with: VirtualDiskReader.guidLE("2DC27766-F623-4200-9D64-115E9BFD4A08"))
        putLE(&f, rt + 32, UInt64(3 * mb), 8); putLE(&f, rt + 40, UInt64(mb), 4); putLE(&f, rt + 44, 1, 4)
        f.replaceSubrange(rt + 48..<rt + 64, with: VirtualDiskReader.guidLE("8B7CA206-4790-4B9A-B8FE-575F050F886E"))
        putLE(&f, rt + 64, UInt64(2 * mb), 8); putLE(&f, rt + 72, UInt64(mb), 4); putLE(&f, rt + 76, 1, 4)
        setChecksum(&f, rt, 64 * 1024)
        // Metadata: file parameters (HasParent), virtual size, logical sector size, parent locator
        var loc = Data(count: 20 + 12 * locator.count)
        loc.replaceSubrange(0..<16, with: VirtualDiskReader.vhdxLocatorTypeGUID)
        putLE(&loc, 18, UInt64(locator.count), 2)
        for (i, (k, v)) in locator.sorted(by: { $0.key < $1.key }).enumerated() {
            let kd = k.data(using: .utf16LittleEndian)!, vd = v.data(using: .utf16LittleEndian)!
            putLE(&loc, 20 + 12 * i, UInt64(loc.count), 4); loc.append(kd)
            putLE(&loc, 24 + 12 * i, UInt64(loc.count), 4); loc.append(vd)
            putLE(&loc, 28 + 12 * i, UInt64(kd.count), 2); putLE(&loc, 30 + 12 * i, UInt64(vd.count), 2)
        }
        var params = Data(count: 8); putLE(&params, 0, UInt64(mb), 4); putLE(&params, 4, 2, 4)
        var vsize = Data(count: 8); putLE(&vsize, 0, size, 8)
        var lss = Data(count: 4); putLE(&lss, 0, 512, 4)
        let items: [(String, Data)] = [("CAA16737-FA36-4D43-B3B6-33F0AA44E76B", params), ("2FA54224-CD1B-4876-B211-5DBED83BF4B8", vsize),
                                       ("8141BF1D-A96F-4709-BA47-F233A8FAAB5F", lss), ("A8D35F2D-B30B-454D-ABF7-D3D84834AB0C", loc)]
        let m = 2 * mb
        f.replaceSubrange(m..<m + 8, with: Data("metadata".utf8))
        putLE(&f, m + 10, UInt64(items.count), 2)
        var itemOff = 64 * 1024
        for (i, (g, v)) in items.enumerated() {
            let e = m + 32 + 32 * i
            f.replaceSubrange(e..<e + 16, with: VirtualDiskReader.guidLE(g))
            putLE(&f, e + 16, UInt64(itemOff), 4); putLE(&f, e + 20, UInt64(v.count), 4)
            f.replaceSubrange(m + itemOff..<m + itemOff + v.count, with: v)
            itemOff += (v.count + 7) / 8 * 8
        }
        // BAT at 3 MB; payload blocks from 4 MB; the sector bitmap block at 6 MB (chunk ratio 4096)
        let bat = 3 * mb
        var next = 4
        for (b, (state, data)) in blocks.sorted(by: { $0.key < $1.key }) {
            if let data {
                putLE(&f, bat + 8 * b, UInt64(next) << 20 | state, 8)
                f.replaceSubrange(next * mb..<next * mb + data.count, with: data)
                next += 1
            } else {
                putLE(&f, bat + 8 * b, state, 8)
            }
        }
        if let bitmap {
            putLE(&f, bat + 8 * 4096, 6 << 20 | 6, 8)
            f.replaceSubrange(6 * mb..<6 * mb + bitmap.count, with: bitmap)
        }
        return f
    }

    static func guidString(_ d: Data) -> String {
        let b = [UInt8](d)
        let u = [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...]
        return "{" + UUID(uuid: (u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7], u[8], u[9], u[10], u[11], u[12], u[13], u[14], u[15])).uuidString + "}"
    }

    /// A differencing VHDX over a qemu-made parent: fully present, partially present (sector bitmap), zero and
    /// absent blocks; the parent found by relative_path, then absolute_win32_path, and checked by parent_linkage.
    @Test(.enabled(if: VirtualDiskTests.hasQemu)) func differencingVHDX() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let pp = dir.appendingPathComponent("parent.vhdx").path
        try Fixture.run(Self.qemuImg, ["create", "-q", "-f", "vhdx", "-o", "block_size=1M", pp, "16M"])
        try Fixture.run(Self.qemuIO, ["-c", "write -P 0x11 0 16M", pp])
        var expected = try Self.qemuRaw(pp, format: "vhdx")
        let pd = try Data(contentsOf: URL(fileURLWithPath: pp))
        let ph = Self.currentHeader(pd)
        let linkage = Self.guidString(pd.subdata(in: ph + 32..<ph + 48))
        let mb = 1 << 20
        // Block 2 partially present: sectors 4100-4199 here, the rest from the parent (0xEE is never read)
        var partial = Data(repeating: 0xEE, count: mb)
        partial.replaceSubrange(4 * 512..<104 * 512, with: Data(repeating: 0xC1, count: 100 * 512))
        var bitmap = Data(count: mb)
        for s in 4100..<4200 { bitmap[s / 8] |= UInt8(1) << (s % 8) }
        let blocks: [Int: (state: UInt64, data: Data?)] = [2: (7, partial), 5: (6, Data(repeating: 0xD2, count: mb)), 7: (2, nil)]
        expected.replaceSubrange(4100 * 512..<4200 * 512, with: Data(repeating: 0xC1, count: 100 * 512))
        expected.replaceSubrange(5 * mb..<6 * mb, with: Data(repeating: 0xD2, count: mb))
        expected.replaceSubrange(7 * mb..<8 * mb, with: Data(count: mb))
        let cp = dir.appendingPathComponent("child.vhdx").path
        try Self.differencingVHDX(size: 16 << 20, locator: ["parent_linkage": linkage, "relative_path": ".\\parent.vhdx",
                                                             "absolute_win32_path": "C:\\VMs\\parent.vhdx"],
                                  blocks: blocks, bitmap: bitmap).write(to: URL(fileURLWithPath: cp))
        let v = try VirtualDiskReader(path: cp)
        #expect(v.kind == .vhdxDifferencing && v.parent?.path == pp)
        #expect(try Self.readAll(v) == expected)
        #expect(try Self.readAll(v, chunk: 4096 * 3) == expected)
        // absolute_win32_path is used when relative_path does not lead to the parent
        try Self.differencingVHDX(size: 16 << 20, locator: ["parent_linkage": linkage, "relative_path": "..\\gone\\parent.vhdx",
                                                             "absolute_win32_path": pp], blocks: blocks, bitmap: bitmap)
            .write(to: URL(fileURLWithPath: cp))
        #expect(try Self.readAll(VirtualDiskReader(path: cp)) == expected)
        // A parent whose DataWriteGuid is not the linkage is refused
        try Self.differencingVHDX(size: 16 << 20, locator: ["parent_linkage": "{\(UUID().uuidString)}", "relative_path": "parent.vhdx"],
                                  blocks: blocks, bitmap: bitmap).write(to: URL(fileURLWithPath: cp))
        #expect(throws: VirtualDiskReader.Failure.self) { try VirtualDiskReader(path: cp) }
        // The image scan reports the virtual size, as VhdMountImageAndGetSize() does
        try Self.differencingVHDX(size: 16 << 20, locator: ["parent_linkage": linkage, "relative_path": "parent.vhdx"],
                                  blocks: blocks, bitmap: bitmap).write(to: URL(fileURLWithPath: cp))
        #expect(try VirtualDiskReader(path: cp).size == 16 << 20)
    }

    @Test func crc32c() {
        // RFC 3720 B.4 test vectors
        #expect(VirtualDiskReader.crc32c(Data(count: 32)) == 0x8A91_36AA)
        #expect(VirtualDiskReader.crc32c(Data(repeating: 0xFF, count: 32)) == 0x62A8_AB43)
        #expect(VirtualDiskReader.crc32c(Data((0..<32).map { UInt8($0) })) == 0x46DD_794E)
    }
}
