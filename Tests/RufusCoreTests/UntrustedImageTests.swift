import Foundation
import Testing
@testable import RufusCore

// Names taken from an image must never lead out of the target volume. Rufus builds "D:" + path + "/" + name and
// Windows normalises it (GetFullPathName(): '/' and '\' separate, ".." never leaves the drive root); MacRufus
// applies the same normalisation (RufusISO.windowsPath(), bled_mac_path.c) and every volume writer refuses what
// still looks unsafe (VolumePath). The crafted images below carry Rock Ridge, Joliet, UDF, efi.img (FAT LFN) and
// zip names with "../", "..\" and absolute paths; they are extracted into a "mount point" nested deep inside a
// jail directory through a target that joins paths naively, and nothing may appear outside the mount point.

enum Crafted {
    /// The hostile names (64 characters at most: Joliet's limit) and where they must end up below the volume root.
    static func names(_ tag: String) -> [(name: String, expected: String)] {
        [(String(repeating: "../", count: 18) + "\(tag)up", "\(tag)up"),
         (String(repeating: "..\\", count: 18) + "\(tag)bs", "\(tag)bs"),
         ("/\(tag)abs", "\(tag)abs"),
         ("sub/../../\(tag)mid", "\(tag)mid")]
    }

    /// A harmless placeholder name of the same length, so that the image can be made by the usual tools and the
    /// name patched afterwards: "q" + a distinct letter + "q"…
    static func placeholder(_ i: Int, _ length: Int) -> String {
        "q" + String(UnicodeScalar(UInt8(0x61 + i))) + String(repeating: "q", count: length - 2)
    }

