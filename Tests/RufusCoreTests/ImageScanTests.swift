import Foundation
import Testing
@testable import RufusCore

// Tests for the parser.c helpers, the iso.c scan port, ImageScanThread and the Secure Boot analysis.
// Expected values are derived from the Rufus 4.16 sources (line numbers cited).

enum Fixture {
    /// A new scratch directory for one test; the test removes it with `defer { Fixture.remove(dir) }`.
    static func scratch() throws -> URL {
        let u = FileManager.default.temporaryDirectory
            .appendingPathComponent("macrufus-image-tests-\(getpid())-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func remove(_ dir: URL) { try? FileManager.default.removeItem(at: dir) }
    /// MACRUFUS_TEST_ISOS: a directory with the real images RealISOTests expects (see docs/TESTING.md)
    static let isoDir = ProcessInfo.processInfo.environment["MACRUFUS_TEST_ISOS"] ?? "/nonexistent"
    static let win11 = isoDir + "/win11.iso"
    static var mkisofs: String? { FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/mkisofs") ? "/opt/homebrew/bin/mkisofs" : nil }
    static func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

    static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ISOTargetError("\(tool) failed: \(p.terminationStatus)") }
    }

    /// Writes `files` (path → content) under a new directory and returns it
    static func tree(_ name: String, _ files: [String: Data], in dir: URL) throws -> URL {
        let root = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: root)
        for (p, d) in files {
            let u = root.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try d.write(to: u)
        }
        return root
    }

    static func padded(_ s: [UInt8], to n: Int, at offset: Int = 64) -> Data {
        var d = [UInt8](repeating: 0, count: n)
        d.replaceSubrange(offset..<(offset + s.count), with: s)
        return Data(d)
    }

    /// A fake isolinux.bin carrying a version banner (GetSyslinuxVersion() scans from offset 64)
    static func isolinuxBin(_ banner: String) -> Data { padded(Array(banner.utf8) + [0], to: 4096, at: 512) }

    /// A GRUB module/EFI carrying "GRUB  version %s\0<version>\0" and fshelp-tagged filesystem names
    static func grubBinary(_ version: String, fs: [String] = []) -> Data {
        var b = Array("GRUB  version %s".utf8) + [0] + Array(version.utf8) + [0]
        for f in fs { b += Array("fshelp".utf8) + [0] + Array(f.utf8) + [0] }
        return padded(b, to: 8192, at: 1024)
    }

    /// A minimal WIM: 208-byte header + UTF-16LE XML (what wimlib_get_wim_info/get_xml_data read)
    static func wim(xml: String, version: UInt32 = 0x10D00, images: UInt32 = 1) -> Data {
        var h = [UInt8](repeating: 0, count: 208)
        func put32(_ o: Int, _ v: UInt32) { for i in 0..<4 { h[o + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) } }
        h.replaceSubrange(0..<8, with: Array("MSWIM".utf8) + [0, 0, 0])
        put32(8, 208); put32(12, version); put32(44, images)
        let x: [UInt8] = [0xFF, 0xFE] + xml.utf16.flatMap { u -> [UInt8] in [UInt8(u & 0xFF), UInt8(u >> 8)] }
        put32(72, UInt32(x.count)); put32(80, 208); put32(88, UInt32(x.count))
        return Data(h + x)
    }

    static func mkiso(_ name: String, _ files: [String: Data], label: String, extra: [String] = ["-R", "-J"],
                      in dir: URL) throws -> String {
        let root = try tree(name, files, in: dir)
        let out = dir.appendingPathComponent(name + ".iso").path
        try? FileManager.default.removeItem(atPath: out)
        try run(mkisofs!, ["-quiet", "-V", label, "-o", out] + extra + [root.path])
        return out
    }

    static func makehybrid(_ name: String, _ files: [String: Data], label: String, udf: Bool, in dir: URL) throws -> String {
        let root = try tree(name, files, in: dir)
        let out = dir.appendingPathComponent(name + ".iso").path
        try? FileManager.default.removeItem(atPath: out)
        var a = ["makehybrid", "-quiet", "-o", out, root.path, "-default-volume-name", label]
        a += udf ? ["-udf", "-udf-volume-name", label] : ["-iso", "-joliet"]
        try run("/usr/bin/hdiutil", a)
        return out
    }
}

