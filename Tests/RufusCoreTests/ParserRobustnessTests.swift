import Foundation
import Testing
@testable import RufusCore

// Parsers of data taken from an image (WIM XML and header, FFU, registry hives, BCD, Xpress, PE resources) must
// fail cleanly on anything crafted: no trap, no endless loop, no external entity. The fuzz tests feed random and
// mutated inputs with fixed seeds, so a failure can be replayed.

/// SplitMix64: a small deterministic generator for the fuzz tests
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func bytes(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &self) } }

    /// `seed` with a few bytes flipped, overwritten with interesting values, or cut short
    mutating func mutate(_ seed: [UInt8]) -> [UInt8] {
        var d = seed
        guard !d.isEmpty else { return bytes(Int.random(in: 0..<64, using: &self)) }
        for _ in 0..<Int.random(in: 1...8, using: &self) {
            let i = Int.random(in: 0..<d.count, using: &self)
            switch Int.random(in: 0..<4, using: &self) {
            case 0: d[i] ^= UInt8(1 << Int.random(in: 0..<8, using: &self))
            case 1: d[i] = [0x00, 0xFF, 0x7F, 0x80][Int.random(in: 0..<4, using: &self)]
            case 2:
                for k in i..<min(d.count, i + 4) { d[k] = 0xFF }
            default: d[i] = UInt8.random(in: 0...255, using: &self)
            }
        }
        if Int.random(in: 0..<8, using: &self) == 0 { d = Array(d.prefix(Int.random(in: 0..<d.count, using: &self))) }
        return d
    }
}

@Suite struct ParserRobustnessTests {
    static func reader(_ d: Data) -> (UInt64, Int) -> Data? {
        { o, n in
            guard o < UInt64(d.count) else { return Data() }
            return d.subdata(in: Int(o)..<min(d.count, Int(o) + n))
        }
    }