    /// Replaces every occurrence of each placeholder (ASCII, UTF-16BE and UTF-16LE) with its hostile name.
    static func patch(_ path: String, _ pairs: [(String, String)]) throws {
        var d = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        for (from, to) in pairs {
            precondition(from.utf8.count == to.utf8.count)
            var hits = 0
            let encodings: [(String) -> [UInt8]] = [
                { Array($0.utf8) },
                { $0.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } },
                { $0.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } },
            ]
            for enc in encodings {
                let f = enc(from), t = enc(to)
                var i = 0
                while i + f.count <= d.count {
                    if d[i] == f[0] && Array(d[i..<(i + f.count)]) == f {
                        d.replaceSubrange(i..<(i + f.count), with: t)
                        hits += 1
                        i += f.count
                    } else {
                        i += 1
                    }
                }
            }
            if hits == 0 { throw ISOTargetError("placeholder \(from) not found in \(path)") }
        }
        try Data(d).write(to: URL(fileURLWithPath: path))
    }

    /// A FAT12 efi.img (64 KB, 512-byte sectors and clusters) with /EFI/BOOT/BOOTX64.EFI (so that Rufus dumps it),
    /// long file names in the root directory, and directories that lead back to the root and to their parent.
    static func efiImg(lfn: [String]) -> Data {
        var img = [UInt8](repeating: 0, count: 128 * 512)
        func put16(_ o: Int, _ v: Int) { img[o] = UInt8(v & 0xFF); img[o + 1] = UInt8((v >> 8) & 0xFF) }
        func put32(_ o: Int, _ v: Int) { put16(o, v & 0xFFFF); put16(o + 2, v >> 16) }
        // Boot sector / BPB: 1 reserved sector, 2 FATs of 1 sector, 32 root entries (2 sectors), data at sector 5
        img.replaceSubrange(0..<11, with: [0xEB, 0x3C, 0x90] + Array("MSDOS5.0".utf8))
        put16(11, 512); img[13] = 1; put16(14, 1); img[16] = 2; put16(17, 32); put16(19, 128); img[21] = 0xF8
        put16(22, 1); put16(24, 32); put16(26, 2); img[38] = 0x29
        img.replaceSubrange(43..<62, with: Array("EFIIMG     FAT12   ".utf8))
        img[510] = 0x55; img[511] = 0xAA
        // FAT12: clusters 2…6 are single-cluster chains
        for fat in [512, 1024] {
            let e: [Int] = [0xFF8, 0xFFF, 0xFFF, 0xFFF, 0xFFF, 0xFFF, 0xFFF]
            for (n, v) in e.enumerated() {
                let o = fat + n * 3 / 2
                if n % 2 == 0 { img[o] = UInt8(v & 0xFF); img[o + 1] = (img[o + 1] & 0xF0) | UInt8(v >> 8) }
                else { img[o] = (img[o] & 0x0F) | UInt8((v & 0x0F) << 4); img[o + 1] = UInt8(v >> 4) }
            }
        }
        func shortEntry(_ name83: String, attr: UInt8, cluster: Int, size: Int) -> [UInt8] {
            var e = [UInt8](repeating: 0, count: 32)
            e.replaceSubrange(0..<11, with: Array(name83.utf8))
            e[11] = attr
            e[26] = UInt8(cluster & 0xFF); e[27] = UInt8(cluster >> 8)
            for i in 0..<4 { e[28 + i] = UInt8((size >> (8 * i)) & 0xFF) }
            return e
        }
        func lfnEntries(_ name: String, short: String) -> [UInt8] {
            var sum: UInt8 = 0
            for b in short.utf8 { sum = ((sum & 1) << 7) &+ (sum >> 1) &+ b }
            var u = Array(name.utf16) + [0]
            while u.count % 13 != 0 { u.append(0xFFFF) }
            let n = u.count / 13
            var out: [UInt8] = []
            for k in stride(from: n, through: 1, by: -1) {
                var e = [UInt8](repeating: 0, count: 32)
                e[0] = UInt8(k) | (k == n ? 0x40 : 0)
                e[11] = 0x0F; e[13] = sum
                let c = Array(u[((k - 1) * 13)..<(k * 13)])
                let offs = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
                for (j, o) in offs.enumerated() { e[o] = UInt8(c[j] & 0xFF); e[o + 1] = UInt8(c[j] >> 8) }
                out += e
            }
            return out
        }
        let dot = 0x2E
        func dotEntries(_ me: Int, _ parent: Int) -> [UInt8] {
            var a = shortEntry(".          ", attr: 0x10, cluster: me, size: 0)
            var b = shortEntry("..         ", attr: 0x10, cluster: parent, size: 0)
            a[0] = UInt8(dot); b[0] = UInt8(dot); b[1] = UInt8(dot)
            return a + b
        }
        let payload = Array("evil".utf8)
        // Root directory (sectors 3-4)
        var root = shortEntry("EFI        ", attr: 0x10, cluster: 2, size: 0)
        for (i, name) in lfn.enumerated() {
            let short = "EVIL\(i)   TXT"
            root += lfnEntries(name, short: short) + shortEntry(short, attr: 0x20, cluster: 5, size: payload.count)
        }
        root += shortEntry("LOOP       ", attr: 0x10, cluster: 0, size: 0)
        precondition(root.count <= 2 * 512)
        img.replaceSubrange(3 * 512..<(3 * 512 + root.count), with: root)
        // Cluster n is sector 5 + (n - 2)
        func cluster(_ n: Int, _ bytes: [UInt8]) { img.replaceSubrange((3 + n) * 512..<((3 + n) * 512 + bytes.count), with: bytes) }
        cluster(2, dotEntries(2, 0) + shortEntry("BOOT       ", attr: 0x10, cluster: 3, size: 0))
        cluster(3, dotEntries(3, 2) + shortEntry("BOOTX64 EFI", attr: 0x20, cluster: 4, size: 16)
                + shortEntry("SELF       ", attr: 0x10, cluster: 3, size: 0)
                + shortEntry("UP         ", attr: 0x10, cluster: 2, size: 0))
        cluster(4, Array("MZ-efi-loader-xx".utf8))
        cluster(5, payload)
        return Data(img)
    }

    /// A stored (uncompressed) zip with the given entries, in order.
    static func zip(_ entries: [(name: String, data: Data)]) -> Data {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
            table[i] = c
        }
        func crc(_ d: Data) -> UInt32 { ~d.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) } }
        var out = Data(), central = Data()
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func le32(_ v: UInt32) -> Data { le16(Int(v & 0xFFFF)) + le16(Int(v >> 16)) }
        for e in entries {
            // Method 8 with one stored deflate block (Bled counts the bytes it inflates, not the stored ones)
            let deflated = Data([0x01]) + le16(e.data.count) + le16(~e.data.count & 0xFFFF) + e.data
            let name = Data(e.name.utf8), c = crc(e.data), off = UInt32(out.count)
            // (one part per statement: Swift 6.1 cannot type-check the whole chain in reasonable time)
            var common = le16(20)
            for v in [0, 8, 0, 0x21] { common += le16(v) }
            common += le32(c)
            common += le32(UInt32(deflated.count))
            common += le32(UInt32(e.data.count))
            common += le16(name.count)
            common += le16(0)
            out += le32(0x04034B50); out += common; out += name; out += deflated
            central += le32(0x02014B50); central += le16(20); central += common
            for _ in 0..<3 { central += le16(0) }
            central += le32(0); central += le32(off); central += name
        }
        let cdOffset = UInt32(out.count)
        out += central
        out += le32(0x06054B50); out += le16(0); out += le16(0)
        out += le16(entries.count); out += le16(entries.count)
        out += le32(UInt32(central.count)); out += le32(cdOffset); out += le16(0)
        return out
    }
}