@Suite struct RufusParserTests {
    // parser.c GetSyslinuxVersion(): "ISOLINUX 6.04 6.04-pre1" -> 6.04, ext "/pre1" (the duplicated version
    // prefix is skipped, '-' becomes the separator) - this is how Rufus' embedded ldlinux_v6.sys reads.
    @Test func syslinuxVersions() {
        let v6 = RufusParser.syslinuxVersion(Fixture.isolinuxBin("ISOLINUX 6.04 6.04-pre1  "))
        #expect(v6.0 == 0x0604 && v6.1 == "/pre1")
        let v4 = RufusParser.syslinuxVersion(Fixture.isolinuxBin("ISOLINUX 4.07 2013-07-25"))
        #expect(v4.0 == 0x0407 && v4.1 == "/2013-07-25")
        // SYSLINUX banner, ext with an unauthorized character (replaced with '_' after the first char)
        let s = RufusParser.syslinuxVersion(Fixture.isolinuxBin("SYSLINUX 3.86 a:b"))
        #expect(s.0 == 0x0356 && s.1 == "/a_b")
        // Too small or no banner
        #expect(RufusParser.syslinuxVersion(Data(count: 100)).0 == 0)
        #expect(RufusParser.syslinuxVersion(Fixture.isolinuxBin("EXTLINUX 4.07 x")).0 == 0)
    }

    // parser.c replace_in_token_data(): token must start the line (after spaces), the replacement is made
    // in the data part, the file is rewritten (CRLF stripped with dos2unix).
    @Test func replaceInTokenData() {
        let cfg = Data("label x\r\n  append root=live:CDLABEL=OLD quiet\r\n  kernel /OLD\r\n".utf8)
        let r = RufusParser.replaceInTokenData(cfg, token: "append", src: "OLD", rep: "NEW", dos2unix: true)
        #expect(r.map { String(decoding: $0, as: UTF8.self) } == "label x\n  append root=live:CDLABEL=NEW quiet\n  kernel /OLD\n")
        #expect(RufusParser.replaceInTokenData(cfg, token: "linux", src: "OLD", rep: "NEW", dos2unix: true) == nil)
        // Without dos2unix the CRT text mode writes CRLF
        let k = RufusParser.replaceInTokenData(cfg, token: "kernel", src: "/OLD", rep: "/NEW", dos2unix: false)
        #expect(k.map { String(decoding: $0, as: UTF8.self) } == "label x\r\n  append root=live:CDLABEL=OLD quiet\r\n  kernel /NEW\r\n")
    }

    // What replace_in_token_data() writes into "<file>~" (text mode: every LF as CR LF, replaced or not) and copies
    // back; nothing when it returns before opening it.
    @Test func replaceInTokenDataFiles() throws {
        let cfg = Data("label x\r\n  append root=live:CDLABEL=OLD quiet\n".utf8)
        let a = try #require(RufusParser.replaceInTokenDataFiles(cfg, token: "append", src: "OLD", rep: "NEW", dos2unix: true))
        #expect(String(decoding: a.temp, as: UTF8.self) == "label x\r\n  append root=live:CDLABEL=NEW quiet\r\n")
        #expect(a.result.map { String(decoding: $0, as: UTF8.self) } == "label x\n  append root=live:CDLABEL=NEW quiet\n")
        let b = try #require(RufusParser.replaceInTokenDataFiles(cfg, token: "linux", src: "OLD", rep: "NEW", dos2unix: true))
        #expect(String(decoding: b.temp, as: UTF8.self) == "label x\r\n  append root=live:CDLABEL=OLD quiet\r\n")
        #expect(b.result == nil)
        #expect(RufusParser.replaceInTokenDataFiles(cfg, token: "append", src: "OLD", rep: "OLD", dos2unix: true) == nil)
        #expect(RufusParser.replaceInTokenDataFiles(Data("x".utf8), token: "append", src: "OLD", rep: "NEW", dos2unix: true) == nil)
        // strcmp(): canonically equivalent labels are still different bytes
        #expect(RufusParser.replaceInTokenDataFiles(cfg, token: "append", src: "caf\u{E9}", rep: "cafe\u{301}", dos2unix: true) != nil)
        // UTF-16: BOM kept, units whose low byte is 0x0D dropped
        var u16 = Data([0xFF, 0xFE])
        for c in "append OLD\r\n".utf16 { u16 += [UInt8(c & 0xFF), UInt8(c >> 8)] }
        let c = try #require(RufusParser.replaceInTokenDataFiles(u16, token: "append", src: "OLD", rep: "NEW", dos2unix: true))
        var want = Data([0xFF, 0xFE])
        for ch in "append NEW\n".utf16 { want += [UInt8(ch & 0xFF), UInt8(ch >> 8)] }
        #expect(c.result == want)
        #expect(c.temp.count == want.count + 2)
    }