    // XXE: an external entity in a WIM's XML must not be loaded (wimlib's own XML parser has no entities at all)
    @Test func wimXMLExternalEntity() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let secret = dir.appendingPathComponent("xxe-secret.txt")
        try Data("TOP-SECRET".utf8).write(to: secret)
        let xml = """
        <?xml version="1.0"?><!DOCTYPE WIM [<!ENTITY e SYSTEM "\(secret.absoluteString)">]>\
        <WIM><IMAGE INDEX="1"><NAME>&e;</NAME><WINDOWS><ARCH>9</ARCH></WINDOWS></IMAGE></WIM>
        """
        let d = Fixture.wim(xml: xml)
        let w = try WimReader.info(size: UInt64(d.count), read: Self.reader(d)).get()
        if let x = WimXML(w.xml) {
            let name = x.images.first?.name ?? ""
            #expect(name.range(of: "TOP-SECRET") == nil)
        }
    }

    // xml_data_reshdr offset + size past UInt64.max: an invalid header, not a trap
    @Test func wimHeaderOverflow() {
        var d = [UInt8](Fixture.wim(xml: "<WIM/>"))
        for i in 80..<88 { d[i] = 0xFF }
        let r = WimReader.info(size: UInt64(d.count), read: Self.reader(Data(d)))
        if case .failure(let e) = r { #expect(e.code == 33) } else { Issue.record("expected WIMLIB_ERR_XML") }
    }

    // MARK: FFU

    static func parseFFU(_ f: [UInt8]) throws -> FFU.Image {
        try FFU.parse(fileSize: UInt64(f.count)) { off, n in
            guard off <= UInt64(f.count), n <= f.count - Int(off) else { throw FFU.FormatError.corrupt("eof") }
            return Array(f[Int(off)..<(Int(off) + n)])
        }
    }

    // STORE_HEADER.dwBlockSizeInBytes × block count past UInt64.max (it trapped), and a block size no tool writes
    @Test func ffuBlockSizeOverflow() {
        let (file, _, _) = FFUFormat.buildImage(compressed: false)
        var f = file
        for (i, v) in [0x00, 0xFE, 0xFF, 0xFF].enumerated() { f[262_144 + 204 + i] = UInt8(v) }   // 0xFFFFFE00
        for i in 0..<4 { f[262_144 + 248 + 4 + i] = 0xFF; f[262_144 + 248 + 20 + i] = 0xFF }      // × 2^33 blocks
        #expect(throws: FFU.FormatError.corrupt("block size")) { try Self.parseFFU(f) }
        f = file
        for (i, v) in [0x00, 0x00, 0x00, 0x08].enumerated() { f[262_144 + 204 + i] = UInt8(v) }   // 128 MB
        #expect(throws: FFU.FormatError.corrupt("block size")) { try Self.parseFFU(f) }
        f = file
        for (i, v) in [0x00, 0x00, 0x00, 0x04].enumerated() { f[262_144 + 204 + i] = UInt8(v) }   // 64 MB: too short
        for i in 0..<4 { f[262_144 + 248 + 4 + i] = 0xFF }                                       // 2^32-1 blocks
        #expect(throws: FFU.FormatError.corrupt("truncated block data")) { try Self.parseFFU(f) }
    }

    // A GPT header whose entry count × size overflows Int (it trapped), and one larger than a sector (it trapped
    // when the backup header was built)
    @Test func ffuGPTOverflow() throws {
        let (primary, _) = FFUFormat.gptDisk(sectors: 524_288)
        let entries = Array(primary[1024..<(1024 + 16384)])
        func sign(_ h: inout [UInt8], size: Int) {
            for i in 16..<20 { h[i] = 0 }
            let c = CRC32.checksum(Array(h[0..<size]))
            for i in 0..<4 { h[16 + i] = UInt8(c >> (8 * UInt32(i)) & 0xFF) }
        }
        var h = Array(primary[512..<1024])
        for i in 80..<88 { h[i] = 0xFF }
        sign(&h, size: 92)
        #expect(FFUDisk.parseGPT(header: h, entries: entries) == nil)
        h = Array(primary[512..<1024]) + [UInt8](repeating: 0, count: 512)
        h[12] = 0x58; h[13] = 0x02                                                               // 600-byte header
        sign(&h, size: 600)
        #expect(FFUDisk.parseGPT(header: h, entries: entries) != nil)
        #expect(FFUDisk.relocateBackupGPT(primaryHeader: h, entries: entries, sectorSize: 512, diskSize: 655_360 * 512) == nil)
        #expect(FFUDisk.relocateBackupGPT(primaryHeader: Array(primary[512..<1024]), entries: entries, sectorSize: 512,
                                          diskSize: 40 * 512) == nil)
    }

    @Test func ffuFuzz() {
        var rng = SeededRandom(0xFF0)
        for compressed in [false, true] {
            let (file, _, _) = FFUFormat.buildImage(compressed: compressed)
            // Mutations in the headers (security, image, store), where the parser reads
            let headers = Array(file[0..<(262_144 + 4096)])
            for _ in 0..<400 {
                let f = rng.mutate(headers) + file[min(file.count, 262_144 + 4096)...]
                if let img = try? Self.parseFFU(f), let s = img.stores.first {
                    _ = img.hash(chunkAt: s.logicalPayloadOffset + s.payloadSize)
                    _ = img.hash(chunkAt: 0)
                }
            }
        }
    }

    // MARK: PE resources and Xpress

    /// A PE32+ file with one .rsrc section (VA 0x1000, file offset 0x200) holding `rsrc`
    static func pe(rsrc: [UInt8]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x200)
        b[0] = 0x4D; b[1] = 0x5A; b[0x3C] = 0x40
        b[0x40] = 0x50; b[0x41] = 0x45                                   // "PE\0\0"
        b[0x44] = 0x64; b[0x45] = 0x86; b[0x46] = 1                      // AMD64, one section
        put32(&b, 0x40 + 24 + 112 + 16, 0x1000); put32(&b, 0x40 + 24 + 112 + 20, UInt32(rsrc.count))
        let s = 0x40 + 264
        for (i, c) in ".rsrc".utf8.enumerated() { b[s + i] = c }
        put32(&b, s + 8, 0x1000); put32(&b, s + 12, 0x1000); put32(&b, s + 16, UInt32(rsrc.count)); put32(&b, s + 20, 0x200)
        return b + rsrc + [UInt8](repeating: 0, count: 64)
    }

    // A resource directory whose entries point back at itself (it recursed until the stack ran out)
    @Test func peResourceLoop() throws {
        var r = [UInt8](repeating: 0, count: 64)
        r[14] = 2                                                        // two id entries, both "directory at 0"
        Self.put32(&r, 16 + 4, 0x8000_0000); Self.put32(&r, 24 + 4, 0x8000_0000)
        let pe = try #require(SecureBootInfo.PE(Self.pe(rsrc: r)))
        let root = try #require(pe.rvaToPhysical(0x1000))
        var found = false
        #expect(pe.findResourceRva(Array("SVN".utf16), root: root, dir: root, found: &found) == nil)
        // Two levels of 256 entries that all lead to the same directory: searched once, not 256^n times
        var d = [UInt8](repeating: 0, count: 2 * (16 + 8 * 256))
        for level in 0..<2 {
            let o = level * (16 + 8 * 256)
            d[o + 14] = 0; d[o + 15] = 1                                 // 256 id entries
            for i in 0..<256 { Self.put32(&d, o + 16 + 8 * i + 4, 0x8000_0000 | UInt32(level == 0 ? 16 + 8 * 256 : 0)) }
        }
        let pe2 = try #require(SecureBootInfo.PE(Self.pe(rsrc: d)))
        found = false
        #expect(pe2.findResourceRva(Array("SVN".utf16), root: root, dir: root, found: &found) == nil)
    }

    /// FindResourceRva(): a directory entry that points at the root or outside the image ends the search of its level,
    /// also when a later entry would match (Rufus 067e3d3, after 4.16)
    @Test func peResourceBounds() throws {
        // root: id entry 1 → directory `first`, id entry 2 → data entry at 0x30 (rva 0x1070, 4 bytes)
        func rsrc(first: UInt32) -> [UInt8] {
            var r = [UInt8](repeating: 0, count: 0x80)
            r[14] = 2
            Self.put32(&r, 16, 1); Self.put32(&r, 20, 0x8000_0000 | first)
            Self.put32(&r, 24, 2); Self.put32(&r, 28, 0x30)
            Self.put32(&r, 0x30, 0x1070); Self.put32(&r, 0x34, 4)
            return r
        }
        func search(_ first: UInt32) throws -> UInt32? {
            let pe = try #require(SecureBootInfo.PE(Self.pe(rsrc: rsrc(first: first))))
            let root = try #require(pe.rvaToPhysical(0x1000))
            var found = true        // the name is already matched: the first data entry is the answer
            return pe.findResourceRva(Array("SVN".utf16), root: root, dir: root, found: &found)?.0
        }
        #expect(try search(0x50) == 0x1070)            // an empty directory inside the image: the search goes on
        #expect(try search(0) == nil)                  // the root itself
        #expect(try search(0x10_0000) == nil)          // outside the image
    }

    /// PE256Buffer(): a section whose data is not inside the image has no hash (Rufus 067e3d3, after 4.16)
    @Test func pe256Bounds() throws {
        var b = Self.pe(rsrc: [UInt8](repeating: 0xAA, count: 0x400))
        b[0x40 + 20] = 240                             // SizeOfOptionalHeader
        b[0x40 + 24] = 0x0B; b[0x40 + 25] = 0x02       // PE32+
        Self.put32(&b, 0x40 + 24 + 36, 0x200)          // FileAlignment
        Self.put32(&b, 0x40 + 24 + 60, 0x200)          // SizeOfHeaders
        Self.put32(&b, 0x40 + 24 + 108, 16)            // NumberOfRvaAndSizes
        #expect(SecureBootInfo.pe256(b) != nil)
        let s = 0x40 + 264
        var out = b
        Self.put32(&out, s + 20, UInt32(b.count))      // PointerToRawData at the end of the file
        #expect(SecureBootInfo.pe256(out) == nil)
        out = b
        Self.put32(&out, s + 16, 0x10_0000)            // SizeOfRawData larger than the file
        #expect(SecureBootInfo.pe256(out) == nil)
    }

    /// IsBootloaderRevoked(): the first "CA 2023" of the issuer's name must end it (Rufus 2d7ab23, after 4.16)
    @Test func ca2023Names() {
        for n in ["Windows UEFI CA 2023", "Microsoft UEFI CA 2023", "Microsoft Option ROM UEFI CA 2023", "CA 2023"] {
            #expect(SecureBootInfo.isCA2023Name(n), "\(n)")
        }
        for n in ["Microsoft Corporation UEFI CA 2011", "Microsoft Windows Production PCA 2011", "CA 2023 CA 2023",
                  "UEFI CA 20231", "A 2023", ""] {
            #expect(!SecureBootInfo.isCA2023Name(n), "\(n)")
        }
    }

    /// DisplayISOProps(): "Uses: UEFI", with the Secure Boot CA of the bootloaders (Rufus 2d7ab23, after 4.16)
    @Test func usesUEFILine() {
        func line(_ set: (inout ImgReport) -> Void) -> String? {
            var r = ImgReport(), lines: [String] = []
            set(&r)
            RufusImageScan.displayISOProps(r, size: .english) { lines.append($0) }
            return lines.first { $0.hasPrefix("  Uses: UEFI") || $0.hasPrefix("  Uses: EFI") }
        }
        #expect(line { $0.hasEFI = 0x08 } == "  Uses: UEFI ")
        #expect(line { $0.hasEFI = 0x08; $0.hasSecurebootBootloader = 1 } == "  Uses: UEFI with Secure Boot (CA 2011)")
        #expect(line { $0.hasEFI = 0x08; $0.hasSecurebootBootloader = 0x101 } == "  Uses: UEFI with Secure Boot (CA 2023)")
        #expect(line { $0.hasEFI = 0x08; $0.hasSecurebootBootloader = 0x100 } == "  Uses: UEFI with Secure Boot (CA 2023)")
        #expect(line { $0.hasEFI = 1; $0.wininstIndex = 1; $0.wininstPath = ["?:/sources/install.wim"]; $0.hasSecurebootBootloader = 1 }
                == "  Uses: UEFI (win7_x64)")
        #expect(line { $0.hasEFI = 0x80; $0.efiImgPath = "/boot/efi.img" } == "  Uses: EFI (through '/boot/efi.img')")
        // The revocation alert ignores the CA 2023 bit
        var r = ImgReport(); r.hasSecurebootBootloader = 0x101
        #expect(r.revokedBootloaderAlert == nil && r.isCA2023Signed)
    }

    @Test func peResourceFuzz() throws {
        // type 10 (RCDATA) → name "SVN" → language 0x409 → 4 bytes of data, as a linker writes it
        var r = [UInt8](repeating: 0, count: 0x80)
        r[14] = 1; Self.put32(&r, 16, 10); Self.put32(&r, 20, 0x8000_0018)
        r[0x18 + 12] = 1; Self.put32(&r, 0x18 + 16, 0x8000_0060); Self.put32(&r, 0x18 + 20, 0x8000_0030)
        r[0x30 + 14] = 1; Self.put32(&r, 0x30 + 16, 0x409); Self.put32(&r, 0x30 + 20, 0x48)
        Self.put32(&r, 0x48, 0x1070); Self.put32(&r, 0x4C, 4)
        r[0x60] = 3; for (i, c) in "SVN".utf16.enumerated() { r[0x62 + 2 * i] = UInt8(c) }
        Self.put32(&r, 0x70, 0x0002_0001)
        let seed = Self.pe(rsrc: r)
        let pe = try #require(SecureBootInfo.PE(seed))
        let root = try #require(pe.rvaToPhysical(0x1000))
        var found = false
        let hit = try #require(pe.findResourceRva(Array("SVN".utf16), root: root, dir: root, found: &found))
        #expect(hit.0 == 0x1070 && hit.1 == 4)
        var rng = SeededRandom(0x5E5)
        for _ in 0..<3000 {
            let m = Array(seed[0..<0x200]) + rng.mutate(Array(seed[0x200...]))
            guard let p = SecureBootInfo.PE(m), let root = p.rvaToPhysical(0x1000) else { continue }
            found = false
            _ = p.findResourceRva(Array("SVN".utf16), root: root, dir: root, found: &found)
            _ = SecureBootInfo.isRevokedBySvn(p) { _ in }
        }
    }

    @Test func xpressFuzz() throws {
        let data: [UInt8] = (0..<20_000).map { UInt8(truncatingIfNeeded: $0 / 3 &* 7) }
        var c = [UInt8](repeating: 0, count: XpressLZ77.maxCompressedSize(data.count))
        let n = data.withUnsafeBytes { s in c.withUnsafeMutableBytes { XpressLZ77.compress(s, into: $0) } }
        let seed = Array(c[0..<n])
        var rng = SeededRandom(0x7E55)
        for i in 0..<3000 {
            let m = i % 10 == 0 ? rng.bytes(Int.random(in: 0..<512, using: &rng)) : rng.mutate(seed)
            var out = [UInt8](repeating: 0, count: Int.random(in: 0...data.count, using: &rng))
            _ = try? m.withUnsafeBytes { s in try out.withUnsafeMutableBytes { try XpressLZ77.decompress(s, into: $0) } }
        }
    }

    // MARK: ISO9660 / Joliet / Rock Ridge / UDF (libcdio, through ISOExtract)

    /// Takes the extraction and drops it, with a bound on what a fuzzed size may ask for
    final class NullTarget: ISOExtractTarget {
        var displayRoot: String { "/Volumes/T" }
        var names = Set<String>()
        func makeDirectory(_ rel: String) throws { names.insert(rel) }
        final class Sink: ISOFileSink {
            func write(_ data: UnsafeRawBufferPointer) throws {}
            func close() throws {}
        }
        func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink {
            guard !names.contains(rel), size < 1 << 30 else { throw ISOTargetError("create \(rel)") }
            names.insert(rel)
            return Sink()
        }
        func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {}
        func exists(_ rel: String) -> Bool { names.contains(rel) }
        func remove(_ rel: String) throws { names.remove(rel) }
        func rename(_ from: String, _ to: String) throws { names.remove(from); names.insert(to) }
        func readFile(_ rel: String) throws -> Data? { nil }
        func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws { names.insert(rel) }
        func listDirectory(_ rel: String) -> [(name: String, hidden: Bool)]? { nil }
        func uncompress(_ rel: String) throws -> Bool { false }
    }

    /// Mutates the volume descriptors and directories (the first 64 sectors from 16) of an image, then scans and
    /// extracts it
    func fuzzImage(_ iso: String, in dir: URL, seed: UInt64, rounds: Int) throws {
        let d = [UInt8](try Data(contentsOf: URL(fileURLWithPath: iso)))
        let lo = 16 * 2048, hi = min(d.count, 80 * 2048)
        var rng = SeededRandom(seed)
        let path = dir.appendingPathComponent("fuzz-\(seed).iso").path
        for _ in 0..<rounds {
            var m = Array(d[lo..<hi])
            for _ in 0..<Int.random(in: 1...4, using: &rng) { m = rng.mutate(m) }
            m += [UInt8](repeating: 0, count: max(0, hi - lo - m.count))            // keep the layout
            var image = Array(d[0..<lo])
            image += m
            image += d[hi...]
            try Data(image).write(to: URL(fileURLWithPath: path))
            let s = RufusISO(imagePath: path)
            _ = s.scan()
            let x = RufusISO(imagePath: path, report: s.report)
            x.restoreScanState(totalBlocks: max(s.totalBlocks, 1), extraBlocks: s.extraBlocks)
            x.log = { _ in }
            _ = try? x.extract(to: NullTarget(), options: ISOExtractOptions())
        }
    }

    @Test(.enabled(if: Fixture.mkisofs != nil)) func isoFuzz() throws {
        var files: [String: Data] = ["readme.txt": Data("ok".utf8), "efi/boot/bootx64.efi": Data(count: 3000)]
        for i in 0..<30 { files["dir\(i % 5)/sub/file-with-a-long-name-\(i).txt"] = Data(count: i * 100) }
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        try fuzzImage(try Fixture.mkiso("fuzz-rr", files, label: "FUZZ", in: dir), in: dir, seed: 0x150, rounds: 300)
    }

    @Test func udfFuzz() throws {
        var files: [String: Data] = ["readme.txt": Data("ok".utf8)]
        for i in 0..<30 { files["dir\(i % 5)/file-\(i).txt"] = Data(count: i * 100) }
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        try fuzzImage(try Fixture.makehybrid("fuzz-udf", files, label: "FUZZ", udf: true, in: dir), in: dir, seed: 0x0DF, rounds: 300)
    }

    // MARK: Syslinux version

    // GetSyslinuxVersion(): the comparison of the name before the version with the one after it had no bound, and
    // a version at the very end of the file had its terminator overwritten: both read past the buffer
    @Test func syslinuxVersionStaysInTheBuffer() {
        // "ISOLINUX " then "1\0 2/" repeated: the comparison matches up to the end of the file
        var b = [UInt8](repeating: 0x41, count: 100) + Array("ISOLINUX ".utf8)
        let i = b.count
        var n = 0
        while !(i + n >= 256 && n > 64 && n % 4 == 1) { n += 1 }
        b += (0..<n).map { [0x31, 0x00, 0x32, 0x2F][$0 % 4] }
        _ = RufusParser.syslinuxVersion(Data(b))
        // A version that ends the file
        let tail = [UInt8](repeating: 0x41, count: 300) + Array("SYSLINUX 6.04".utf8)
        let end = [UInt8](repeating: 0x41, count: 300 - 64) + Array("SYSLINUX 6.04".utf8) + [UInt8](repeating: 0x42, count: 64)
        #expect(RufusParser.syslinuxVersion(Data(end)).0 == 0x0604)
        _ = RufusParser.syslinuxVersion(Data(tail))
        // The usual case is unchanged
        let real = [UInt8](repeating: 0, count: 100) + Array("ISOLINUX 6.04 6.04-pre1".utf8) + [UInt8](repeating: 0, count: 200)
        #expect(RufusParser.syslinuxVersion(Data(real)) == (0x0604, "/pre1"))
        var rng = SeededRandom(0x515)
        let alphabet = Array("lLiInNuUxX \t\r\n=.-*/0123456789ISOSYS".utf8) + [0]
        for _ in 0..<3000 {
            var d = (0..<Int.random(in: 256...600, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
            let at = Int.random(in: 64..<(d.count - 70), using: &rng)
            d.replaceSubrange(at..<(at + 9), with: Array((Bool.random(using: &rng) ? "ISOLINUX " : "SYSLINUX ").utf8))
            _ = RufusParser.syslinuxVersion(Data(d))
        }
    }

    // MARK: Compressed images

    // The size of an .xz (index) or .7z (end header) image comes from a header the file gives: it was read into an
    // alloca() buffer of that size (16 GiB / 64 MiB), a stack overflow in the scan and the helper. Sparse files.
    @Test func compressedSizeHeadersAreBounded() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        func sparse(_ name: String, size: UInt64, _ parts: [(UInt64, [UInt8])]) throws -> String {
            let p = dir.appendingPathComponent(name).path
            #expect(FileManager.default.createFile(atPath: p, contents: nil))
            let h = try #require(FileHandle(forWritingAtPath: p))
            defer { try? h.close() }
            try h.truncate(atOffset: size)
            for (o, b) in parts { try h.seek(toOffset: o); try h.write(contentsOf: Data(b)) }
            return p
        }
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * UInt32($0)) & 0xFF) } }
        func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(v >> (8 * UInt64($0)) & 0xFF) } }
        let xzMagic: [UInt8] = [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]
        // xz: a 1 GiB index (backward size), in a file large enough to hold it
        let index: UInt64 = 1 << 30, xzSize = index + 4096
        let xz = try sparse("big.xz", size: xzSize, [(0, xzMagic), (xzSize - 12, [0, 0, 0, 0] + le32(UInt32(index / 4 - 1)) + [0, 0, 0x59, 0x5A])])
        #expect(Bled.uncompressedSize(xz, type: Bled.compressionType(forPath: xz)) <= 0)
        // 7z: a 60 MiB end header (under the cap, read from the heap) of zeroes
        let nh: UInt64 = 60 << 20
        let z = try sparse("big.7z", size: 32 + nh, [(0, [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + [0, 0, 0, 0] + le64(0) + le64(nh) + [0, 0, 0, 0])])
        #expect(Bled.uncompressedSize(z, type: Bled.sevenZip) <= 0)
        // A small index still gives the size: one record, 100000 bytes (VLI A0 8D 06)
        let idx: [UInt8] = [0x00, 0x01, 0x20, 0xA0, 0x8D, 0x06, 0, 0] + [0, 0, 0, 0]          // + padding, CRC32
        let small = try sparse("small.xz", size: 64 + 12, [(0, xzMagic), (64 - UInt64(idx.count), idx),
                                                          (64, [0, 0, 0, 0] + le32(UInt32(idx.count / 4 - 1)) + [0, 0, 0x59, 0x5A])])
        #expect(Bled.uncompressedSize(small, type: Bled.compressionType(forPath: small)) == 100_000)
    }

    // MARK: Registry hives and BCD stores

    static func sampleHive() throws -> [UInt8] {
        let h = RegistryHive(rootName: "ROOT", minorVersion: 5)
        let lab = try h.createKey(path: "Setup\\LabConfig")
        for n in Unattend.bypassNames { try h.setDWORD(lab, n, 1) }
        try h.setString(try h.createKey(path: "Select"), "Name", "a string value of some length")
        try h.setBinary(try h.createKey(path: "Big"), "Data", [UInt8](repeating: 0x5A, count: 20_000))
        for i in 0..<40 { try h.createKey(path: "Many\\K\(i)") }
        return [UInt8](h.data())
    }

    /// Every key, name and value of a hive, then an edit: what Rufus' callers do
    static func walk(_ h: RegistryHive) throws {
        var keys = [h.root]
        while let k = keys.popLast() {
            _ = h.name(of: k)
            for v in h.values(of: k) { _ = (v.string, v.strings, v.dword) }
            keys += h.subkeys(of: k)
        }
        try h.setDWORD(try h.createKey(path: "Setup\\LabConfig\\New"), "X", 1)
        _ = h.data()
    }

    static func u32(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
    static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { b[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }

    // Offsets and counts in key nodes, lists and values point outside the hive or loop (these trapped or recursed
    // until the stack ran out): the hive is refused when it is opened
    @Test func hiveCraftedCells() throws {
        let hive = try Self.sampleHive()
        let root = 4096 + Self.u32(hive, 0x24) + 4                       // the root nk's data
        let list = 4096 + Self.u32(hive, root + 0x1C) + 4                 // its subkey list's data
        func open(_ b: [UInt8]) throws { try Self.walk(try RegistryHive(data: Data(b))) }
        try open(hive)
        var b = hive; Self.put32(&b, root + 0x1C, 0x7FFF_FFF0)            // subkey list far outside
        #expect(throws: RegistryHive.Error.self) { try open(b) }
        b = hive; b[root + 0x48] = 0xFF; b[root + 0x49] = 0xFF            // name length past the cell
        #expect(throws: RegistryHive.Error.self) { try open(b) }
        b = hive; Self.put32(&b, root + 0x24, 0x4000_0000)                // value count past the list
        #expect(throws: RegistryHive.Error.self) { try open(b) }
        b = hive; b[list] = 0x72; b[list + 1] = 0x69                       // "ri" that lists itself
        b[list + 2] = 1; b[list + 3] = 0; Self.put32(&b, list + 4, UInt32(Self.u32(hive, root + 0x1C)))
        #expect(throws: RegistryHive.Error.self) { try open(b) }
        b = hive; Self.put32(&b, list + 4, UInt32(Self.u32(hive, 0x24)))  // a subkey that is the root: a loop
        #expect(throws: RegistryHive.Error.self) { try open(b) }
        b = hive; Self.put32(&b, 4096 + 0x20, 0x10)                       // first cell size breaks the bin
        #expect(throws: RegistryHive.Error.self) { try open(b) }
    }

    // A dirty hive (primary and secondary sequence numbers differ) has changes in its .LOG files, which RegLoadKey()
    // would replay: it is refused for editing (the unattend.xml fallback is used), and can still be read
    @Test func hiveDirty() throws {
        var b = try Self.sampleHive()
        Self.put32(&b, 8, UInt32(Self.u32(b, 4) + 1))
        #expect(throws: RegistryHive.Error("dirty hive (pending transaction logs)")) { try RegistryHive(data: Data(b)) }
        #expect(try RegistryHive(data: Data(b), allowDirty: true).key("Setup\\LabConfig") != nil)
    }

    /// sampleHive() with the 40 subkeys of "Many" in an "ri" index of two "li" lists, carved out of its "lh" cell
    static func indexRootHive() throws -> [UInt8] {
        var b = try sampleHive()
        let h = try RegistryHive(data: Data(b))
        let many = 4096 + Int(try #require(h.key("Many")).offset) + 4
        let cell = 4096 + u32(b, many + 0x1C)
        let size = -Int(Int32(bitPattern: UInt32(u32(b, cell))))
        let keys = (0..<40).map { u32(b, cell + 8 + 8 * $0) }
        let li = 8 + 4 * 20, ri = 16, rel = u32(b, many + 0x1C)
        #expect(size >= ri + 2 * li + 8)
        func cellAt(_ o: Int, _ n: Int, allocated: Bool = true) {
            put32(&b, cell + o, allocated ? UInt32(bitPattern: Int32(-n)) : UInt32(n))
        }
        cellAt(0, ri)
        b[cell + 4] = 0x72; b[cell + 5] = 0x69; b[cell + 6] = 2; b[cell + 7] = 0
        for j in 0..<2 {
            let o = ri + j * li
            put32(&b, cell + 8 + 4 * j, UInt32(rel + o))
            cellAt(o, li)
            b[cell + o + 4] = 0x6C; b[cell + o + 5] = 0x69; b[cell + o + 6] = 20; b[cell + o + 7] = 0
            for i in 0..<20 { put32(&b, cell + o + 8 + 4 * i, UInt32(keys[20 * j + i])) }
        }
        cellAt(ri + 2 * li, size - ri - 2 * li, allocated: false)
        return b
    }

    /// walk(), then edits that free and reuse cells (replacing values, big data, inserting into lists), and the
    /// written hive opened again
    static func walkAndEdit(_ h: RegistryHive) throws {
        try walk(h)
        for p in ["Many", "Big", "Select", "Setup"] {
            guard let k = h.key(p) else { continue }
            try h.createKey(k, "K15a")
            try h.createKey(k, "0")
            try h.setBinary(k, "Data", [UInt8](repeating: 0x33, count: 17_000))
            try h.setString(k, "Name", "x")
            try h.setBinary(k, "Data", [1, 2, 3, 4, 5])
        }
        try walk(try RegistryHive(data: h.data()))
    }

    // A "db" (big data) cell whose list names more segments than the size needs: the extra ones are not checked
    // when the hive is opened, and reading or replacing the value used them (index out of range)
    @Test func hiveBigDataExtraSegments() throws {
        var b = try Self.sampleHive()
        let h = try RegistryHive(data: Data(b))
        let big = 4096 + Int(try #require(h.key("Big")).offset) + 4
        let vk = 4096 + Self.u32(b, 4096 + Self.u32(b, big + 0x28) + 4) + 4
        let db = 4096 + Self.u32(b, vk + 8) + 4
        #expect(b[db] == 0x64 && b[db + 1] == 0x62 && b[db + 2] == 2)
        let list = 4096 + Self.u32(b, db + 4)
        #expect(-Int32(bitPattern: UInt32(Self.u32(b, list))) >= 16)
        b[db + 2] = 3; Self.put32(&b, list + 4 + 8, 0xFFFF_FFF0)
        let h2 = try RegistryHive(data: Data(b))
        #expect(h2.value(try #require(h2.key("Big")), "Data")?.data == [UInt8](repeating: 0x5A, count: 20_000))
        try Self.walkAndEdit(h2)
    }

    // An empty "ri" index under a key that has subkeys (insertSubkey() used sublist -1), and subkey counts that do
    // not match the list: refused when the hive is opened, as RegLoadKey() refuses a hive that fails its check
    @Test func hiveEmptyIndexRootAndCounts() throws {
        let hive = try Self.indexRootHive()
        try Self.walkAndEdit(try RegistryHive(data: Data(hive)))
        #expect(try RegistryHive(data: Data(hive)).subkeys(of: try #require(RegistryHive(data: Data(hive)).key("Many"))).count == 40)
        let h = try RegistryHive(data: Data(hive))
        let many = 4096 + Int(try #require(h.key("Many")).offset) + 4
        let ri = 4096 + Self.u32(hive, many + 0x1C) + 4
        var b = hive; b[ri + 2] = 0                                       // empty ri, 40 subkeys
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(b)) }
        b = hive; Self.put32(&b, many + 0x14, 41)                         // count past the list
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(b)) }
        b = hive; Self.put32(&b, many + 0x14, 0xFFFF_FFFF)                // count + 1 overflowed
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(b)) }
    }

    // Cells used twice (two values on one data cell, a list inside a key node): an edit of one would free or
    // overwrite the other
    @Test func hiveSharedCells() throws {
        let hive = try Self.sampleHive()
        let h = try RegistryHive(data: Data(hive))
        let lab = 4096 + Int(try #require(h.key("Setup\\LabConfig")).offset) + 4
        let vl = 4096 + Self.u32(hive, lab + 0x28) + 4
        var b = hive; Self.put32(&b, vl + 4, UInt32(Self.u32(hive, vl)))  // the first value listed twice
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(b)) }
        b = hive; Self.put32(&b, lab + 0x28, UInt32(Self.u32(hive, 0x24) + 8))   // value list inside the root nk
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(b)) }
    }

    /// Random mutations, and dwords of the cells replaced by small numbers or offsets of other cells (which pass the
    /// bounds checks), then reads and edits
    @Test func hiveFuzzEdits() throws {
        var rng = SeededRandom(0x5E6)
        for hive in [try Self.sampleHive(), try Self.indexRootHive()] {
            var cells: [UInt32] = []
            var c = 0x20
            while 4096 + c < hive.count {
                cells.append(UInt32(c))
                c += Int(Int32(bitPattern: UInt32(Self.u32(hive, 4096 + c))).magnitude)
                if c % 4096 == 0 { c += 0x20 }
            }
            for _ in 0..<150 {
                let b = rng.mutate(Array(hive[4096...]))
                if let h = try? RegistryHive(data: Data(Array(hive[0..<4096]) + b)) { try? Self.walkAndEdit(h) }
            }
            for _ in 0..<300 {
                var b = hive
                for _ in 0..<Int.random(in: 1...3, using: &rng) {
                    let i = 4096 + 4 * Int.random(in: 0..<((b.count - 4096) / 4), using: &rng)
                    Self.put32(&b, i, Bool.random(using: &rng) ? cells.randomElement(using: &rng)! : UInt32.random(in: 0...70, using: &rng))
                }
                if let h = try? RegistryHive(data: Data(b)) { try? Self.walkAndEdit(h) }
            }
        }
    }

    @Test func hiveFuzz() throws {
        let hive = try Self.sampleHive()
        var rng = SeededRandom(0x4E6)
        // The cells (the first bin onwards) more often than the base block
        for _ in 0..<3000 {
            let b = rng.mutate(Array(hive[4096...]))
            if let h = try? RegistryHive(data: Data(Array(hive[0..<4096]) + b)) { try? Self.walk(h) }
        }
        for _ in 0..<300 {
            if let h = try? RegistryHive(data: Data(rng.mutate(hive))) { try? Self.walk(h) }
        }
    }

    // A template object without a Description key (the store builder unwrapped it and trapped)
    @Test func bcdTemplateWithoutDescription() throws {
        let t = RegistryHive(rootName: "NewStoreRoot", minorVersion: 3)
        try t.createKey(path: "Objects\\{9dea862c-5cdd-4e70-acc1-f32b344d4795}\\Elements")
        try t.createKey(path: "Objects\\{7ea2e1ac-2e61-4728-aaa3-896d9d0a9f0e}\\Elements")
        let dev = BCDDevice.gpt(partition: Array(0x20..<0x30), disk: Array(0x10..<0x20))
        #expect(throws: BCDStore.Failure.self) {
            try BCDStore.create(template: t.data(), firmware: .uefi, system: dev, os: dev, description: "W")
        }
    }

    @Test func bcdFuzz() throws {
        let template = [UInt8](try syntheticBCDTemplate())
        let dev = BCDDevice.gpt(partition: Array(0x20..<0x30), disk: Array(0x10..<0x20))
        var rng = SeededRandom(0xBCD)
        for _ in 0..<1000 {
            let t = Array(template[0..<4096]) + rng.mutate(Array(template[4096...]))
            if let s = try? BCDStore.create(template: Data(t), firmware: .uefi, system: dev, os: dev, description: "W") {
                _ = try? BCDStore.disableRecovery(store: s)
            }
            _ = try? BCDStore.disableRecovery(store: Data(t))
        }
    }

    // A GPT whose entry size is 0 (DiskIdentity.parse() looped 2^32 times on the same entry), whose entry array LBA
    // is past Int (it trapped), or whose count × size overflows: no identity, as FFUDisk.parseGPT() decides
    @Test func diskIdentityCraftedGPT() throws {
        let plan = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .ntfs, bootable: true, extra: [.esp, .msr],
                                                  diskSize: 32 * GB, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                                  writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        let good = [UInt8](plan.gptAreas(diskGUID: UUID(), partGUIDs: plan.partitions.map { _ in UUID() }).primary)
        #expect(DiskIdentity.parse(good, sectorSize: 512)?.partitions.count == plan.partitions.count)
        func crafted(_ edit: (inout [UInt8]) -> Void) -> [UInt8] {
            var d = good
            edit(&d)
            for i in 528..<532 { d[i] = 0 }
            let c = CRC32.checksum(Array(d[512..<(512 + 92)]))
            for i in 0..<4 { d[528 + i] = UInt8(c >> (8 * UInt32(i)) & 0xFF) }
            return d
        }
        let bad: [[UInt8]] = [
            crafted { d in Self.putLE(&d, 512 + 80, 0xFFFF_FFFF, 4); Self.putLE(&d, 512 + 84, 0, 4) },             // size 0
            crafted { d in Self.putLE(&d, 512 + 72, .max, 8) },                                                    // LBA
            crafted { d in Self.putLE(&d, 512 + 80, 0xFFFF_FFFF, 4); Self.putLE(&d, 512 + 84, 0xFFFF_FFFF, 4) },   // overflow
            crafted { d in Self.putLE(&d, 512 + 80, 4096, 4) },                                                    // past the data
            crafted { d in Self.putLE(&d, 512 + 12, 4096, 4) },                                                    // header > sector
            crafted { d in d[1024 + 16] ^= 1 },                                                                    // entries CRC
            { var d = good; d[512 + 24] ^= 1; return d }(),                                                        // header CRC
        ]
        for (i, d) in bad.enumerated() { #expect(DiskIdentity.parse(d, sectorSize: 512) == nil, "case \(i)") }
    }

    // MARK: VHD and VHDX

    static func putLE(_ b: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { b[o + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }
    static func putBE(_ b: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { b[o + i] = UInt8(v >> (8 * UInt64(n - 1 - i)) & 0xFF) } }
    static let mbr: [UInt8] = { var m = [UInt8](repeating: 0x11, count: 512); m[510] = 0x55; m[511] = 0xAA; return m }()

    /// A VHD footer (big-endian): disk type 2 fixed / 3 dynamic, the dynamic header at `dataOffset`
    static func vhdFooter(size: UInt64, type: UInt32, dataOffset: UInt64 = .max) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: 512)
        for (i, c) in "conectix".utf8.enumerated() { f[i] = c }
        putBE(&f, 8, 2, 4); putBE(&f, 12, 0x10000, 4); putBE(&f, 16, dataOffset, 8)
        putBE(&f, 40, size, 8); putBE(&f, 48, size, 8); putBE(&f, 60, UInt64(type), 4)
        return f
    }

    /// A dynamic VHD of one 2 MB block: footer copy, dynamic header, BAT, the block (bitmap + data), footer
    static func dynamicVHD(blockSize: UInt32 = 0x20_0000, entries: UInt32 = 1) -> [UInt8] {
        var hdr = [UInt8](repeating: 0, count: 1024)
        for (i, c) in "cxsparse".utf8.enumerated() { hdr[i] = c }
        putBE(&hdr, 8, .max, 8); putBE(&hdr, 16, 1536, 8); putBE(&hdr, 24, 0x10000, 4)
        putBE(&hdr, 28, UInt64(entries), 4); putBE(&hdr, 32, UInt64(blockSize), 4)
        var bat = [UInt8](repeating: 0xFF, count: 512)
        putBE(&bat, 0, 4, 4)                                             // block 0 at sector 4
        let footer = vhdFooter(size: 0x20_0000, type: 3, dataOffset: 512)
        return footer + hdr + bat + [UInt8](repeating: 0xFF, count: 512) + mbr + [UInt8](repeating: 0, count: 0x20_0000 - 512) + footer
    }

    /// A VHDX with a 1 MB block size and one block present (the MBR at 1 MB), BAT at 256 KB, metadata at 320 KB
    static func vhdx(blockSize: UInt32 = 0x10_0000, logical: UInt32 = 512, size: UInt64 = 0x10_0000,
                     regions: UInt32 = 2, metaEntries: UInt16 = 3, batLength: UInt32 = 4096,
                     metaOffset: UInt64 = 320 * 1024, batEntry: UInt64 = 1 << 20 | 6) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: 0x20_0000)
        for (i, c) in "vhdxfile".utf8.enumerated() { f[i] = c }
        for (i, c) in "head".utf8.enumerated() { f[65536 + i] = c }
        putLE(&f, 65536 + 8, 1, 8)
        let rt = 192 * 1024
        for (i, c) in "regi".utf8.enumerated() { f[rt + i] = c }
        putLE(&f, rt + 8, UInt64(regions), 4)
        f.replaceSubrange(rt + 16..<rt + 32, with: VirtualDiskReader.guidLE("2DC27766-F623-4200-9D64-115E9BFD4A08"))
        putLE(&f, rt + 32, 256 * 1024, 8); putLE(&f, rt + 40, UInt64(batLength), 4)
        f.replaceSubrange(rt + 48..<rt + 64, with: VirtualDiskReader.guidLE("8B7CA206-4790-4B9A-B8FE-575F050F886E"))
        putLE(&f, rt + 64, metaOffset, 8); putLE(&f, rt + 72, 65536, 4)
        putLE(&f, 256 * 1024, batEntry, 8)
        let m = 320 * 1024
        for (i, c) in "metadata".utf8.enumerated() { f[m + i] = c }
        putLE(&f, m + 10, UInt64(metaEntries), 2)
        for (k, (g, v, n)) in [("CAA16737-FA36-4D43-B3B6-33F0AA44E76B", UInt64(blockSize), 8),
                               ("2FA54224-CD1B-4876-B211-5DBED83BF4B8", size, 8),
                               ("8141BF1D-A96F-4709-BA47-F233A8FAAB5F", UInt64(logical), 4)].enumerated() {
            let e = m + 32 + 32 * k, item = 4096 + 8 * k
            f.replaceSubrange(e..<e + 16, with: VirtualDiskReader.guidLE(g))
            putLE(&f, e + 16, UInt64(item), 4); putLE(&f, e + 20, UInt64(n), 4)
            putLE(&f, m + item, v, n)
        }
        f.replaceSubrange(0x10_0000..<0x10_0200, with: mbr)
        return f
    }

    /// Opens `bytes` as a virtual disk and reads its first and last sectors, as the scan and the DD write do.
    static func openVirtualDisk(_ bytes: [UInt8], ext: String) throws -> (VirtualDiskReader, [UInt8]) {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("t.\(ext)").path
        try Data(bytes).write(to: URL(fileURLWithPath: p))
        let v = try VirtualDiskReader(path: p)
        var first = [UInt8](repeating: 0, count: 512), last = first
        try first.withUnsafeMutableBytes { try v.read(into: $0, at: 0) }
        try last.withUnsafeMutableBytes { try v.read(into: $0, at: v.size > 512 ? v.size - 512 : 0) }
        return (v, first)
    }

    @Test func virtualDiskWellFormed() throws {
        var (v, first) = try Self.openVirtualDisk(Self.mbr + [UInt8](repeating: 0, count: 512)
                                                  + Self.vhdFooter(size: 1024, type: 2), ext: "vhd")
        #expect(v.kind == .vhdFixed && v.size == 1024 && first == Self.mbr)
        (v, first) = try Self.openVirtualDisk(Self.dynamicVHD(), ext: "vhd")
        #expect(v.kind == .vhdDynamic && v.size == 0x20_0000 && first == Self.mbr)
        (v, first) = try Self.openVirtualDisk(Self.vhdx(), ext: "vhdx")
        #expect(v.kind == .vhdx && v.size == 0x10_0000 && first == Self.mbr)
    }

    // Images made before Virtual PC 2004 end in a 511-byte footer (VHD specification, "Hard Disk Footer Format")
    @Test func vhd511ByteFooter() throws {
        let (v, first) = try Self.openVirtualDisk(Self.mbr + [UInt8](repeating: 0, count: 512)
                                                  + Array(Self.vhdFooter(size: 1024, type: 2).prefix(511)), ext: "vhd")
        #expect(v.kind == .vhdFixed && v.size == 1024 && first == Self.mbr)
    }

    // Crafted headers that trapped (division by zero, out-of-range subdata, off_t/Int conversions, overflow) or
    // allocated gigabytes: each is an invalid image, as Windows refuses to attach it
    @Test func virtualDiskCrafted() throws {
        let bad: [([UInt8], String)] = [
            (Self.dynamicVHD(blockSize: 0), "vhd"),                                    // block size 0
            (Self.dynamicVHD(blockSize: 100), "vhd"),                                  // not whole sectors
            (Self.dynamicVHD(entries: 0xFFFF_FFFF), "vhd"),                            // BAT past the end of the file
            (Self.mbr + Self.vhdFooter(size: .max, type: 2), "vhd"),                   // fixed disk larger than its file
            (Self.mbr + Self.vhdFooter(size: 1 << 20, type: 3, dataOffset: 1 << 63), "vhd"),
            (Self.vhdx(logical: 0), "vhdx"),                                            // chunk ratio 0
            (Self.vhdx(logical: 1000), "vhdx"),
            (Self.vhdx(blockSize: 0x1000), "vhdx"),                                     // below 1 MB
            (Self.vhdx(blockSize: 0x30_0000), "vhdx"),                                  // not a power of 2
            (Self.vhdx(regions: 3000), "vhdx"),                                         // over 2047 region entries
            (Self.vhdx(metaEntries: 3000), "vhdx"),                                     // over 2047 metadata entries
            (Self.vhdx(batLength: 0xFFFF_FFF0), "vhdx"),                                // BAT past the end of the file
            (Self.vhdx(metaOffset: 0xFFFF_FFFF_FFFF_0000), "vhdx"),
            (Self.vhdx(size: .max), "vhdx"),                                            // over 64 TB
            (Self.vhdx(batEntry: 0xFFFF_FFFF_FFFF_FFF6), "vhdx"),                       // block at 2^64 - 1 MB
        ]
        for (i, (b, ext)) in bad.enumerated() {
            #expect(throws: VirtualDiskReader.Failure.self, "case \(i)") { try Self.openVirtualDisk(b, ext: ext) }
        }
        // The scan logs it as VhdMountImageAndGetSize() does, and the image is not bootable
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("bad.vhdx").path
        try Data(Self.vhdx(logical: 0)).write(to: URL(fileURLWithPath: p))
        var r = ImgReport(), lines: [String] = []
        #expect(RufusImageScan.isCompressedBootableImage(p, &r, ignoreBootMarker: false) { lines.append($0) } == 0)
        #expect(!r.isVHD && lines == ["Could not open image '\(p)': Bad VHDX metadata"])
    }

    @Test func virtualDiskFuzz() throws {
        var rng = SeededRandom(0x7D)
        // The VHDX headers, region table, BAT and metadata; the VHD footer copy, dynamic header and BAT
        let vhdx = Array(Self.vhdx()[0..<(384 * 1024)]), vhd = Self.dynamicVHD()
        let vhdHead = Array(vhd[0..<2048]), vhdTail = Array(vhd[2048..<(vhd.count - 512)]), vhdFooter = Array(vhd.suffix(512))
        for _ in 0..<1000 {
            _ = try? Self.openVirtualDisk(rng.mutate(vhdx), ext: "vhdx")
            _ = try? Self.openVirtualDisk(rng.mutate(vhdHead) + vhdTail + rng.mutate(vhdFooter), ext: "vhd")
        }
    }
}