/// An extraction target that joins paths naively (no checks of its own), inside a deep jail directory.
final class JailTarget: ISOExtractTarget {
    let jail: URL, root: URL
    var displayRoot: String { "/Volumes/T" }

    init(_ tag: String) throws {
        jail = try Fixture.scratch()
        root = (0..<8).reduce(jail) { u, i in u.appendingPathComponent("d\(i)") }.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { Fixture.remove(jail) }

    func p(_ rel: String) -> String { root.path + "/" + rel }
    func makeDirectory(_ rel: String) throws { try FileManager.default.createDirectory(atPath: p(rel), withIntermediateDirectories: false) }
    final class Sink: ISOFileSink {
        let h: FileHandle
        init(_ h: FileHandle) { self.h = h }
        func write(_ data: UnsafeRawBufferPointer) throws { try h.write(contentsOf: Data(data)) }
        func close() throws { try h.close() }
    }
    func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink {
        guard FileManager.default.createFile(atPath: p(rel), contents: nil),
              let h = FileHandle(forWritingAtPath: p(rel)) else { throw ISOTargetError("create \(rel)") }
        return Sink(h)
    }
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {}
    func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: p(rel)) }
    func remove(_ rel: String) throws { try FileManager.default.removeItem(atPath: p(rel)) }
    func rename(_ from: String, _ to: String) throws { try FileManager.default.moveItem(atPath: p(from), toPath: p(to)) }
    func readFile(_ rel: String) throws -> Data? { FileManager.default.contents(atPath: p(rel)) }
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws { throw ISOTargetError("no symlinks") }

    /// Every file below the jail, relative to it
    func allFiles() -> [String] {
        var out: [String] = []
        let en = FileManager.default.enumerator(atPath: jail.path)
        while let f = en?.nextObject() as? String {
            var d: ObjCBool = false
            if FileManager.default.fileExists(atPath: jail.path + "/" + f, isDirectory: &d), !d.boolValue { out.append(f) }
        }
        return out
    }

    /// Nothing outside the mount point: no file in the jail but below "…/mount/", and none of `names` in any
    /// directory above the mount point, up to "/".
    func expectContained(_ names: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        let prefix = String(root.path.dropFirst(jail.path.count + 1)) + "/"
        for f in allFiles() { #expect(f.hasPrefix(prefix), "escaped: \(f)", sourceLocation: sourceLocation) }
        var dir = root.deletingLastPathComponent()
        while dir.path != "/" {
            for n in names {
                #expect(!FileManager.default.fileExists(atPath: dir.path + "/" + n), "escaped to \(dir.path)/\(n)",
                        sourceLocation: sourceLocation)
            }
            dir = dir.deletingLastPathComponent()
        }
    }
}

@Suite(.serialized) struct UntrustedImageTests {
    // Windows' normalisation of "D:\" + path (GetFullPathName()), which is what Rufus' names end up as
    @Test func windowsPath() {
        #expect(RufusISO.windowsPath("dir/file") == "dir/file")
        #expect(RufusISO.windowsPath("../../etc/passwd") == "etc/passwd")
        #expect(RufusISO.windowsPath("a/b/../../../c") == "c")
        #expect(RufusISO.windowsPath("a\\..\\..\\b\\c") == "b/c")
        #expect(RufusISO.windowsPath("/abs/./x//y") == "abs/x/y")
        #expect(RufusISO.windowsPath("..") == "")
        #expect(RufusISO.windowsPath("a/...") == "a/...")
        #expect(RufusISO.windowsPath("[BOOT]/1-Boot-NoEmul.img") == "[BOOT]/1-Boot-NoEmul.img")
    }