    /// fix_config() replays replace_in_token_data()'s file operations on the target, once per call that opens the
    /// output: "<file>~" created, written in 4 KB calls and closed, the file overwritten when a line matched, then
    /// "<file>~" deleted.
    @Test func fixConfigReplaysTheFileOperations() throws {
        final class Recorder: ISOExtractTarget {
            var files: [String: Data] = [:]
            var ops: [String] = []
            final class Sink: ISOFileSink {
                let r: Recorder, rel: String
                init(_ r: Recorder, _ rel: String) { self.r = r; self.rel = rel }
                func write(_ data: UnsafeRawBufferPointer) throws { r.ops.append("W \(rel) \(data.count)"); r.files[rel, default: Data()].append(contentsOf: data) }
                func close() throws { r.ops.append("C \(rel)") }
            }
            var displayRoot: String { "/T" }
            func makeDirectory(_ rel: String) throws {}
            func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink { ops.append("F \(rel) \(size)"); files[rel] = Data(); return Sink(self, rel) }
            func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {}
            func exists(_ rel: String) -> Bool { files[rel] != nil }
            func remove(_ rel: String) throws { ops.append("X \(rel)"); files[rel] = nil }
            func rename(_ from: String, _ to: String) throws {}
            func readFile(_ rel: String) throws -> Data? { files[rel] }
            func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {}
        }
        let t = Recorder()
        let body = "default x\nlabel x\n  append root=live:CDLABEL=ISO quiet " + String(repeating: "y", count: 5000) + "\n"
        t.files["boot/isolinux/isolinux.cfg"] = Data(body.utf8)
        var report = ImgReport()
        report.label = "ISO"
        report.usbLabel = "USB"
        let s = RufusISO(imagePath: "/x.iso", report: report)
        s.target = t
        var p = RufusISO.Props()
        p.isCfg = true
        try s.fixConfig("boot/isolinux/isolinux.cfg", "/boot/isolinux", "isolinux.cfg", p)
        let f = "boot/isolinux/isolinux.cfg", tmp = f + "~"
        let n = body.utf8.count + 3   // + a CR before each LF
        var want: [String] = []
        for tok in ["options", "append", "linux", "linuxefi", "$linux", "search", "for"] {
            want += ["F \(tmp) 0", "W \(tmp) 4096", "W \(tmp) \(n - 4096)", "C \(tmp)"]
            if tok == "append" { want += ["F \(f) 0", "W \(f) 4096", "W \(f) \(n - 3 - 4096)", "C \(f)"] }
            want.append("X \(tmp)")
        }
        #expect(t.ops == want)
        #expect(String(decoding: t.files[f]!, as: UTF8.self) == body.replacingOccurrences(of: "=ISO", with: "=USB"))
        #expect(s.modifiedFiles == ["/" + f])
        // Same labels: replace_in_token_data() returns before opening anything
        t.ops = []
        report.usbLabel = "ISO"
        let s2 = RufusISO(imagePath: "/x.iso", report: report)
        s2.target = t
        try s2.fixConfig(f, "/boot/isolinux", "isolinux.cfg", p)
        #expect(t.ops.isEmpty)
    }

    // parser.c insert_section_data(): inserts after the "[section]" line
    @Test func insertSection() {
        let sif = Data("[SetupData]\nA=1\n[Other]\n".utf8)
        let r = RufusParser.insertSectionData(sif, section: "[SetupData]", insert: "B=2", dos2unix: true)
        #expect(r.map { String(decoding: $0, as: UTF8.self) } == "[SetupData]\nB=2\nA=1\n[Other]\n")
    }

    // parser.c get_token_data_buffer(): the buffer must end with a NUL byte
    @Test func tokenDataBuffer() {
        let b = Data("[SetupData]\r\nOsLoadOptions = \"/fastdetect /minint\"\r\n".utf8) + Data([0])
        #expect(RufusParser.getTokenDataBuffer("OsLoadOptions", 1, b) == "/fastdetect /minint")
        #expect(RufusParser.getTokenDataBuffer("OsLoadOptions", 1, Data("OsLoadOptions = x\n".utf8)) == nil)
    }

    // parser.c sanitize_label(): lowercase, unsupported chars -> '-', duplicate '-' removed, known suffixes dropped
    @Test func sanitizeLabel() {
        #expect(RufusParser.sanitizeLabel("2.12-9+deb13u4") == "2.12-9-deb13u4")
        #expect(RufusParser.sanitizeLabel("2.06-My  Label") == "2.06-my-label")
        #expect(RufusParser.sanitizeLabel("2.06-Ubuntu-22.04-amd64-Desktop") == "2.06-ubuntu-22.04")
    }

    @Test func truncation() {
        #expect(RufusParser.truncated("abcdef", size: 4) == "abc")
        #expect(RufusParser.truncated("ab", size: 4) == "ab")
    }
}

@Suite struct WimTests {
    static let xml = """
    <WIM><IMAGE INDEX="1"><NAME>Windows 11 Pro</NAME><DISPLAYNAME>Windows 11 Pro</DISPLAYNAME>\
    <WINDOWS><ARCH>9</ARCH><VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>26100</BUILD><SPBUILD>1742</SPBUILD></VERSION>\
    <LANGUAGES><LANGUAGE>hu-HU</LANGUAGE></LANGUAGES></WINDOWS></IMAGE>\
    <IMAGE INDEX="2"><NAME>Windows 7</NAME><WINDOWS><ARCH>0</ARCH><VERSION><MAJOR>6</MAJOR><MINOR>1</MINOR><BUILD>7601</BUILD></VERSION></WINDOWS></IMAGE></WIM>
    """

