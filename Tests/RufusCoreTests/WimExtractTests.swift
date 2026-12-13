import CNTFS3G
import CWimlib
import Foundation
import Testing
@testable import RufusCore

/// What the helper does with files it extracts from boot.wim (wue.c ApplyWindowsCustomization()): wimlib turns
/// symbolic link reparse points into real links, so they are read and replaced without following one; and the
/// replaced SYSTEM hive keeps the descriptor and attributes it had, as Rufus' extract-with-ACLs and capture keep them.
@Suite(.serialized) struct WimExtractTests {
    static func scratch() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("wimextract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func extractedFileIsNeverFollowed() throws {
        let dir = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let victim = dir.appendingPathComponent("victim").path
        try Data("secret".utf8).write(to: URL(fileURLWithPath: victim))
        let link = dir.appendingPathComponent("SYSTEM").path
        #expect(symlink(victim, link) == 0)
        #expect(throws: ISOTargetError.self) { try WimExtractedFile.read(link) }
        // Replaced: the link becomes a file of its own, the file it named is not written
        try WimExtractedFile.replace(link, with: Data("hive".utf8))
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "secret")
        #expect(try WimExtractedFile.read(link) == Data("hive".utf8))
        var st = stat()
        #expect(lstat(link, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_mode & 0o777 == 0o644)
        #expect((try FileManager.default.contentsOfDirectory(atPath: dir.path)).sorted() == ["SYSTEM", "victim"])

        // Not a regular file, or larger than allowed
        let sub = dir.appendingPathComponent("sub").path
        #expect(mkdir(sub, 0o755) == 0)
        #expect(throws: ISOTargetError.self) { try WimExtractedFile.read(sub) }
        let fifo = dir.appendingPathComponent("fifo").path
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(throws: ISOTargetError.self) { try WimExtractedFile.read(fifo) }
        let big = dir.appendingPathComponent("big").path
        #expect(FileManager.default.createFile(atPath: big, contents: nil))
        #expect(truncate(big, 4097) == 0)
        #expect(throws: ISOTargetError.self) { try WimExtractedFile.read(big, maxSize: 4096) }
        #expect(try WimExtractedFile.read(big, maxSize: 4097).count == 4097)
        // A directory where the file was is not replaced
        #expect(throws: ISOTargetError.self) { try WimExtractedFile.replace(sub, with: Data()) }
    }

    /// A WIM of `dir` (UNIX capture) or of an NTFS volume image (`ntfs`)
    static func makeWim(_ source: String, ntfs: Bool, to path: String) throws {
        _ = try? WimFile(path)       // wimlib_global_init() as WimFile does it
        var w: OpaquePointer?
        #expect(wimlib_create_new_wim(WIMLIB_COMPRESSION_TYPE_NONE, &w) == 0)
        let wim = try #require(w)
        defer { wimlib_free(wim) }
        #expect(wimlib_add_image(wim, source, "img", nil, ntfs ? Int32(WIMLIB_ADD_FLAG_NTFS) : 0) == 0)
        #expect(wimlib_write(wim, path, WIMLIB_ALL_IMAGES, 0, 0) == 0)
    }

    struct Entry { var attributes: UInt32; var sd: [UInt8] }

    static func entry(_ wim: String, _ path: String) throws -> Entry? {
        var w: OpaquePointer?
        #expect(wimlib_open_wim(wim, 0, &w) == 0)
        let h = try #require(w)
        defer { wimlib_free(h) }
        final class Box { var e: Entry? }
        let box = Box()
        let r = wimlib_iterate_dir_tree(h, 1, path, 0, { d, ctx in
            guard let d, let ctx else { return 0 }
            let sd = d.pointee.security_descriptor.map { Array(UnsafeRawBufferPointer(start: $0, count: d.pointee.security_descriptor_size)) } ?? []
            Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().e = Entry(attributes: d.pointee.attributes, sd: sd)
            return 0
        }, Unmanaged.passUnretained(box).toOpaque())
        return r == 0 ? box.e : nil
    }

    // Paths in boot.wim are looked up case-insensitively, as wimlib's Windows build does for Rufus
    @Test func wimPathsAreCaseInsensitive() throws {
        let dir = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("Windows/System32/config"), withIntermediateDirectories: true)
        try Data("regf".utf8).write(to: src.appendingPathComponent("Windows/System32/config/SYSTEM"))
        let path = dir.appendingPathComponent("t.wim").path
        try Self.makeWim(src.path, ntfs: false, to: path)
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try WimFile(path).extractPaths(image: 1, target: out.path, paths: ["/windows/system32/CONFIG/system"],
                                      flags: WimFlags.extractNoPreserveDirStructure)
        #expect(try WimExtractedFile.read(out.appendingPathComponent("system").path) == Data("regf".utf8))
    }

    // The SYSTEM hive added back to boot.wim keeps its security descriptor and attributes (the UNIX capture has
    // neither): a file captured from an NTFS volume, replaced by a local file
    @Test func replacedFileKeepsDescriptorAndAttributes() throws {
        let dir = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (img, _) = try NTFSWriteTests.volume()
        defer { try? FileManager.default.removeItem(atPath: img) }
        let v = try #require(mr_ntfs_mount(img, 0))
        let f = try #require(mr_ntfs_create(v, "SYSTEM", 0))
        #expect([UInt8](repeating: 0x41, count: 100).withUnsafeBytes { mr_ntfs_write(f, $0.baseAddress, 100) } == 100)
        #expect(mr_ntfs_close(f) == 0)
        #expect(mr_ntfs_set_create_attributes(v, "SYSTEM", 0x20) == 0)      // FILE_ATTRIBUTE_ARCHIVE
        #expect(mr_ntfs_umount(v) == 0)
        let path = dir.appendingPathComponent("boot.wim").path
        try Self.makeWim(img, ntfs: true, to: path)
        let before = try #require(try Self.entry(path, "/SYSTEM"))
        #expect(before.sd.count > 0)
        #expect(before.attributes & 0x20 != 0)

        let local = dir.appendingPathComponent("SYSTEM").path
        try Data("new hive".utf8).write(to: URL(fileURLWithPath: local))
        let xml = dir.appendingPathComponent("unattend.xml").path
        try Data("<unattend/>".utf8).write(to: URL(fileURLWithPath: xml))
        let w = try WimFile(path, write: true)
        try w.addFiles(image: 1, [(local, "/system"), (xml, "/Autounattend.xml")])
        try w.overwrite(flags: 0)
        let after = try #require(try Self.entry(path, "/SYSTEM"))
        #expect(after.sd == before.sd && after.attributes == before.attributes)
        // A new file has neither (MacRufus deviation: Rufus' capture gives it its temporary file's)
        let added = try #require(try Self.entry(path, "/Autounattend.xml"))
        #expect(added.sd.count == 0)
        #expect(added.attributes == 0x80)
    }
}