    @Test func volumePathGuard() throws {
        #expect(try VolumePath.checked("sources/boot.wim") == "sources/boot.wim")
        #expect(try VolumePath.checked("", root: true) == "")
        for bad in ["/etc/passwd", "../x", "a/../../x", "a/..", "..", "a\0b", ""] {
            #expect(throws: ISOTargetError.self) { try VolumePath.checked(bad) }
        }
        // '\' is an ordinary character on the volume, "..." an ordinary name
        #expect(try VolumePath.checked("a\\..\\b") == "a\\..\\b")
        #expect(try VolumePath.checked("a/...") == "a/...")
        // What CreateFile() refuses with ERROR_INVALID_NAME, in any component; ext volumes take them
        for bad in ["a\"b", "d\"x/f", "a/b\u{1F}", "a\tb", "q?", "s*", "c:o", "l<g", "g>", "p|"] {
            #expect(throws: InvalidWin32Name.self) { try VolumePath.checked(bad) }
            #expect(try VolumePath.checked(bad, win32: false) == bad)
        }
        #expect(try VolumePath.checked("caf\u{E9} \u{7F}#%&'()+,;=@[]^`{}~") != "")
        // UTF-16 units, not Characters: a combining mark after '/' or '*' hides neither
        #expect(VolumePath.split("a/\u{301}b") == ["a", "\u{301}b"])
        #expect(throws: ISOTargetError.self) { try VolumePath.checked("a/../\u{301}b") }
        #expect(throws: InvalidWin32Name.self) { try VolumePath.checked("a*\u{301}") }
    }

    @Test func nameHandlingWorksOnUTF16Units() {
        #expect(RufusISO.windowsPath("a/../\u{301}b") == "\u{301}b")
        #expect(RufusISO.windowsPath("x/\u{301}/..") == "x")
        #expect(RufusISO.sanitizeFilename("f*\u{301}?.txt") == ("f_\u{301}_.txt", false))
        #expect(RufusISO.sanitizeFilename("caf\u{E9}") == ("caf\u{E9}", true))
        // Canonically equivalent names are different keys
        let nfc = VolumeNameKey(units: FATNames.upcase("caf\u{E9}")), nfd = VolumeNameKey(units: FATNames.upcase("cafe\u{301}"))
        #expect(nfc != nfd)
        #expect(Set([nfc, nfd]).count == 2)
        let dir = VolumeNameKey.root.appending(FATNames.upcase("Dir"))
        #expect(dir.covers(dir.appending([0x41])) && dir.covers(dir) && !dir.covers(VolumeNameKey(units: FATNames.upcase("DIRX"))))
        #expect(dir.moving(dir.appending([0x41]), to: VolumeNameKey(units: [0x42])).description == "B/A")
    }

    /// Scans, then extracts (even when the scan failed, which Rufus would not do, to try the extraction itself).
    func extract(_ iso: String, into t: JailTarget, joliet: Bool = true, rockRidge: Bool = true,
                 scanOK: Bool = true) throws -> (Bool, [String]) {
        var lines: [String] = []
        let s = RufusISO(imagePath: iso)
        s.enableJoliet = joliet
        s.enableRockRidge = rockRidge
        #expect(s.scan() == scanOK)
        let x = RufusISO(imagePath: iso, report: s.report)
        x.enableJoliet = joliet
        x.enableRockRidge = rockRidge
        x.restoreScanState(totalBlocks: max(s.totalBlocks, 1), extraBlocks: s.extraBlocks)
        x.log = { lines.append($0) }
        let ok = try x.extract(to: t, options: ISOExtractOptions())
        return (ok, lines)
    }

    func craftedTree(_ names: [(name: String, expected: String)]) -> ([String: Data], [(String, String)]) {
        var files: [String: Data] = ["readme.txt": Data("ok".utf8)]
        var pairs: [(String, String)] = []
        for (i, n) in names.enumerated() {
            let ph = Crafted.placeholder(i, n.name.utf8.count)
            files[ph] = Data("evil".utf8)
            pairs.append((ph, n.name))
        }
        return (files, pairs)
    }