    @Test func headerAndXml() throws {
        let d = Fixture.wim(xml: Self.xml, images: 2)
        let r = WimReader.info(size: UInt64(d.count)) { o, n in d.subdata(in: Int(o)..<min(d.count, Int(o) + n)) }
        let w = try r.get()
        #expect(w.version == 0x10D00 && w.imageCount == 2)
        let x = try #require(WimXML(w.xml))
        #expect(x.images.count == 2)
        // wue.c PopulateWindowsVersionFromXml(): 10.0 with build > 20000 -> 11.0
        let v = x.windowsVersion(index: 0)
        #expect(v.major == 11 && v.minor == 0 && v.build == 26100 && v.revision == 1742)
        // 6.1 -> 7.0
        let v7 = x.windowsVersion(index: 1)
        #expect(v7.major == 7 && v7.minor == 0 && v7.build == 7601)
        #expect(WimXML.archName(x.images[0].arch) == "amd64")
    }

    @Test func badHeaders() {
        var d = Fixture.wim(xml: "<WIM/>")
        d[0] = 0x4E
        let r = WimReader.info(size: UInt64(d.count)) { o, n in d.subdata(in: Int(o)..<min(d.count, Int(o) + n)) }
        #expect((try? r.get()) == nil)
        let v = Fixture.wim(xml: "<WIM/>", version: 0x12345)
        let r2 = WimReader.info(size: UInt64(v.count)) { o, n in v.subdata(in: Int(o)..<min(v.count, Int(o) + n)) }
        if case .failure(let e) = r2 { #expect(e.code == 30) } else { Issue.record("expected failure") }
    }
}

@Suite struct SecureBootTests {
    @Test func thumbprintsAndSbat() {
        let t = SecureBootInfo.thumbprints(SecureBootInfo.dbSBActive)
        #expect(t.count == 4)
        #expect(t[0].prefix(2) == [0x58, 0x0a])
        // parser.c GetSbatEntries(): "sbat,1,2025051000" -> version 1, hex accepted
        let s = SecureBootInfo.sbatEntries(SecureBootInfo.dbSbatLevel)
        #expect(s.map(\.product) == ["sbat", "shim", "grub", "grub.proxmox", "BOOTMGRSECURITYVERSIONNUMBER"])
        #expect(s.map(\.version) == [1, 4, 5, 2, 0xB0000])
    }

