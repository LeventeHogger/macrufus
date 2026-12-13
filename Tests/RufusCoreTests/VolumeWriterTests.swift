import CryptoKit
import Foundation
import Testing
@testable import RufusCore

/// MacRufus' own volume writers (FAT, exFAT, UDF) and the NTFS one, through the helper's debug commands on attached
/// sparse disk images: `--fsformat` formats, `--fsreplay` replays a volume trace (docs/TESTING.md), `--fscat` reads a
/// file back through the writer and macOS' fsck checks the result. Skipped when the helper has not been built next
/// to the tests.
@Suite(.serialized) struct VolumeWriterTests {
    typealias H = HelperEntryTests

    static let fat16 = FileSystemType.fat16.rawValue, fat32 = FileSystemType.fat32.rawValue
    static let ntfs = FileSystemType.ntfs.rawValue, exfat = FileSystemType.exfat.rawValue

    static func tempDir() throws -> String {
        let d = NSTemporaryDirectory() + "macrufus-test-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    /// The `done` code of a helper run (nil without one).
    static func code(_ out: Data) -> UInt32? { H.messages(out).last { $0.t == .done }?.code }

    /// Formats the image's single partition with `fs` (`--fsformat`, MBR, default cluster size, quick).
    static func format(_ img: H.Image, _ fs: Int, job: String) throws {
        let (_, o) = try H.run(H.helper!, ["--fsformat", job, img.disk, "mbr", "\(fs)", "0", "TEST", "1"])
        #expect(code(o) == 0, "format \(fs)")
    }

    /// A trace file entry: `F` + `W` + `C` for a file created with its size and written in one call.
    struct Trace {
        var lines = ["O"]
        var payload = Data()
        /// `mode` "n": created without a size and written in 64 KB calls (docs/TESTING.md)
        mutating func file(_ path: String, _ data: Data, mode: String = "p") {
            lines += ["F\t\(path)\t\(data.count)\t\(payload.count)\t\(mode)", "W\t\(data.count)", "C"]
            payload += data
        }
        mutating func rename(_ from: String, _ to: String) { lines.append("R\t\(from)\t\(to)") }
    }

    /// Replays `t` through the writer of `fs` on the image's partition; the `done` code.
    static func replay(_ img: H.Image, _ fs: Int, _ t: Trace, job: String, env: [String: String] = [:]) throws -> UInt32? {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try (t.lines + ["E"]).joined(separator: "\n").appending("\n").write(toFile: dir + "/trace.txt", atomically: true, encoding: .utf8)
        try t.payload.write(to: URL(fileURLWithPath: dir + "/payload.bin"))
        let (_, o) = try H.run(H.helper!, ["--fsreplay", job, "/dev/r\(img.disk)s1", "\(fs)", dir], env: env)
        return code(o)
    }

    static func cat(_ img: H.Image, _ fs: Int, _ path: String, job: String) throws -> Data? {
        let (st, o) = try H.run(H.helper!, ["--fscat", job, "/dev/r\(img.disk)s1", "\(fs)", path])
        return st == 0 ? o : nil
    }

    /// macOS' read-only check of the partition: its exit status.
    static func fsck(_ img: H.Image, _ fs: Int) throws -> Int32 {
        let tool = fs == exfat ? "/sbin/fsck_exfat" : "/sbin/fsck_msdos"
        return try H.run(tool, ["-n", "/dev/r\(img.disk)s1"]).0
    }

    /// A long name has at most 255 UTF-16 characters (fastfat refuses longer ones, as exfat.sys and ntfs.sys do):
    /// a 256-character name took 20 long name entries with a sequence number past the 5 bits it has, which
    /// fsck_msdos reports as "long filename too long" and Windows does not read.
    @Test(.enabled(if: H.helper != nil), arguments: [fat16, fat32])
    func fatLongNameLimit(fs: Int) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, fs, job: job)
        let data = H.pattern(1000, seed: 9)
        let longest = String(repeating: "x", count: 251) + ".txt"
        var t = Trace()
        t.file(longest, data)
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        #expect(try Self.cat(img, fs, longest, job: job) == data)
        #expect(try Self.fsck(img, fs) == 0)
        for name in [String(repeating: "y", count: 252) + ".txt", String(repeating: "\u{65E5}", count: 256)] {
            var t2 = Trace()
            t2.file(name, data)
            #expect(try Self.replay(img, fs, t2, job: job) != 0, "\(name.utf16.count) characters")
        }
        #expect(try Self.fsck(img, fs) == 0)
    }

    static let mkisofs = "/opt/homebrew/bin/mkisofs"

    /// An ISO job that fails half way (a Rock Ridge name that differs from the one before it only in case: "Unable to
    /// create file: File exists") leaves the files written before it on a consistent volume, as Rufus leaves them on
    /// Windows. The FAT writer kept its FAT and directories in memory, so the drive was left empty; NTFS-3G was never
    /// unmounted (the extractor kept the volume alive), so its cached cluster bitmap marked the written clusters free.
    @Test(.enabled(if: H.helper != nil && FileManager.default.isExecutableFile(atPath: mkisofs)),
          arguments: [fat32, ntfs])
    func failedExtractionKeepsWrittenFiles(fs: Int) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = H.pattern(600_000, seed: 4)
        try FileManager.default.createDirectory(atPath: dir + "/src", withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir + "/src/a.bin"))
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: dir + "/one"))
        try Data("two\n".utf8).write(to: URL(fileURLWithPath: dir + "/two"))
        let iso = dir + "/cases.iso"
        let (st, _) = try H.run(Self.mkisofs, ["-quiet", "-R", "-V", "CASES", "-graft-points", "-o", iso, dir + "/src",
                                              "B.txt=" + dir + "/one", "b.txt=" + dir + "/two"])
        try #require(st == 0)
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let (ms, _) = try H.run(H.helper!, ["--makejob", iso, dir + "/j0.json", "--fs", fs == Self.ntfs ? "ntfs" : "fat32"])
        try #require(ms == 0)
        var job = try JSONDecoder().decode(FormatJob.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/j0.json")))
        job.device = DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName)
        job.allowVirtual = true
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (_, o) = try H.run(H.helper!, ["--pipe"], input: line)
        let m = H.messages(o)
        #expect(m.contains { $0.msg == "  Unable to create file: File exists" })
        #expect(Self.code(o) == RufusError.app(RufusError.isoExtract))
        _ = try? H.run("/usr/sbin/diskutil", ["unmountDisk", img.disk])
        #expect(try Self.cat(img, fs, "a.bin", job: dir) == data)
        #expect(try Self.cat(img, fs, "B.txt", job: dir) == Data("one\n".utf8))
        if fs == Self.ntfs {
            let (_, c) = try H.run(H.helper!, ["--ntfsfixup", dir, "/dev/r\(img.disk)s1"])
            #expect(!H.messages(c).contains { ($0.msg ?? "").contains("free in $Bitmap") })
            #expect(Self.code(c) == 0)
        } else {
            #expect(try Self.fsck(img, fs) == 0)
        }
    }

    /// rename() is MoveFile(): it fails when the new name exists (iso.c renames syslinux.cfg to syslinux.org with the
    /// CRT's rename(), hash.c bootx64.efi to bootx64_original.efi with MoveFileU()), as the NTFS writer does; the FAT
    /// and exFAT writers replaced the existing file. A new case of the same name is a rename of the file itself.
    @Test(.enabled(if: H.helper != nil), arguments: [fat32, exfat, ntfs])
    func renameKeepsAnExistingTarget(fs: Int) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, fs, job: job)
        let a = H.pattern(5000, seed: 1), b = H.pattern(7000, seed: 2)
        var t = Trace()
        t.file("syslinux.cfg", a)
        t.file("SYSLINUX.ORG", b)
        t.file("dir/x.cfg", a)
        t.rename("dir/x.cfg", "dir/X.CFG")
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        #expect(try Self.cat(img, fs, "dir/X.CFG", job: job) == a)
        var r = Trace()
        r.rename("syslinux.cfg", "syslinux.org")
        #expect(try Self.replay(img, fs, r, job: job) != 0)
        #expect(try Self.cat(img, fs, "syslinux.cfg", job: job) == a)
        #expect(try Self.cat(img, fs, "syslinux.org", job: job) == b)
        if fs != Self.ntfs { #expect(try Self.fsck(img, fs) == 0) }
    }

    /// A FAT directory reached through its short name ("PROGRA~1") is the directory of its long name, as on Windows.
    /// The writer cached it a second time under the short name, from the disk, and the copy written last overwrote
    /// the other: files were lost and the directory lost its "." and ".." entries.
    @Test(.enabled(if: H.helper != nil)) func fatShortNameAlias() throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        let fs = Self.fat32
        try Self.format(img, fs, job: job)
        let a = H.pattern(3000, seed: 1), b = H.pattern(5000, seed: 2), c = H.pattern(7000, seed: 3)
        var t = Trace()
        t.lines.append("D\tProgram Files")
        t.file("Program Files/a.txt", a)
        t.file("PROGRA~1/b.txt", b)
        t.file("Program Files/c.txt", c)
        t.lines.append("D\tProgram Files/sub")
        t.file("PROGRA~1/SUB/d.txt", a)
        t.rename("PROGRA~1/a.txt", "Program Files/sub/e.txt")
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        #expect(try Self.cat(img, fs, "Program Files/b.txt", job: job) == b)
        #expect(try Self.cat(img, fs, "Program Files/c.txt", job: job) == c)
        #expect(try Self.cat(img, fs, "Program Files/sub/d.txt", job: job) == a)
        #expect(try Self.cat(img, fs, "Program Files/sub/e.txt", job: job) == a)
        #expect(try Self.fsck(img, fs) == 0)
    }

    static let udf = FileSystemType.udf.rawValue

    /// Names that differ only in Unicode normalisation (NFC "café", NFD "cafe\u{301}") are two names on every Windows
    /// file system. The FAT, exFAT and UDF writers cached directories under Swift String keys, which compare
    /// canonically equivalent names equal: the second directory's entry was made, but its files went into the first
    /// one's cached copy, and fsck_msdos found a "subdirectory" without "." and an orphaned cluster.
    @Test(.enabled(if: H.helper != nil), arguments: [fat16, fat32, exfat, udf, ntfs])
    func normalisationVariantsStayApart(fs: Int) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, fs, job: job)
        let nfc = "Dircaf\u{E9}", nfd = "Dircafe\u{301}"
        try #require(nfc == nfd && Array(nfc.utf16) != Array(nfd.utf16))
        let a = H.pattern(3000, seed: 1), b = H.pattern(5000, seed: 2), c = H.pattern(7000, seed: 3), d = H.pattern(900, seed: 4)
        var t = Trace()
        t.lines.append("D\t\(nfc)")
        t.file(nfc + "/f.txt", a)
        t.lines.append("D\t\(nfd)")
        t.file(nfd + "/f.txt", b)
        t.file(nfc + ".txt", c)
        t.file(nfd + ".txt", d)
        t.lines.append("D\t\(nfd)/sub")
        t.file(nfd + "/sub/g.txt", d)
        t.rename(nfd + "/sub", nfd + "/sub2")
        t.file(nfc + "/sub/h.txt", c)
        // Read back by ASCII names: Process passes its arguments in their file system representation (NFD). Few
        // entries per directory: the UDF writer keeps directories embedded in their entries (512-byte blocks here)
        for (p, n) in [(nfc, "A"), (nfd, "B"), (nfc + ".txt", "c"), (nfd + ".txt", "d")] { t.rename(p, n) }
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        for (p, x) in [("A/f.txt", a), ("B/f.txt", b), ("c", c), ("d", d), ("B/sub2/g.txt", d), ("A/sub/h.txt", c)] {
            #expect(try Self.cat(img, fs, p, job: job) == x, "\(p)")
        }
        #expect(try Self.cat(img, fs, "B/sub/h.txt", job: job) == nil)
        if fs != Self.ntfs && fs != Self.udf { #expect(try Self.fsck(img, fs) == 0) }
    }

    /// A UDF directory outgrows its entry (512 bytes: some five long names) into blocks described by short
    /// allocation descriptors; the writer refused the sixth name ("does not fit in its entry"). Written in two
    /// sessions, the second reading the grown directory back, removing, renaming and adding entries; then
    /// fsck_udf and every file read back through macOS' UDF driver.
    @Test(.enabled(if: H.helper != nil), arguments: [50, 500, 5000])
    func udfLargeDirectories(entries n: Int) throws {
        let img = try H.attach(mb: 192)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, Self.udf, job: job)
        var want: [String: Data] = [:]
        func name(_ i: Int) -> String {
            "big/file number \(i) with a rather long name " + String(repeating: "x", count: i % 60) + ".bin"
        }
        let sizes = [0, 10, 200, 400, 3000, 20000]
        var t = Trace()
        t.lines.append("D\tbig/sub")
        t.file("big/sub/inner.txt", Data("inner".utf8))
        want["big/sub/inner.txt"] = Data("inner".utf8)
        for i in 0..<n {
            let d = H.pattern(sizes[i % sizes.count], seed: UInt32(i))
            t.file(name(i), d)
            want[name(i)] = d
        }
        #expect(try Self.replay(img, Self.udf, t, job: job) == 0)
        var t2 = Trace()
        for i in stride(from: 0, to: n, by: 7) {
            t2.lines.append("X\t\(name(i))")
            want[name(i)] = nil
        }
        for i in stride(from: 3, to: n, by: 11) where want[name(i)] != nil {
            t2.rename(name(i), "big/renamed \(i).bin")
            want["big/renamed \(i).bin"] = want.removeValue(forKey: name(i))
        }
        for i in n..<(n + 300) {
            let d = H.pattern(sizes[i % sizes.count], seed: UInt32(i))
            t2.file(name(i), d)
            want[name(i)] = d
        }
        #expect(try Self.replay(img, Self.udf, t2, job: job) == 0)
        #expect(try H.run("/sbin/fsck_udf", ["/dev/r\(img.disk)s1"]).0 == 0)
        let mnt = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: mnt) }
        try #require(try H.run("/sbin/mount", ["-t", "udf", "-o", "rdonly", "/dev/\(img.disk)s1", mnt]).0 == 0)
        defer { _ = try? H.run("/sbin/umount", [mnt]) }
        let listed = try FileManager.default.contentsOfDirectory(atPath: mnt + "/big")
        #expect(listed.count == want.count - 1 + 1)   // the files of big/ and the subdirectory
        var bad = 0
        for (p, d) in want where FileManager.default.contents(atPath: mnt + "/" + p) != d { bad += 1 }
        #expect(bad == 0)
    }

    /// NTFS with clusters under 4 KB is upgraded to 3.1 as well, so reparse points can be written before Windows
    /// mounts it (libntfs-3g refuses them on 1.2: Rock Ridge symlinks, WinToGo's junctions).
    @Test(.enabled(if: H.helper != nil), arguments: [512, 1024, 2048] as [UInt32])
    func ntfsSmallClustersTakeReparsePoints(cluster: UInt32) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        let (_, fo) = try H.run(H.helper!, ["--fsformat", job, img.disk, "mbr", "\(Self.ntfs)", "\(cluster)", "TEST", "1"])
        #expect(Self.code(fo) == 0)
        #expect(!H.messages(fo).contains { ($0.msg ?? "").contains("left at version 1.2") })
        let data = H.pattern(70_000, seed: 5)
        var t = Trace()
        t.lines.append("D\tdir")
        t.file("dir/f.bin", data)
        t.lines += ["S\tlink.bin\tdir/f.bin\t0", "S\tdirlink\tdir\t1"]
        let trace = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: trace) }
        try (t.lines + ["E"]).joined(separator: "\n").appending("\n")
            .write(toFile: trace + "/trace.txt", atomically: true, encoding: .utf8)
        try t.payload.write(to: URL(fileURLWithPath: trace + "/payload.bin"))
        let (_, ro) = try H.run(H.helper!, ["--fsreplay", job, "/dev/r\(img.disk)s1", "\(Self.ntfs)", trace])
        #expect(Self.code(ro) == 0)
        #expect(!H.messages(ro).contains { ($0.msg ?? "").contains("Could not create symlink") })
        let (_, lo) = try H.run(H.helper!, ["--ntfsreadlink", job, "/dev/r\(img.disk)s1", "link.bin", "dirlink"])
        let links = H.messages(lo).compactMap(\.msg)
        #expect(links.contains("link.bin -> dir/f.bin"))
        #expect(links.contains("dirlink -> dir"))
        #expect(try Self.cat(img, Self.ntfs, "dir/f.bin", job: job) == data)
        let (_, c) = try H.run(H.helper!, ["--ntfsfixup", job, "/dev/r\(img.disk)s1"])
        let check = H.messages(c).compactMap(\.msg)
        #expect(!check.contains { $0.contains("lost clusters") || $0.contains("Error while checking") }, "\(check)")
        #expect(check.contains("macOS mounted the NTFS volume read-only"))
        #expect(Self.code(c) == 0)
    }

    /// fix_config() goes through replace_in_token_data() once per token, and each call creates, writes and deletes
    /// "<file>~" on the drive: on FAT, Windows leaves deleted "isolinux.cfg~" entry sets (ISOLIN~1.CFG, tunnelled from
    /// one to the next) after the live entry, which MacRufus did not when it patched the file in memory. With 512-byte
    /// clusters the directory has room for six after ".", ".." and the file; the seventh takes the first deleted run.
    @Test(.enabled(if: H.helper != nil && FileManager.default.isExecutableFile(atPath: mkisofs)))
    func fixConfigLeavesTheTemporaryEntries() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/src/isolinux", withIntermediateDirectories: true)
        let cfg = "default live\nlabel live\n  append boot=live root=live:CDLABEL=mylive quiet\n"
        try Data(cfg.utf8).write(to: URL(fileURLWithPath: dir + "/src/isolinux/isolinux.cfg"))
        let iso = dir + "/cfg.iso"
        let (st, _) = try H.run(Self.mkisofs, ["-quiet", "-R", "-J", "-V", "mylive", "-o", iso, dir + "/src"])
        try #require(st == 0)
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let (ms, _) = try H.run(H.helper!, ["--makejob", iso, dir + "/j0.json", "--fs", "fat32"])
        try #require(ms == 0)
        var job = try JSONDecoder().decode(FormatJob.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/j0.json")))
        job.device = DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName)
        job.allowVirtual = true
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (_, o) = try H.run(H.helper!, ["--pipe"], input: line)
        let m = H.messages(o)
        let patched = try #require(m.first { ($0.msg ?? "").contains("  Patched ") }?.msg)
        #expect(patched.hasSuffix("'mylive' ➔ 'MYLIVE'"))
        #expect(Self.code(o) == 0)
        _ = try? H.run("/usr/sbin/diskutil", ["unmountDisk", img.disk])
        let out = try #require(try Self.cat(img, Self.fat32, "isolinux/isolinux.cfg", job: dir))
        #expect(String(decoding: out, as: UTF8.self) == cfg.replacingOccurrences(of: "=mylive", with: "=MYLIVE"))
        #expect(try Self.cat(img, Self.fat32, "isolinux/isolinux.cfg~", job: dir) == nil)
        // The deleted short entries of the temporary files, in the directory's cluster
        let raw = try #require(FileHandle(forReadingAtPath: "/dev/r\(img.disk)s1")).readData(ofLength: 16 << 20)
        let deleted = Data([0xE5] + Array("SOLIN~1CFG".utf8))
        var n = 0, r = raw.startIndex..<raw.endIndex
        while let f = raw.range(of: deleted, in: r) { n += 1; r = f.upperBound..<raw.endIndex }
        #expect(n == 6)
        #expect(try Self.fsck(img, Self.fat32) == 0)
    }

    /// libntfs-3g caches inodes by the path they were looked up by, in its case. A directory renamed by another case
    /// of its path ("dir" for "Dir") kept "Dir/x.txt" cached, and creating "Dir/x.txt" again opened and truncated the
    /// moved file.
    @Test(.enabled(if: H.helper != nil)) func ntfsRenameDropsOtherCaseCache() throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        let fs = Self.ntfs
        try Self.format(img, fs, job: job)
        let a = H.pattern(3000, seed: 1), b = H.pattern(5000, seed: 2)
        var t = Trace()
        t.lines.append("D\tDir/sub")
        t.file("Dir/x.txt", a)
        t.file("Dir/sub/y.txt", a)
        // Looked up once they exist (as setTimes() and fix_config() do), so that they are cached
        t.lines += ["Q\tDir/x.txt", "Q\tDir/sub/y.txt"]
        t.rename("dir", "moved")
        t.file("Dir/x.txt", b)
        t.file("DIR/SUB/y.txt", b)
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        #expect(try Self.cat(img, fs, "moved/x.txt", job: job) == a)
        #expect(try Self.cat(img, fs, "moved/sub/y.txt", job: job) == a)
        #expect(try Self.cat(img, fs, "Dir/x.txt", job: job) == b)
        #expect(try Self.cat(img, fs, "Dir/sub/y.txt", job: job) == b)
    }

    /// Win32 path normalisation (CreateFile(), MoveFile()) drops trailing dots and spaces from every component before
    /// any file system sees the name. The FAT and exFAT writers did it; the NTFS and UDF writers created "dir. " and
    /// "a.txt." as they were.
    @Test(.enabled(if: H.helper != nil), arguments: [fat32, exfat, udf, ntfs])
    func trailingDotsAndSpacesGo(fs: Int) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, fs, job: job)
        let a = H.pattern(3000, seed: 5), b = H.pattern(4000, seed: 6)
        var t = Trace()
        t.lines.append("D\tdir. ")
        t.file("dir . /a.txt. ", a)
        t.file("b. .", b)
        // Renamed by their normalised names: the names on the volume have no trailing dots or spaces
        t.rename("dir", "dir2")
        t.rename("dir2/a.txt", "dir2/c.txt")
        t.rename("b", "d")
        #expect(try Self.replay(img, fs, t, job: job) == 0)
        #expect(try Self.cat(img, fs, "dir2/c.txt", job: job) == a)
        #expect(try Self.cat(img, fs, "d", job: job) == b)
        if fs != Self.ntfs && fs != Self.udf { #expect(try Self.fsck(img, fs) == 0) }
    }

    /// Characters CreateFile() refuses (ERROR_INVALID_NAME: control characters and `"*:<>?|`) never reach a volume:
    /// the FAT writer stored them in long names, which Windows cannot open.
    @Test(.enabled(if: H.helper != nil), arguments: [fat32, exfat, udf, ntfs])
    func invalidWin32NamesAreRefused(fs: Int) throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try Self.format(img, fs, job: job)
        for bad in ["a\"b.txt", "d\"x/f.txt", "c\u{1}.txt", "q?.txt", "p|.txt", "l<g>.txt", "s*.txt", "c:o.txt"] {
            var t = Trace()
            t.file(bad, H.pattern(100, seed: 7))
            #expect(try Self.replay(img, fs, t, job: job) != 0, "\(bad)")
            var u = Trace()
            u.lines.append("D\t\(bad)")
            #expect(try Self.replay(img, fs, u, job: job) != 0, "\(bad)")
        }
        if fs != Self.ntfs && fs != Self.udf { #expect(try Self.fsck(img, fs) == 0) }
    }

    /// iso.c on a Rock Ridge name with '"': _mkdirU() of such a directory fails quietly, and CreatePreallocatedFile()
    /// of a file (in it, or named so itself) fails with ERROR_INVALID_NAME, which ends the extraction ("Unable to
    /// create file"); only ERROR_PATH_NOT_FOUND gets the "improperly mastered" retry.
    @Test(.enabled(if: H.helper != nil && FileManager.default.isExecutableFile(atPath: mkisofs)),
          arguments: ["q\"d/f.txt", "z\"f.txt"])
    func invalidWin32NameEndsExtraction(name: String) throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let data = H.pattern(60_000, seed: 8)
        try FileManager.default.createDirectory(atPath: dir + "/src", withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir + "/src/a.bin"))
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: dir + "/x"))
        let iso = dir + "/bad.iso"
        let (st, _) = try H.run(Self.mkisofs, ["-quiet", "-R", "-V", "BAD", "-graft-points", "-o", iso, dir + "/src",
                                              name + "=" + dir + "/x"])
        try #require(st == 0)
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let (ms, _) = try H.run(H.helper!, ["--makejob", iso, dir + "/j0.json", "--fs", "fat32"])
        try #require(ms == 0)
        var job = try JSONDecoder().decode(FormatJob.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/j0.json")))
        job.device = DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName)
        job.allowVirtual = true
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (_, o) = try H.run(H.helper!, ["--pipe"], input: line)
        let m = H.messages(o)
        #expect(m.contains { $0.msg == "  Unable to create file: The filename, directory name, or volume label syntax is incorrect." })
        #expect(!m.contains { ($0.msg ?? "").contains("improperly mastered") })
        #expect(Self.code(o) == RufusError.app(RufusError.isoExtract))
        _ = try? H.run("/usr/sbin/diskutil", ["unmountDisk", img.disk])
        #expect(try Self.cat(img, Self.fat32, "a.bin", job: dir) == data)
        #expect(try Self.fsck(img, Self.fat32) == 0)
    }

    /// SplitMix64, for the seeded traces.
    struct Seeded {
        var s: UInt64
        mutating func next() -> UInt64 {
            s &+= 0x9E37_79B9_7F4A_7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    /// "Collide <suffix>.txt" names with the same RtlGenerate8dot3Name() checksum: after COLLID~1 to ~4 they take
    /// COxxxx~1 to ~9, then COxxx~10 to ~12.
    static let collide = ["17qz", "17s0", "1gn9", "2rhg", "53cp", "5d9y", "6o68", "7xzf",
                          "7z0f", "900f", "a2zz", "a40z", "a420", "abw9", "bmqg", "cxlp"]

    /// A seeded mix of what an extraction and Rufus' fixes do in FAT directories: many files in one directory
    /// (generated short names, LONGNA~1 to ~4 and the checksum forms), deletes, names created again (tunnelling),
    /// renames (to a new name, case only, to another directory, of directories), overwrites, times, attributes and
    /// reads, then lookups by short name ("PROGRA~1", "LONGNA~1.TXT" that is also another file's long name).
    /// `shortNames: false` leaves out the short name part, for exFAT.
    static func fatTrace(ops: Int, seed: UInt64, shortNames: Bool = true) -> Trace {
        var r = Seeded(s: seed)
        var t = Trace()
        var dirs = ["", "Program Files", "many", "many/sub dir"]
        var files: [String: [String]] = [:]     // directory: the names in it, unique ignoring case
        var serial = 0
        var lastDeleted: (dir: String, name: String)?
        func path(_ d: String, _ n: String) -> String { d.isEmpty ? n : d + "/" + n }
        func taken(_ d: String, _ n: String) -> Bool { files[d, default: []].contains { $0.uppercased() == n.uppercased() } }
        func newName(_ d: String) -> String {
            serial += 1
            let k = serial
            switch r.below(20) {
            case 0...6: return "LongName Number \(k).txt"
            case 7, 8: return "f\(k).dat"
            case 9, 10: return "Mx\(k).Txt"
            case 11: return "q.\(k)long"
            case 12, 13: return "UP\(k).BIN"
            case 14: return "a+b,c;\(k)=[x].txt"
            case 15: return "...dots\(k)"
            case 16: return d.isEmpty ? "Root \(k).txt" : String(repeating: "Long", count: 30 + r.below(30)) + " \(k).bin"
            default: return "readme \(k)"
            }
        }
        func data() -> Data {
            H.pattern([0, 1 + r.below(600), 1 + r.below(5000), 1 + r.below(20000)][r.below(4)], seed: UInt32(truncatingIfNeeded: r.next()))
        }
        func addFile(_ d: String, _ n: String) {
            t.file(path(d, n), data(), mode: r.below(5) == 0 ? "n" : "p")
            if r.below(10) == 0 { t.lines.append("A\t\(path(d, n))\t\([1, 2, 4, 6, 7][r.below(5)])") }
            files[d, default: []].append(n)
        }
        func pick() -> (String, String)? {
            let ds = dirs.filter { !(files[$0] ?? []).isEmpty }
            guard !ds.isEmpty else { return nil }
            let d = ds[r.below(ds.count)], fs = files[d]!
            return (d, fs[r.below(fs.count)])
        }
        func move(_ d: String, _ n: String, _ d2: String, _ n2: String) {
            t.rename(path(d, n), path(d2, n2))
            files[d]!.removeAll { $0 == n }
            files[d2, default: []].append(n2)
        }
        func time() -> String { r.below(4) == 0 ? "-" : "\(631_152_000 + r.below(1_250_000_000))" }
        t.lines += ["D\tProgram Files", "D\tmany/sub dir"]
        for _ in 0..<ops {
            let w = r.below(20)
            let d = w < 14 ? "many" : w < 16 ? "many/sub dir" : w == 16 ? "Program Files" : w == 17 ? "" : dirs[r.below(dirs.count)]
            switch r.below(100) {
            case 0..<55: addFile(d, newName(d))
            case 55..<62:
                if let (pd, n) = pick() {
                    t.lines.append("X\t\(path(pd, n))")
                    files[pd]!.removeAll { $0 == n }
                    lastDeleted = (pd, n)
                }
            case 62..<66:
                if let l = lastDeleted, !taken(l.dir, l.name) { addFile(l.dir, l.name); lastDeleted = nil }
            case 66..<72: if let (pd, n) = pick() { move(pd, n, pd, newName(pd)) }
            case 72..<75:
                if let (pd, n) = pick() { move(pd, n, pd, n == n.uppercased() ? n.lowercased() : n.uppercased()) }
            case 75..<79:
                if let (pd, n) = pick() {
                    let to = dirs[r.below(dirs.count)]
                    if to != pd && !taken(to, n) { move(pd, n, to, n) }
                }
            case 79..<84: if let (pd, n) = pick() { t.lines.append("T\t\(path(pd, n))\t\(time())\t\(time())\t\(time())") }
            case 84..<87: if let (pd, n) = pick() { t.lines.append("H\t\(path(pd, n))\t\(r.below(2))") }
            case 87..<91: if let (pd, n) = pick() { t.file(path(pd, n), data()) }
            case 91..<93: if let (pd, n) = pick() { t.lines.append("Q\t\(path(pd, n))") }
            case 93..<95:
                serial += 1
                let nd = path(dirs[1 + r.below(dirs.count - 1)], "Dir \(serial)")
                t.lines.append("D\t\(nd)")
                dirs.append(nd)
            default: t.lines.append("T\t\(dirs[1 + r.below(dirs.count - 1)])\t\(time())\t\(time())\t\(time())")
            }
        }
        guard shortNames else { return t }
        // Short name lookups, and a name that is also another file's short name: the first entry in slot order wins
        let a = H.pattern(3000, seed: 11), b = H.pattern(700, seed: 12)
        t.lines.append("D\talias")
        for s in collide { t.file("alias/Collide \(s).txt", a) }
        for k in 1...6 { t.file("alias/LongName Number \(k).txt", b) }
        t.file("alias/LONGNA~1.TXT", a)
        t.lines += ["T\talias/LONGNA~1.TXT\t1000000000\t1100000000\t1200000000", "H\talias/longna~1.txt\t1",
                    "Q\talias/LONGNA~1.TXT", "X\talias/LONGNA~1.TXT"]
        t.file("alias/LONGNA~1.TXT", b)
        t.file("alias/LongName Number 1.txt", a)
        t.file("alias/" + String(repeating: "x", count: 251) + ".txt", b)
        // Collide names 4 and on take the checksum forms: the 7th has COxxxx~3, the 14th COxxx~10
        func generated(_ k: Int) -> String {
            var g = FATNames.Generator("Collide \(collide[k]).txt")
            var s: [UInt8] = []
            for _ in 0...k { s = g.next() }
            return String(decoding: FATNames.display(s), as: UTF16.self)
        }
        t.lines += ["X\talias/COLLID~2.TXT", "X\talias/" + generated(6), "Q\talias/" + generated(13).lowercased(),
                    "D\talias/Some Long Directory"]
        t.file("alias/Collide \(collide[1]).txt", b)
        t.file("alias/SOMELO~1/inside.txt", a)
        t.rename("alias/SOMELO~1", "alias/Renamed Directory")
        t.file("alias/RENAME~1/second.txt", b)
        t.rename("alias/Renamed Directory", "alias/RENAMED DIRECTORY")
        t.rename("alias/RENAMED DIRECTORY", "many/Moved Directory")
        t.file("many/MOVEDD~1/third.txt", a)
        t.lines += ["T\tmany/Moved Directory\t1000000000\t1100000000\t1200000000", "D\tPROGRA~1/Nested/Deeper/Deepest"]
        t.file("Program Files/NESTED/deeper/DEEPEST/x.txt", a)
        t.rename("PROGRA~1/NESTED/DEEPER", "PROGRA~1/Deeper Renamed")
        t.file("Program Files/Deeper Renamed/Deepest/y.txt", b)
        t.rename("alias/Collide \(collide[0]).txt", "alias/collide \(collide[0]).TXT")
        return t
    }

    struct FATVariant: Sendable, CustomTestStringConvertible {
        let name: String, mb: Int, fs: Int, clusterSize: Int, large: Bool, sha256: String
        var testDescription: String { name }
    }

    /// SHA-256 of a FAT volume as the FAT writer leaves it: FSInfo, the FATs, the root directory and the data area,
    /// without the volume label's times (the format sets them).
    /// SHA-256 of an exFAT volume from its FAT on: the FAT, the bitmap, the up-case table, the directories and the
    /// data (the boot regions hold the serial).
    static func exfatVolumeHash(_ img: H.Image) throws -> String {
        let h = try #require(FileHandle(forReadingAtPath: "/dev/r\(img.disk)s1"))
        defer { try? h.close() }
        var v = Data()
        while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { v += d }
        let b = [UInt8](v.prefix(512))
        let fatOffset = Int(b[80]) | Int(b[81]) << 8 | Int(b[82]) << 16 | Int(b[83]) << 24
        return SHA256.hash(data: v[(fatOffset << Int(b[108]))...]).map { String(format: "%02x", $0) }.joined()
    }

    static func fatVolumeHash(_ img: H.Image) throws -> String {
        let h = try #require(FileHandle(forReadingAtPath: "/dev/r\(img.disk)s1"))
        defer { try? h.close() }
        var v = Data()
        while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { v += d }
        let b = [UInt8](v.prefix(512))
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        let bps = u16(11), spc = Int(b[13]), reserved = u16(14), fats = Int(b[16]), fat32 = u16(22) == 0
        let fatEnd = reserved + fats * (fat32 ? u32(36) : u16(22))
        let root = (fat32 ? fatEnd + (u32(44) - 2) * spc : fatEnd) * bps
        if v[root + 11] == 0x08 { v.resetBytes(in: (root + 12)..<(root + 32)) }
        var sha = SHA256()
        if fat32 { sha.update(data: v[(u16(48) * bps)..<((u16(48) + 1) * bps)]) }
        sha.update(data: v[(reserved * bps)...])
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The FAT writer's output, byte for byte, for traces that work its directories hard. Each case has its own disk image,
/// so the cases run side by side.
@Suite struct FATWriterBytesTests {
    typealias H = HelperEntryTests
    typealias V = VolumeWriterTests

    /// The FAT writer's bytes for the seeded trace on each FAT type, measured before its directories got an index:
    /// the index must not change a byte. The clock is MACRUFUS_DEBUG_CLOCK's, in UTC (the time zone bias goes into
    /// FAT times).
    @Test(.enabled(if: H.helper != nil), arguments: [
        V.FATVariant(name: "FAT12", mb: 8, fs: V.fat16, clusterSize: 0, large: false,
                   sha256: "f8182cb8d6e9529196151765121c5174463ea1fa906d6837c338e3b9f5d0c09d"),
        V.FATVariant(name: "FAT16", mb: 32, fs: V.fat16, clusterSize: 0, large: false,
                   sha256: "852c33b44f7e4be8af798258054e72187b63100208a96899a772d366def2609e"),
        V.FATVariant(name: "FAT32", mb: 64, fs: V.fat32, clusterSize: 0, large: false,
                   sha256: "3917a9ceed0eb76056ce3ac7e7cfc2e814032a2adee05ea09fe141e1d8cd131f"),
        V.FATVariant(name: "Large FAT32", mb: 64, fs: V.fat32, clusterSize: 0, large: true,
                   sha256: "68625280f7d1cbcd7be871496f1959e5aaf1700442d2a0aa3cf061dd626701ed"),
    ])
    func fatTraceBytes(v: V.FATVariant) throws {
        #expect(Set(V.collide.map { FATNames.checksum(Array("Collide \($0).txt".utf16)) }).count == 1)
        let img = try H.attach(mb: v.mb)
        defer { img.eject() }
        let job = try V.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        let (_, o) = try H.run(H.helper!, ["--fsformat", job, img.disk, "mbr", "\(v.fs)", "\(v.clusterSize)", "TEST", "1",
                                          v.large ? "1" : "0"])
        try #require(V.code(o) == 0)
        let t = V.fatTrace(ops: 700, seed: 0x4641_5452_4143_4531)
        #expect(try V.replay(img, v.fs, t, job: job, env: ["MACRUFUS_DEBUG_CLOCK": "1700000000,0.7", "TZ": "UTC"]) == 0)
        #expect(try V.fsck(img, v.fs) == 0)
        #expect(try V.fatVolumeHash(img) == v.sha256)
    }

    /// A directory another system wrote can hold long name entries that belong to no entry (a broken checksum, a set
    /// whose first entry was deleted) and a used slot past the end marker. Entries added and deleted next to them
    /// must read as a parse of the whole directory reads them; the hash was measured before the directory index.
    @Test(.enabled(if: H.helper != nil)) func fatForeignDirectory() throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try V.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try V.format(img, V.fat32, job: job)
        let env = ["MACRUFUS_DEBUG_CLOCK": "1700000000,0.7", "TZ": "UTC"]
        let a = H.pattern(700, seed: 21), b = H.pattern(300, seed: 22)
        var t = V.Trace()
        for dir in ["odd", "clean"] {
            t.lines.append("D\t\(dir)")
            for k in 1...8 { t.file("\(dir)/\(dir.capitalized) file number \(k).txt", a) }
        }
        #expect(try V.replay(img, V.fat32, t, job: job, env: env) == 0)

        // Each directory (512-byte clusters): ".", "..", then 8 sets of 2 long name entries and a short entry
        let dev = "/dev/r\(img.disk)s1"
        let r = try #require(FileHandle(forReadingAtPath: dev))
        let boot = [UInt8](try #require(try r.read(upToCount: 512)))
        func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        let bps = u16(boot, 11), spc = Int(boot[13]), reserved = u16(boot, 14), fats = Int(boot[16])
        let fatSize = u16(boot, 36) | u16(boot, 38) << 16
        let cb = bps * spc, data = (reserved + fats * fatSize) * bps
        try r.seek(toOffset: UInt64(reserved * bps))
        let fat = [UInt8](try #require(try r.read(upToCount: fatSize * bps)))
        func chain(_ c: Int) -> [Int] {
            var out: [Int] = [], c = c
            while c >= 2 && c < 0x0FFF_FFF8 { out.append(c); c = u16(fat, c * 4) | (u16(fat, c * 4 + 2) & 0x0FFF) << 16 }
            return out
        }
        func read(_ ch: [Int]) throws -> [UInt8] {
            var out: [UInt8] = []
            for c in ch { try r.seek(toOffset: UInt64(data + (c - 2) * cb)); out += try #require(try r.read(upToCount: cb)) }
            return out
        }
        let root = try read(chain(u16(boot, 44) | u16(boot, 46) << 16))
        let w = try #require(FileHandle(forWritingAtPath: dev))
        let end = 2 + 8 * 3
        for (name, short) in [("odd", "ODD        "), ("clean", "CLEAN      ")] {
            let e = try #require(stride(from: 0, to: root.count, by: 32).first { Array(root[$0..<$0 + 11]) == Array(short.utf8) })
            let ch = chain(u16(root, e + 26) | u16(root, e + 20) << 16)
            var d = try read(ch)
            try #require(ch.count == 2 && d[end * 32] == 0 && d[(end - 1) * 32 + 11] == 0x20)
            if name == "odd" {
                for s in 5..<7 { d[s * 32 + 13] ^= 0x55 }     // file 2: its long name entries' checksum no longer matches
                d[11 * 32] = 0xE5                             // file 4: its first long name entry deleted
            }
            var ghost = [UInt8](repeating: 0, count: 32)
            ghost.replaceSubrange(0..<11, with: Array("GHOST   TXT".utf8))
            ghost[11] = 0x20
            d.replaceSubrange((end + 2) * 32..<(end + 3) * 32, with: ghost)
            for (i, c) in ch.enumerated() {
                try w.seek(toOffset: UInt64(data + (c - 2) * cb))
                try w.write(contentsOf: Data(d[i * cb..<(i + 1) * cb]))
            }
        }
        try w.close()
        try r.close()

        var t2 = V.Trace()
        t2.lines += ["Q\todd/ODDFIL~2.TXT", "R\todd/ODDFIL~2.TXT\todd/Renamed two.txt", "Q\todd/Odd file number 4.txt",
                     "Q\todd/ODDFIL~4.TXT", "X\todd/Odd file number 6.txt", "X\tclean/Clean file number 6.txt"]
        for dir in ["odd", "clean"] {
            for k in 1...3 { t2.file("\(dir)/new \(k)", b) }
            t2.lines.append("Q\t\(dir)/GHOST.TXT")
            t2.file("\(dir)/ghost.txt", b)
            for k in 4..<30 { t2.file("\(dir)/new file with a longer name \(k).dat", b) }
            t2.lines += ["X\t\(dir)/new 2",
                         "R\t\(dir)/\(dir.capitalized) file number 7.txt\t\(dir)/\(dir.uppercased()) FILE NUMBER 7.TXT"]
            for k in 30..<40 { t2.file("\(dir)/n\(k).txt", a) }
        }
        t2.lines.append("X\todd/ODDFIL~4.TXT")
        t2.file("odd/last.txt", a)
        #expect(try V.replay(img, V.fat32, t2, job: job, env: env) == 0)
        #expect(try V.cat(img, V.fat32, "odd/Renamed two.txt", job: job) == a)
        #expect(try V.cat(img, V.fat32, "odd/ghost.txt", job: job) == b)
        #expect(try V.cat(img, V.fat32, "clean/GHOST.TXT", job: job) == b)
        let sha = try V.fatVolumeHash(img)
        #expect(sha == "0bf7618b7e93a6fa373e592c00a15aa49a5645c68bf15390f0209ff8f428864e")
    }
}

/// The exFAT writer's output, byte for byte, for the seeded trace without its short name part: many files in one
/// directory, deletes, names created again, renames (case only, to another directory, of directories), overwrites.
/// The hash was measured before the directories got a name index: the index must not change a byte.
@Suite struct ExFATWriterBytesTests {
    typealias H = HelperEntryTests
    typealias V = VolumeWriterTests

    @Test(.enabled(if: H.helper != nil)) func exfatTraceBytes() throws {
        let img = try H.attach(mb: 64)
        defer { img.eject() }
        let job = try V.tempDir()
        defer { try? FileManager.default.removeItem(atPath: job) }
        try V.format(img, V.exfat, job: job)
        let t = V.fatTrace(ops: 1500, seed: 0x4558_4641_5452_4143, shortNames: false)
        #expect(try V.replay(img, V.exfat, t, job: job, env: ["MACRUFUS_DEBUG_CLOCK": "1700000000,0.7", "TZ": "UTC"]) == 0)
        #expect(try V.fsck(img, V.exfat) == 0)
        #expect(try V.exfatVolumeHash(img) == "d0e2c27d996bd569a28c2e64f5e9e4caee184985ec1ee856eb834cc1e614c911")
    }
}
