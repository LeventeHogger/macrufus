import Foundation
import Testing
import CWimlib
@testable import RufusCore

/// Rufus' wimlib patch (wim.c open_iso_wim_file()): wimlib reads "image|path" inside the ISO through libcdio. The
/// helper used to read the WIM through a macOS mount of the ISO, where cd9660 shows a multi-extent install.wim as a
/// 4 GB file listed once per extent and follows Rock Ridge symbolic links.
@Suite struct WimInsideISOTests {
    /// A real WIM (wimlib capture) of `files`.
    static func makeWIM(_ files: [String: Data], at path: String, in dir: URL) throws {
        let src = try Fixture.tree("wimsrc", files, in: dir)
        // wimlib_global_init() as WimFile does it: the first call fixes the default case sensitivity for the
        // process, and a direct wimlib call would leave WimExtractTests' lookups case-sensitive
        _ = try? WimFile(path)
        var w: OpaquePointer?
        #expect(wimlib_create_new_wim(WIMLIB_COMPRESSION_TYPE_LZX, &w) == 0)
        defer { wimlib_free(w) }
        #expect(wimlib_add_image(w, src.path, "test", nil, 0) == 0)
        #expect(wimlib_write(w, path, WIMLIB_ALL_IMAGES, 0, 0) == 0)
    }

    static let payload: [String: Data] = [
        "Windows/Boot/EFI/bootmgfw.efi": Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
        "readme.txt": Data("inside the wim\n".utf8),
    ]

    func check(_ iso: String, in dir: URL) throws {
        let wim = try WimFile(iso + "|/sources/install.wim")
        #expect(wim.imageCount == 1)
        let out = dir.appendingPathComponent("out-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try wim.extractPaths(image: 1, target: out.path, paths: ["/Windows/Boot/EFI/bootmgfw.efi"],
                             flags: WIMLIB_EXTRACT_FLAG_NO_PRESERVE_DIR_STRUCTURE)
        #expect(try Data(contentsOf: out.appendingPathComponent("bootmgfw.efi")) == Self.payload["Windows/Boot/EFI/bootmgfw.efi"])
        // WimSplitFile() reads the source through the same resolver
        try wim.split(to: out.appendingPathComponent("install.swm").path, partSize: 1 << 20, flags: 0)
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("install.swm").path))
        // A WIM inside an ISO is read-only, a missing one is an open error
        #expect(throws: WimError.self) { _ = try WimFile(iso + "|/sources/install.wim", write: true) }
        #expect(throws: WimError.self) { _ = try WimFile(iso + "|/sources/missing.wim") }
    }

    @Test(.enabled(if: Fixture.mkisofs != nil)) func iso9660() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let wim = dir.appendingPathComponent("install.wim").path
        try Self.makeWIM(Self.payload, at: wim, in: dir)
        let iso = try Fixture.mkiso("wimiso", ["sources/install.wim": try Data(contentsOf: URL(fileURLWithPath: wim))],
                                    label: "WIMISO", extra: ["-iso-level", "3", "-J"], in: dir)
        try check(iso, in: dir)
        // The ISO opened by the helper as the user is handed over as /dev/fd/N
        let fd = open(iso, O_RDONLY)
        defer { close(fd) }
        try check("/dev/fd/\(fd)", in: dir)
    }

    /// An ISO9660-only image whose install.wim is larger than 4 GB, so two directory records (ISO_MULTIEXTENT): the
    /// small ISO mkisofs writes, with the WIM's record split in two extents and the image extended sparsely (the
    /// WIM is the real one followed by zeros; nothing past the real data is written to disk).
    static func multiExtentISO(in dir: URL) throws -> (iso: String, size: UInt64) {
        let wimPath = dir.appendingPathComponent("install.wim").path
        try makeWIM(payload, at: wimPath, in: dir)
        let iso = try Fixture.mkiso("multi", ["sources/install.wim": try Data(contentsOf: URL(fileURLWithPath: wimPath))],
                                    label: "MULTI", extra: ["-iso-level", "3"], in: dir)
        var d = try Data(contentsOf: URL(fileURLWithPath: iso))
        func le32(_ o: Int) -> UInt32 { UInt32(d[o]) | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) << 16 | UInt32(d[o + 3]) << 24 }
        func put(_ o: Int, _ v: UInt32) {
            for i in 0..<4 { d[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))); d[o + 7 - i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
        }
        func find(_ name: String, inSector lsn: UInt32) throws -> Int {
            var o = Int(lsn) * isoBlockSize
            let end = o + isoBlockSize
            while o < end, d[o] != 0 {
                let n = Int(d[o + 32])
                if String(decoding: d[(o + 33)..<(o + 33 + n)], as: UTF8.self) == name { return o }
                o += Int(d[o])
            }
            throw ISOTargetError("\(name) not found")
        }
        let pvd = 16 * isoBlockSize
        let sources = try find("SOURCES", inSector: le32(pvd + 156 + 2))
        let r = try find("INSTALL.WIM;1", inSector: le32(sources + 2))
        let len = Int(d[r]), lsn = le32(r + 2)
        let first: UInt32 = 0xFFFF_F800, second: UInt32 = 0x0800_0000
        var rec = d[r..<(r + len)]
        // The first record: multi-extent, 4 GB - 2 KB; the second continues right after it
        d[r + 25] |= 0x80
        put(r + 10, first)
        rec[rec.startIndex + 25] &= ~0x80
        d.insert(contentsOf: rec, at: r + len)
        d.removeSubrange((Int(le32(sources + 2)) * isoBlockSize + isoBlockSize)..<(Int(le32(sources + 2)) * isoBlockSize + isoBlockSize + len))
        put(r + len + 2, lsn + first / UInt32(isoBlockSize))
        put(r + len + 10, second)
        let blocks = UInt64(lsn) + (UInt64(first) + UInt64(second)) / UInt64(isoBlockSize) + 16
        put(pvd + 80, UInt32(blocks))
        try d.write(to: URL(fileURLWithPath: iso))
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: iso))
        try fh.truncate(atOffset: blocks * UInt64(isoBlockSize))
        try fh.close()
        return (iso, UInt64(first) + UInt64(second))
    }

    /// FAT32 target + ISO9660-only image with a multi-extent install.wim: the cd9660 mount the helper used to read
    /// it through showed 4294965248 bytes; libcdio sees the whole file, and wimlib reads and splits it.
    @Test(.enabled(if: Fixture.mkisofs != nil)) func multiExtent() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let (iso, size) = try Self.multiExtentISO(in: dir)
        #expect(ISOImage.fileSize(image: iso, path: "/sources/install.wim") == size)
        #expect(size > 1 << 32)
        try check(iso, in: dir)
        // The scan sees a file of 4 GB or more in /sources, so a FAT32 target gets install.swm parts
        let r = try RufusImageScan.scan(path: iso)
        #expect(r.has4GBFile == 0x11)
        var st = stat()
        #expect(stat(iso, &st) == 0 && UInt64(st.st_blocks) * 512 < 64 << 20)   // sparse
    }

    @Test func udf() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let wim = dir.appendingPathComponent("install.wim").path
        try Self.makeWIM(Self.payload, at: wim, in: dir)
        let iso = try Fixture.makehybrid("wimudf", ["sources/install.wim": try Data(contentsOf: URL(fileURLWithPath: wim))],
                                         label: "WIMUDF", udf: true, in: dir)
        try check(iso, in: dir)
    }
}