    /// A PE32+ with one ".sbat" section holding `sbat`
    static func peWithSbat(_ sbat: String) -> [UInt8] {
        var pe = [UInt8](repeating: 0, count: 1024)
        func put(_ o: Int, _ v: UInt32, _ n: Int) { for i in 0..<n { pe[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
        pe[0] = 0x4D; pe[1] = 0x5A; put(0x3C, 0x80, 4)
        put(0x80, 0x4550, 4); put(0x84, 0x8664, 2); put(0x86, 1, 2)
        let sec = 0x80 + 264
        for (i, c) in ".sbat".utf8.enumerated() { pe[sec + i] = c }
        let body = Array(sbat.utf8)
        put(sec + 8, UInt32(body.count), 4); put(sec + 12, 0x1000, 4); put(sec + 16, UInt32(body.count), 4); put(sec + 20, 0x200, 4)
        pe.replaceSubrange(0x200..<(0x200 + body.count), with: body)
        return pe
    }

    // CheckForFidoThread() fetches rufus.ie's lists; IsRevokedBySbat() and IsSignedBySecureBootAuthority() use
    // them in place of the embedded ones; a list without an entry falls back to the embedded one
    @Test(.serialized) func remoteRevocationLists() throws {
        defer {
            SecureBootInfo.clearRemoteSbat()
            SecureBootInfo.setRemoteThumbprints(Data(SecureBootInfo.dbSBActive.utf8), revoked: false)
        }
        let pe = try #require(SecureBootInfo.PE(Self.peWithSbat("sbat,1,SBAT Version,sbat,1,https://example\ngrub,5,Free Software Foundation,grub,2.12,https://example\n")))
        var lines: [String] = []
        #expect(!SecureBootInfo.isRevokedBySbat(pe, log: { lines.append($0) }))
        // rufus.ie's sbat_level.txt, with a newer grub generation
        let remote = "# From https://github.com/rhboot/shim/blob/main/SbatLevel_Variable.txt\nsbat,1,2025051000\nshim,4\ngrub,6\n" +
            "grub.proxmox,2\n# comment\nBOOTMGRSECURITYVERSIONNUMBER,0xB0000\n"
        #expect(SecureBootInfo.setRemoteSbatLevel(Data(remote.utf8)) == 5)
        #expect(SecureBootInfo.isRevokedBySbat(pe, log: { lines.append($0) }))
        #expect(lines.last == "  SBAT version for 'grub' (5) is lower than the current minimum SBAT version (6)!")
        // No entry (GetSbatEntries() = NULL): the embedded list
        #expect(SecureBootInfo.setRemoteSbatLevel(Data("# nothing\n".utf8)) == 0)
        #expect(!SecureBootInfo.isRevokedBySbat(pe, log: { _ in }))
        SecureBootInfo.setRemoteSbatLevel(Data(remote.utf8))
        SecureBootInfo.clearRemoteSbat()
        #expect(!SecureBootInfo.isRevokedBySbat(pe, log: { _ in }))
        // strtoul() with a 32-bit unsigned long: a version that does not fit saturates (it used to crash)
        #expect(SecureBootInfo.strtoul32("4294967296", 10) == 0xFFFF_FFFF && SecureBootInfo.strtoul32("0x1FFFFFFFF", 16) == 0xFFFF_FFFF)
        #expect(SecureBootInfo.strtoul32("-1", 10) == 0xFFFF_FFFF && SecureBootInfo.strtoul32("-2", 10) == 0xFFFF_FFFE)
        #expect(SecureBootInfo.strtoul32("0xB0000", 16) == 0xB0000 && SecureBootInfo.strtoul32("5", 10) == 5)
        #expect(SecureBootInfo.setRemoteSbatLevel(Data("shim,4294967296\ngrub,-1\n".utf8)) == 2)
        SecureBootInfo.clearRemoteSbat()
        // IsRevokedBySbat() walks bytes: CRLF line ends, and USB debug lists every entry
        SecureBootInfo.setRemoteSbatLevel(Data(remote.utf8))
        let crlf = try #require(SecureBootInfo.PE(Self.peWithSbat("sbat,1,SBAT Version,sbat,1,https://example\r\ngrub,5,FSF,grub,2.12,https://example\r\n")))
        lines = []
        #expect(SecureBootInfo.isRevokedBySbat(crlf, usbDebug: true, log: { lines.append($0) }))
        #expect(lines.prefix(2) == ["  SBAT: sbat,1", "  SBAT: grub,5"])
        // A version is a uint32_t: -1 is not lower than any minimum
        let neg = try #require(SecureBootInfo.PE(Self.peWithSbat("grub,-1,FSF,grub,2.12,https://example\n")))
        #expect(!SecureBootInfo.isRevokedBySbat(neg, log: { _ in }))
        // A line with two fields is evaluated, and the line after it skipped
        let two = try #require(SecureBootInfo.PE(Self.peWithSbat("grub,1\nshim,1,x\n")))
        #expect(SecureBootInfo.isRevokedBySbat(two, log: { _ in }))
        SecureBootInfo.clearRemoteSbat()
        // Certificate thumbprints: the remote list replaces the embedded one, unless it has no entry
        // (GetThumbprintEntries() = NULL, parser.c:1727-1730)
        #expect(SecureBootInfo.setRemoteThumbprints(Data("580a6f4cc4e4b669b9ebdc1b2b3e087b80d0678d\n46def63b5ce61cf8ba0de2e6639c1019d0ed14f3\n".utf8),
                                                    revoked: false) == 2)
        #expect(SecureBootInfo.activeCerts.count == 2)
        #expect(SecureBootInfo.setRemoteThumbprints(Data("<html>".utf8), revoked: false) == 0)
        #expect(SecureBootInfo.activeCerts.count == 2)
        #expect(SecureBootInfo.setRemoteThumbprints(Data("580a6f4cc4e4b669b9ebdc1b2b3e087b80d0678d\n".utf8), revoked: true) == 1)
    }

    /// IsRevokedByCert() (hash.c:2343-2367): expert mode only; the issuer's thumbprint against sb_revoked_certs (the
    /// embedded db_sb_revoked_txt without a remote list); uuprintf() names it with USB debug on
    @Test func revokedByCertInExpertMode() throws {
        let pca2011 = SecureBootInfo.CertInfo(name: "Microsoft Windows Production PCA 2011",
                                              thumbprint: SecureBootInfo.thumbprints(SecureBootInfo.dbSBRevoked)[0], index: 2)
        let ca2023 = SecureBootInfo.CertInfo(name: "Windows UEFI CA 2023",
                                             thumbprint: SecureBootInfo.thumbprints(SecureBootInfo.dbSBActive)[2], index: 2)
        var lines: [String] = []
        #expect(!SecureBootInfo.isRevokedByCert(pca2011, expertMode: false, usbDebug: true, log: { lines.append($0) }))
        #expect(SecureBootInfo.isRevokedByCert(pca2011, expertMode: true, usbDebug: false, log: { lines.append($0) }))
        #expect(lines.isEmpty)
        #expect(SecureBootInfo.isRevokedByCert(pca2011, expertMode: true, usbDebug: true, log: { lines.append($0) }))
        #expect(lines == ["  Found 'Microsoft Windows Production PCA 2011' revoked certificate"])
        #expect(!SecureBootInfo.isRevokedByCert(ca2023, expertMode: true, usbDebug: true, log: { lines.append($0) }))
        #expect(SecureBootInfo.revocationType[4] == "Cert DBX")
    }

    @Test func dbxWalk() throws {
        // EFI_VARIABLE_AUTHENTICATION_2 (EFI_TIME + WIN_CERTIFICATE_UEFI_GUID of dwLength 24) + one SHA-256 list
        var d = [UInt8](repeating: 0, count: 16)
        d += [24, 0, 0, 0] + [0, 2, 0xF1, 0x0E] + [UInt8](repeating: 0, count: 16)
        let guid: [UInt8] = [0x26, 0x16, 0xc4, 0xc1, 0x4c, 0x50, 0x92, 0x40, 0xac, 0xa9, 0x41, 0xf9, 0x36, 0x93, 0x43, 0x28]
        let hash = [UInt8](repeating: 0xAB, count: 32)
        d += guid + [UInt8(28 + 48), 0, 0, 0] + [0, 0, 0, 0] + [48, 0, 0, 0]
        d += [UInt8](repeating: 0, count: 16) + hash
        #expect(SecureBootInfo.dbxContains(hash, d))
        #expect(!SecureBootInfo.dbxContains([UInt8](repeating: 1, count: 32), d))
    }

    @Test func peArch() {
        var pe = [UInt8](repeating: 0, count: 512)
        pe[0] = 0x4D; pe[1] = 0x5A; pe[0x3C] = 0x80
        pe[0x80] = 0x50; pe[0x81] = 0x45; pe[0x84] = 0x64; pe[0x85] = 0xAA
        #expect(RufusImageScan.peArch(Data(pe)) == 4)
        pe[0x84] = 0x64; pe[0x85] = 0x86
        #expect(RufusImageScan.peArch(Data(pe)) == 2)
    }
}

@Suite(.serialized) struct ISOScanTests {
    static let linuxFiles: [String: Data] = [
        "isolinux/isolinux.bin": Fixture.isolinuxBin("ISOLINUX 6.04 6.04-pre1"),
        "isolinux/isolinux.cfg": Data("default live\nlabel live\n  append root=live:CDLABEL=SYNTH_LIVE\n".utf8),
        "isolinux/ldlinux.c32": Data(count: 4096),
        "isolinux/vesamenu.c32": Data(count: 100_000),
        "EFI/BOOT/BOOTX64.EFI": Data(count: 4096),
        "EFI/BOOT/grubx64.efi": Fixture.grubBinary("2.12", fs: ["fat", "iso9660", "ntfs"]),
        "boot/grub/i386-pc/normal.mod": Fixture.grubBinary("2.12"),
        "boot/grub/grub.cfg": Data("menuentry x {\n  linux /vmlinuz root=live:CDLABEL=SYNTH_LIVE\n}\n".utf8),
        "md5sum.txt": Data("00  ./isolinux/isolinux.cfg\n".utf8),
        "casper/" + String(repeating: "x", count: 70): Data(count: 10),
    ]

