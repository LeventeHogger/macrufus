import Foundation
import Testing
@testable import RufusCore

/// compact.exe /u bootmgr* efi/boot/*.efi, as Rufus runs it after extracting to a compressed NTFS volume (iso.c).
@Suite struct CompactTests {
    final class Target: ISOExtractTarget {
        var dirs: [String: [(name: String, hidden: Bool)]]
        var compressed: Set<String>
        init(dirs: [String: [(name: String, hidden: Bool)]], compressed: Set<String>) {
            self.dirs = dirs; self.compressed = compressed
        }
        var displayRoot: String { "/Volumes/T" }
        func makeDirectory(_ rel: String) throws {}
        func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink { fatalError() }
        func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {}
        func exists(_ rel: String) -> Bool { false }
        func remove(_ rel: String) throws {}
        func rename(_ from: String, _ to: String) throws {}
        func readFile(_ rel: String) throws -> Data? { nil }
        func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {}
        func listDirectory(_ rel: String) -> [(name: String, hidden: Bool)]? { dirs[rel] }
        func uncompress(_ rel: String) throws -> Bool { compressed.remove(rel) != nil }
    }

    static func files(_ compressed: Set<String>) -> Target {
        Target(dirs: ["": [("bootmgr.efi", false), ("bootmgr", false), ("._bootmgr", true), ("setup.exe", false)],
                      "efi/boot": [("bootx64.efi", false), ("._bootx64.efi", true), ("grub.cfg", false)]],
               compressed: compressed)
    }

    @Test func uncompressesTheBootFilesLikeCompact() {
        // WinPE: the three boot files listed, the hidden ._bootx64.efi uncompressed and counted but not listed
        let t = Self.files(["bootmgr", "bootmgr.efi", "setup.exe", "efi/boot/bootx64.efi", "efi/boot/._bootx64.efi"])
        let out = RufusISO.compactUncompress(t, ["bootmgr*", "efi/boot/*.efi"], display: { "/Volumes/T/" + $0 })
        #expect(out == """

             Uncompressing files in /Volumes/T/

            bootmgr [OK]
            bootmgr.efi [OK]

             Uncompressing files in /Volumes/T/efi/boot/

            bootx64.efi [OK]

            4 files within 2 directories were uncompressed.

            """)
        #expect(t.compressed == ["setup.exe"])
    }

    @Test func nothingCompressed() {
        // WinPE, 8 KB clusters (compression could not be enabled)
        let out = RufusISO.compactUncompress(Self.files([]), ["bootmgr*", "efi/boot/*.efi"], display: { "/" + $0 })
        #expect(out == "\n Uncompressing files in /\n\n\n Uncompressing files in /efi/boot/\n\n\n"
                + "0 files within 2 directories were uncompressed.\n")
    }

    @Test func wildcards() {
        #expect(RufusISO.wildcardMatch("bootmgr*", "BOOTMGR"))
        #expect(RufusISO.wildcardMatch("bootmgr*", "bootmgr.efi"))
        #expect(!RufusISO.wildcardMatch("bootmgr*", "._bootmgr"))
        #expect(RufusISO.wildcardMatch("*.efi", "BOOTX64.EFI"))
        #expect(!RufusISO.wildcardMatch("*.efi", "grub.cfg"))
        #expect(RufusISO.wildcardMatch("boot?64.efi", "bootx64.efi"))
    }
}