    @Test(.enabled(if: Fixture.mkisofs != nil)) func rockRidgeNames() throws {
        let names = Crafted.names("rr_")
        let (files, pairs) = craftedTree(names)
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.mkiso("rr-evil", files, label: "RR_EVIL", extra: ["-R"], in: dir)
        try Crafted.patch(iso, pairs)
        let t = try JailTarget("rr")
        let (ok, _) = try extract(iso, into: t, joliet: false)
        #expect(ok)
        for n in names { #expect(t.exists(n.expected), "\(n.expected)") }
        #expect(t.exists("readme.txt"))
        t.expectContained(names.map(\.expected))
    }

    // A Rock Ridge directory whose name goes up: libcdio cannot address it, the extraction fails, nothing escapes
    @Test(.enabled(if: Fixture.mkisofs != nil)) func rockRidgeDirectoryName() throws {
        let evil = String(repeating: "../", count: 12) + "rrdir"
        let ph = Crafted.placeholder(0, evil.utf8.count)
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.mkiso("rr-evil-dir", [ph + "/inner.txt": Data("evil".utf8), "a.txt": Data()],
                                    label: "RR_EVIL", extra: ["-R"], in: dir)
        try Crafted.patch(iso, [(ph, evil)])
        let t = try JailTarget("rrdir")
        let (ok, lines) = try extract(iso, into: t, joliet: false, scanOK: false)
        #expect(!ok && lines.contains { $0.hasPrefix("Could not access directory") })
        #expect(t.exists("rrdir"))
        t.expectContained(["rrdir", "inner.txt"])
    }

    @Test func jolietNames() throws {
        let names = Crafted.names("jo_")
        let (files, pairs) = craftedTree(names)
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.makehybrid("joliet-evil", files, label: "JO_EVIL", udf: false, in: dir)
        try Crafted.patch(iso, pairs)
        let t = try JailTarget("joliet")
        let (ok, _) = try extract(iso, into: t)
        #expect(ok)
        for n in names { #expect(t.exists(n.expected), "\(n.expected)") }
        t.expectContained(names.map(\.expected))
    }

    @Test func udfNames() throws {
        let names = Crafted.names("udf_")
        let (files, pairs) = craftedTree(names)
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.makehybrid("udf-evil", files, label: "UDF_EVIL", udf: true, in: dir)
        try Crafted.patch(iso, pairs)
        let t = try JailTarget("udf")
        let (ok, lines) = try extract(iso, into: t)
        #expect(ok)
        #expect(lines.contains("Image is a UDF image"))
        for n in names { #expect(t.exists(n.expected), "\(n.expected)") }
        t.expectContained(names.map(\.expected))
    }

    /// iso.c skips a root autorun.inf it cannot create only for ERROR_ACCESS_DENIED and ERROR_INVALID_HANDLE (an
    /// antivirus blocking it, here EACCES/EPERM/EBADF); any other failure ends the extraction as for every file.
    @Test(.enabled(if: Fixture.mkisofs != nil), arguments: [false, true]) func autorunSkippedOnlyWhenDenied(udf: Bool) throws {
        final class Refusing: ISOExtractTarget {
            let t: JailTarget, error: Error
            init(_ t: JailTarget, _ error: Error) { self.t = t; self.error = error }
            var displayRoot: String { t.displayRoot }
            func makeDirectory(_ rel: String) throws { try t.makeDirectory(rel) }
            func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink {
                if rel == "autorun.inf" { throw error }
                return try t.createFile(rel, size: size)
            }
            func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {}
            func exists(_ rel: String) -> Bool { t.exists(rel) }
            func remove(_ rel: String) throws { try t.remove(rel) }
            func rename(_ from: String, _ to: String) throws { try t.rename(from, to) }
            func readFile(_ rel: String) throws -> Data? { try t.readFile(rel) }
            func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {}
        }
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        // "zz.txt" sorts after autorun.inf, so it is only there if the extraction went on
        let files = ["autorun.inf": Data("[autorun]\r\n".utf8), "zz.txt": Data("after".utf8)]
        let iso = udf ? try Fixture.makehybrid("ar-udf", files, label: "AR", udf: true, in: dir)
                      : try Fixture.mkiso("ar-iso", files, label: "AR", in: dir)
        let s = RufusISO(imagePath: iso)
        #expect(s.scan())
        for (error, skipped) in [(POSIXError(.EACCES), true), (POSIXError(.EPERM), true), (POSIXError(.EBADF), true),
                                 (POSIXError(.ENOSPC), false), (ISOTargetError("File exists"), false)] as [(Error, Bool)] {
            let t = Refusing(try JailTarget("ar"), error)
            var lines: [String] = []
            let x = RufusISO(imagePath: iso, report: s.report)
            x.restoreScanState(totalBlocks: max(s.totalBlocks, 1), extraBlocks: s.extraBlocks)
            x.log = { lines.append($0) }
            let ok = (try? x.extract(to: t, options: ISOExtractOptions())) ?? false
            #expect(ok == skipped, "\(error)")
            #expect(lines.contains(RufusISO.stupidAntivirus) == skipped, "\(error)")
            #expect(t.exists("zz.txt") == skipped, "\(error)")
        }
    }

    /// iso.c allow_overwrite_path (Rufus 0e4ef1b, after 4.16): an image with a real "[BOOT]" directory lists its
    /// El-Torito boot image twice, as libcdio adds a virtual "[BOOT]" directory. The second "0-Boot-NoEmul.img"
    /// replaces the first instead of ending the extraction; Rufus leaves it as preallocated (zeros).
    @Test(.enabled(if: Fixture.mkisofs != nil)) func elToritoImageListedTwice() throws {
        #expect(RufusISO.allowsOverwrite("/[BOOT]/0-Boot-NoEmul.img") && RufusISO.allowsOverwrite("/[boot]/0-boot-noemul.img"))
        #expect(!RufusISO.allowsOverwrite("/[BOOT]/1-Boot-NoEmul.img") && !RufusISO.allowsOverwrite("/x/[BOOT]/0-Boot-NoEmul.img"))
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let boot = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })
        let files = ["boot.img": boot, "[BOOT]/readme.txt": Data("real directory".utf8), "zz.txt": Data("after".utf8)]
        let iso = try Fixture.mkiso("eltorito", files, label: "ELTORITO",
                                    extra: ["-R", "-J", "-b", "boot.img", "-no-emul-boot", "-c", "boot.cat"], in: dir)
        let t = try JailTarget("eltorito")
        let (ok, lines) = try extract(iso, into: t)
        #expect(ok, "\(lines)")
        #expect(!lines.contains { $0.contains("Unable to create file") })
        let img = try #require(try t.readFile("[BOOT]/0-Boot-NoEmul.img"))
        #expect(!img.isEmpty && img.allSatisfy { $0 == 0 })
        #expect(try t.readFile("zz.txt") == Data("after".utf8))
    }

    // DumpFatDir(): long file names from the efi.img, and directories that lead back to an ancestor
    @Test func efiImgNames() throws {
        let names = Crafted.names("fat_")
        let img = Crafted.efiImg(lfn: names.map(\.name))
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.makehybrid("efi-evil", ["EFI.IMG": img, "readme.txt": Data("ok".utf8)], label: "EFI_EVIL", udf: false, in: dir)
        let t = try JailTarget("efi")
        let (ok, lines) = try extract(iso, into: t)
        #expect(ok)
        for n in names { #expect(t.exists(n.expected), "\(n.expected)") }
        #expect(t.exists("EFI/BOOT/BOOTX64.EFI"))
        #expect(lines.contains { $0.contains("Directory 'LOOP'") && $0.contains("loops back") })
        #expect(lines.contains { $0.contains("Directory 'EFI/BOOT/SELF'") && $0.contains("loops back") })
        #expect(lines.contains { $0.contains("Directory 'EFI/BOOT/UP'") && $0.contains("loops back") })
        t.expectContained(names.map(\.expected))
    }

    // ExtractZip(): zip slip with "../", "..\" and absolute names; a symbolic link in the destination is not followed
    @Test func zipNames() throws {
        let names = Crafted.names("zip_")
        let jail = try JailTarget("zip")
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let zip = dir.appendingPathComponent("evil.zip")
        try Crafted.zip(names.map { ($0.name, Data("evil".utf8)) } + [("ok/file.txt", Data("ok".utf8))]).write(to: zip)
        var switched: [String] = []
        let n = Bled.uncompressZip(zip.path, toDirectory: jail.root.path, progress: { _ in }, isCancelled: { false },
                                   log: { _ in }, switchFile: { p, _ in switched.append(p) })
        #expect(n > 0)
        #expect(switched == (names.map(\.expected) + ["ok/file.txt"]).map { jail.root.path + "/" + $0 })
        for f in names.map(\.expected) + ["ok/file.txt"] { #expect(jail.exists(f), "\(f)") }
        jail.expectContained(names.map(\.expected))

        // A symbolic link below the destination that points out of it
        let outside = jail.jail.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: jail.root.path + "/link", withDestinationPath: outside.path)
        try Crafted.zip([("link/zip_link", Data("evil".utf8))]).write(to: zip)
        let m = Bled.uncompressZip(zip.path, toDirectory: jail.root.path, progress: { _ in }, isCancelled: { false },
                                   log: { _ in }, switchFile: { _, _ in })
        #expect(m <= 0)
        #expect(!FileManager.default.fileExists(atPath: outside.path + "/zip_link"))
    }

    // ExtractZip() in the helper: each file staged under its position in the archive, so that names APFS treats as
    // one (the same name in NFC and in NFD, which NTFS keeps apart) stay two files with their own content
    @Test func zipStagedNames() throws {
        let nfc = "caf\u{E9}.txt", nfd = "cafe\u{301}.txt"
        #expect(Array(nfc.utf16) != Array(nfd.utf16) && nfc == nfd)   // Swift's == is canonical equivalence
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let zip = dir.appendingPathComponent("names.zip")
        try Crafted.zip([(nfc, Data("nfc".utf8)), (nfd, Data("nfd".utf8)), ("../up/x.txt", Data("x".utf8)),
                         (nfc, Data("nfc again".utf8))]).write(to: zip)
        let stage = dir.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        var files: [(rel: [UInt16], size: UInt64, staged: String)] = []
        var contents: [Data] = []
        let n = Bled.uncompressZipStaged(zip.path, toDirectory: stage.path, progress: { _ in }, isCancelled: { false },
                                         log: { _ in }, fileStarted: { rel, size, staged in
            if let last = files.last { contents.append((try? Data(contentsOf: URL(fileURLWithPath: last.staged))) ?? Data()) }
            files.append((Array(rel.utf16), size, staged))
        })
        #expect(n > 0)
        if let last = files.last { contents.append((try? Data(contentsOf: URL(fileURLWithPath: last.staged))) ?? Data()) }
        #expect(files.map(\.rel) == [Array(nfc.utf16), Array(nfd.utf16), Array("up/x.txt".utf16), Array(nfc.utf16)])
        #expect(files.map(\.staged) == (0..<4).map { stage.path + "/\($0)" })
        #expect(contents == ["nfc", "nfd", "x", "nfc again"].map { Data($0.utf8) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).sorted() == ["0", "1", "2", "3"])
        // Without staging Bled is unchanged (zipNames)
        let plain = dir.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(Bled.uncompressZip(zip.path, toDirectory: plain.path, progress: { _ in }, isCancelled: { false },
                                   log: { _ in }, switchFile: { _, _ in }) > 0)
        #expect(FileManager.default.fileExists(atPath: plain.path + "/up/x.txt"))
    }

    // The central directory the helper checks the free space against
    @Test func zipDirectory() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let zip = dir.appendingPathComponent("d.zip")
        try Crafted.zip([("a", Data(count: 10)), ("b/c", Data(count: 300)), ("d", Data())]).write(to: zip)
        let fd = open(zip.path, O_RDONLY)
        defer { close(fd) }
        #expect(ZipDirectory.read(fd: fd) == ZipDirectory(entries: 3, totalSize: 310, largestFile: 300))
        // A real archive (Info-ZIP), with an archive comment
        let src = try Fixture.tree("zsrc", ["x/y.bin": Data(count: 70_000), "z.txt": Data("zz".utf8)], in: dir)
        let real = dir.appendingPathComponent("real.zip").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.currentDirectoryURL = src
        p.arguments = ["-q", "-r", "-z", real, "."]
        let comment = Pipe()
        p.standardInput = comment
        try p.run()
        comment.fileHandleForWriting.write(Data("a comment\n".utf8))
        try comment.fileHandleForWriting.close()
        p.waitUntilExit()
        let rfd = open(real, O_RDONLY)
        defer { close(rfd) }
        let r = try #require(ZipDirectory.read(fd: rfd))
        #expect(r.totalSize == 70_002 && r.largestFile == 70_000)
        // Not a zip, a truncated one, a directory that claims more than it holds
        let bad = dir.appendingPathComponent("bad.zip")
        try Data(count: 100).write(to: bad)
        let bfd = open(bad.path, O_RDONLY)
        defer { close(bfd) }
        #expect(ZipDirectory.read(fd: bfd) == nil)
        var d = try Data(contentsOf: zip)
        d[d.count - 9] = 0xFF   // the central directory size, past the end of the file
        try d.write(to: bad)
        #expect(ZipDirectory.read(fd: bfd) == nil)
    }
}