    // Expected (iso.c check_iso_props() / ExtractISO() scan, Rufus 4.16):
    //  - cfg_path: isolinux.cfg is the only syslinux_cfg[0..2] match (l.262-266, l.1400-1420)
    //  - sl_version 6.04 "/pre1" from isolinux.bin (l.1424-1450); has_ldlinux_c32 (l.335)
    //  - vesamenu.c32 100000 bytes <= 148000 -> has_old_c32[1] (l.283-288, l.474-477)
    //  - EFI: bootx64.efi -> has_efi |= 2 << 2 (l.411); grubx64.efi entry type 1 (l.404-415)
    //  - /boot/grub/i386-pc -> has_grub2 = 1 (l.330), | 0x80 from grubx64.efi (l.1516), fs fat|ntfs = 5 (l.1537)
    //  - md5sum.txt at root -> has_md5sum = 1 (l.380); /casper -> uses_casper (l.340)
    //  - a 70-char Rock Ridge name -> has_long_filename (l.877-878)
    @Test(.enabled(if: Fixture.mkisofs != nil)) func syntheticLinuxRockRidge() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.mkiso("linux", Self.linuxFiles, label: "SYNTH_LIVE", in: dir)
        let r = try RufusImageScan.scan(path: iso)
        #expect(r.isISO && r.label == "SYNTH_LIVE")
        #expect(r.cfgPath == "/isolinux/isolinux.cfg")
        #expect(r.slVersion == 0x0604 && r.slVersionExt == "/pre1" && r.slVersionStr == "6.04")
        #expect(r.hasOldC32 == [false, true])
        #expect(r.hasEFI == 0x08)
        #expect(r.efiBootEntry.map(\.type) == [0, 1])
        #expect(r.efiBootEntry.map(\.path) == ["/EFI/BOOT/BOOTX64.EFI", "/EFI/BOOT/grubx64.efi"])
        #expect(r.hasGrub2 == 0x81 && r.grub2Version == "2.12" && r.hasGrub2FS == 0x05)
        #expect(r.hasMD5sum == 1 && r.usesCasper && r.hasLongFilename)
        #expect(!r.disableISO && r.isBootableImg == 0)
        // projected_size = total_blocks * 2048 * 1.01f (l.1391); image_size is the file size
        #expect(r.projectedSize == UInt64(Double(r.totalBlocks) * 2048 * Double(Float(1.01))))
        #expect(r.mismatchSize == 0)
    }

    // With Alt-K (Rock Ridge off), names come from Joliet (l.883-885): no long-filename flag, same files
    @Test(.enabled(if: Fixture.mkisofs != nil)) func syntheticJolietOnly() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.mkiso("linux-j", Self.linuxFiles, label: "SYNTH_LIVE", in: dir)
        var o = ScanOptions()
        o.enableRockRidge = false
        let r = try RufusImageScan.scan(path: iso, options: o)
        #expect(r.isISO && !r.hasLongFilename && r.cfgPath == "/isolinux/isolinux.cfg")
        // Alt-I (enable_iso off): ExtractISO returns FALSE (l.1264)
        o.enableISO = false
        let n = try RufusImageScan.scan(path: iso, options: o)
        #expect(!n.isISO)
    }

    static let windowsFiles: [String: Data] = [
        "bootmgr": Data(count: 4096),
        "bootmgr.efi": Data(count: 4096),
        "efi/boot/bootx64.efi": Data(count: 4096),
        "sources/install.wim": Fixture.wim(xml: WimTests.xml, images: 2),
        "sources/$OEM$/$$/Panther/unattend.xml": Data("<unattend/>".utf8),
        "autorun.inf": Data("[AutoRun]\n".utf8),
    ]

    // Windows layout (iso.c l.350-370, 418-450; wue.c PopulateWindowsVersion):
    //  has_bootmgr, has_bootmgr_efi + efi entry type 3 "/bootmgr.efi", has_efi = 1 | (2 << 2) = 0x09,
    //  wininst_path[0] = "?:/sources/install.wim", wininst_index 1, wininst_version from the header,
    //  Windows 11 (10.0 build 26100 > 20000), has_panther_unattend.
    @Test func syntheticWindowsUDF() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.makehybrid("win-udf", Self.windowsFiles, label: "SYNTH_WIN", udf: true, in: dir)
        RufusImageScan.log = nil
        let r = try RufusImageScan.scan(path: iso)
        #expect(r.isISO && r.label == "SYNTH_WIN")
        #expect(r.hasBootmgr && r.hasBootmgrEFI && r.hasEFI == 0x09)
        #expect(r.efiBootEntry.first?.type == 3 && r.efiBootEntry.first?.path == "/bootmgr.efi")
        #expect(r.wininstPath == ["?:/sources/install.wim"] && r.wininstIndex == 1 && r.wininstVersion == 0x10D00)
        #expect(r.winVersion.major == 11 && r.winVersion.build == 26100 && r.winVersion.revision == 1742)
        #expect(r.wimImages.count == 2 && r.wimImages[0].arch == "amd64" && r.wimImages[0].languages == ["hu-HU"])
        #expect(r.hasPantherUnattend && r.has4GBFile == 0)
    }

    @Test func syntheticWindowsJoliet() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.makehybrid("win-iso", Self.windowsFiles, label: "SYNTH_WIN", udf: false, in: dir)
        let r = try RufusImageScan.scan(path: iso)
        #expect(r.isISO && r.hasBootmgr && r.wininstIndex == 1 && r.winVersion.major == 11)
    }

    // CLOSE during the scan: ErrorStatus = RUFUS_ERROR(ERROR_CANCELLED) (rufus.c:2363-2368). The walk polls it
    // per directory entry (iso.c:677, 846) and stops; ImageScanThread then takes the "failed to scan" branch
    // (rufus.c:1347), which picks MSG_081/MSG_082 because is_bootable_img is not negative.
    @Test func cancelledScan() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        var files = Self.windowsFiles
        for d in 0..<8 { for f in 0..<40 { files["data/d\(d)/f\(f).bin"] = Data(count: 2048) } }
        for udf in [false, true] {
            let iso = try Fixture.makehybrid(udf ? "many-udf" : "many-iso", files, label: "SYNTH_WIN", udf: udf, in: dir)
            final class Polls { var n = 0 }
            let full = Polls()
            let r = try RufusImageScan.scan(path: iso, isCancelled: { full.n += 1; return false })
            #expect(r.isISO && r.wininstIndex == 1)
            #expect(full.n > 300)
            // Cancelled after 20 polls: the walk stops at the next one
            let cut = Polls()
            #expect {
                _ = try RufusImageScan.scan(path: iso, isCancelled: { cut.n += 1; return cut.n > 20 })
            } throws: { e in
                guard let c = e as? ImageScanCancelled else { return false }
                return !c.report.isISO && c.report.isBootableImg == 0 && c.report.imageSize > 0
            }
            #expect(cut.n < 30)
        }
    }

    // vhd.c IsBootableImage(): a raw image with 0x55AA is DD-bootable (1); without it 0, or 2 with Alt-M;
    // a file starting with the WIM magic is a Windows image.
    @Test func rawImages() throws {
        var mbr = [UInt8](repeating: 0, count: 1 << 20)
        mbr[510] = 0x55; mbr[511] = 0xAA
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("disk.img").path
        try Data(mbr).write(to: URL(fileURLWithPath: p))
        let r = try RufusImageScan.scan(path: p)
        #expect(!r.isISO && r.isBootableImg == 1 && r.imageSize == 1 << 20 && r.projectedSize == 1 << 20)
        mbr[511] = 0
        try Data(mbr).write(to: URL(fileURLWithPath: p))
        #expect(try RufusImageScan.scan(path: p).isBootableImg == 0)
        var o = ScanOptions(); o.ignoreBootMarker = true
        #expect(try RufusImageScan.scan(path: p, options: o).isBootableImg == 2)
        let w = dir.appendingPathComponent("x.wim").path
        try Fixture.wim(xml: WimTests.xml, images: 2).write(to: URL(fileURLWithPath: w))
        let rw = try RufusImageScan.scan(path: w)
        #expect(rw.isWindowsImg && rw.winVersion.major == 11 && rw.wimImages.count == 2)
    }
}

/// Real images, skipped when not present. Expected values reasoned from the Rufus sources.
@Suite(.serialized) struct RealISOTests {
    @Test(.enabled(if: Fixture.exists(Fixture.isoDir + "/alpine.iso"))) func alpine() throws {
        let r = try RufusImageScan.scan(path: Fixture.isoDir + "/alpine.iso")
        #expect(r.isISO && r.isBootableImg == 1 && r.label == "alpine-std 3.25.0 x86_64")
        #expect(r.cfgPath == "/boot/syslinux/syslinux.cfg" && r.slVersion == 0x0604 && r.slVersionExt == "/pre1")
        #expect(r.hasEFI == 0x08 && r.hasSecurebootBootloader == 0 && r.hasGrub2 == 0)
    }

    @Test(.enabled(if: Fixture.exists(Fixture.isoDir + "/debian.iso"))) func debian() throws {
        let r = try RufusImageScan.scan(path: Fixture.isoDir + "/debian.iso")
        #expect(r.isISO && r.cfgPath == "/isolinux/isolinux.cfg" && r.slVersion == 0x0604)
        #expect(r.hasGrub2 == 0x80 && r.grub2Version == "2.12-9-deb13u4" && r.hasGrub2FS & 0x5 == 0x5)
        #expect(r.hasEFI == 0x08 && r.hasSecurebootBootloader == 1 && r.hasSymlinks == 1 && r.hasMD5sum == 1)
        #expect(!r.disableISO)
    }

    @Test(.enabled(if: Fixture.exists(Fixture.isoDir + "/tinycore.iso"))) func tinycore() throws {
        let r = try RufusImageScan.scan(path: Fixture.isoDir + "/tinycore.iso")
        #expect(r.isISO && r.label == "TinyCore" && r.cfgPath == "/boot/isolinux/isolinux.cfg")
        #expect(r.slVersion == 0x0405 && r.hasEFI == 0 && r.mismatchSize < 0)
    }

    // reactos_path is the first of setupldr.sys/freeldr.sys met in directory order (iso.c l.385-390):
    // /loader holds both, and freeldr.sys sorts first
    @Test(.enabled(if: Fixture.exists(Fixture.isoDir + "/ReactOS-0.4.16-i386.iso"))) func reactos() throws {
        let r = try RufusImageScan.scan(path: Fixture.isoDir + "/ReactOS-0.4.16-i386.iso")
        #expect(r.isISO && r.label == "ReactOS" && r.reactosPath == "/loader/freeldr.sys")
        #expect(r.hasEFI == 0 && r.slVersion == 0)
    }

    @Test(.enabled(if: Fixture.exists(Fixture.win11))) func win11() throws {
        let r = try RufusImageScan.scan(path: Fixture.win11)
        #expect(r.isISO && r.label == "CCCOMA_X64FRE_HU-HU_DV9" && r.isBootableImg == 0)
        #expect(r.hasBootmgr && r.hasBootmgrEFI && r.has4GBFile == 0x11)
        #expect(r.wininstPath == ["?:/sources/install.wim"] && r.wininstVersion == 0x10D00)
        #expect(r.winVersion.major == 11 && r.winVersion.build == 26100)
        // bootmgr SVN 2.0 < BOOTMGRSECURITYVERSIONNUMBER 0xB0000 (db.h) -> revoked by "Windows SVN" (bit 4)
        #expect(r.hasSecurebootBootloader == 0x11)
    }
}
