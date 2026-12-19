import Foundation
import Testing
@testable import RufusCore

@Suite struct CRC {
    @Test func knownVector() {
        #expect(CRC32.checksum(Array("123456789".utf8)) == 0xCBF4_3926)
    }
}

@Suite struct Layout {
    // 32 GiB stick, 512 B sectors
    let size: UInt64 = 32 * GB

    func plan(_ style: PartitionStyle, fs: FileSystemType, extra: RufusPartitionPlan.Extra, cluster: UInt64) throws
        -> RufusPartitionPlan {
        try RufusPartitionPlan.compute(style: style, fileSystem: fs, bootable: !extra.isEmpty, extra: extra,
                                       diskSize: size, sectorSize: 512, clusterSize: cluster, oldBIOSFixes: false,
                                       writeAsESP: false, persistenceSize: 0, uefiNTFSSize: extra.isEmpty ? 0 : 1 * MB)
    }

    @Test func gptFat32MatchesRufus() throws {
        let l = try plan(.gpt, fs: .fat32, extra: [], cluster: 32 * KB)
        #expect(l.partitions.count == 1)
        #expect(l.main.offset == MB)
        // backup GPT (33 sectors) is kept free, size aligned to track and cluster
        #expect(l.main.offset + l.main.size <= size - 33 * 512)
        #expect(l.main.size % (32 * KB) == 0)
        // Values verified against Rufus on Windows (start 2048, last LBA 67108799)
        #expect(l.main.offset / 512 == 2048)
        #expect((l.main.offset + l.main.size) / 512 - 1 == 67_108_799)
    }

    @Test func uefiNTFSAtTheEnd() throws {
        let l = try plan(.mbr, fs: .exfat, extra: .uefiNTFS, cluster: 128 * KB)
        let u = l.partitions[try #require(l.uefiNTFSIndex)]
        #expect(u.size % (63 * 512) == 0 && u.size >= MB)
        #expect(u.offset + u.size <= size)
        #expect(u.offset % (63 * 512) == 0)
        #expect(l.main.offset + l.main.size <= u.offset)
    }

    @Test func mbrEntries() throws {
        let l = try plan(.mbr, fs: .exfat, extra: .uefiNTFS, cluster: 128 * KB)
        let s = [UInt8](l.mbrSector(signature: 0x1234_5678))
        #expect(s.count == 512 && s[510] == 0x55 && s[511] == 0xAA)
        #expect(s[446] == 0x80 && s[446 + 4] == 0x07)          // exFAT, active
        #expect(s[462] == 0x00 && s[462 + 4] == 0xEF)          // UEFI:NTFS, ESP type
        #expect(s[440..<444].elementsEqual([0x78, 0x56, 0x34, 0x12]))
        let fat = [UInt8](try plan(.mbr, fs: .fat32, extra: [], cluster: 0).mbrSector(signature: 1))
        #expect(fat[446] == 0x00 && fat[446 + 4] == 0x0C)
    }

    @Test func gptCRCsAreValid() throws {
        let l = try plan(.gpt, fs: .fat32, extra: [], cluster: 32 * KB)
        let (p, b) = l.gptAreas(diskGUID: UUID(), partGUIDs: [UUID()])
        let pri = [UInt8](p), bak = [UInt8](b)
        #expect(pri[446 + 4] == 0xEE)
        let hdr = Array(pri[512..<1024])
        #expect(Array(hdr[0..<8]) == Array("EFI PART".utf8))
        func u32(_ a: [UInt8], _ o: Int) -> UInt32 { a[o..<o + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        var h = Array(hdr[0..<92]); h.replaceSubrange(16..<20, with: [0, 0, 0, 0])
        #expect(CRC32.checksum(h) == u32(hdr, 16))
        #expect(CRC32.checksum(Array(pri[1024..<1024 + 128 * 128])) == u32(hdr, 88))
        // backup header is the last sector of the backup area
        let bh = Array(bak[bak.count - 512..<bak.count])
        #expect(Array(bh[0..<8]) == Array("EFI PART".utf8))
        #expect(u32(bh, 88) == u32(hdr, 88))
    }
}

@Suite struct Labels {
    @Test func fat() {
        #expect(sanitizedFATLabel("ccsa_x64fre_hu-hu") == "CCSA_X64FRE")
        #expect(sanitizedFATLabel("a*b?c") == "ABC")
    }
}

@Suite struct UnattendXML {
    let loc = LocaleInfo(timeZone: "Central Europe Standard Time", inputLocale: "0000040e", systemLocale: "hu-HU",
                         userLocale: "hu-HU", uiLanguage: "hu-HU", uiLanguageFallback: "en-US")

    @Test func usernames() {
        #expect(Unattend.sanitizeUsername("rendszergazda") == nil)
        // stricmp() folds ASCII letters only
        #expect(Unattend.sanitizeUsername("ADMINISTRATOR") == nil && Unattend.sanitizeUsername("administratör") == nil)
        #expect(Unattend.sanitizeUsername("ADMINISTRATÖR") == "ADMINISTRATÖR")
        #expect(Unattend.sanitizeUsername("  User ") == "User")
        // parser.c trim() removes the ASCII white space only (isspaceU() on bytes)
        #expect(Unattend.sanitizeUsername("\t\r\n User\u{0B}\u{0C} ") == "User")
        #expect(Unattend.sanitizeUsername(" \u{00A0}User\u{3000} ") == "\u{00A0}User\u{3000}")
        #expect(Unattend.sanitizeUsername("   ") == "")
        #expect(Unattend.sanitizeUsername("") == "")
        #expect(Unattend.sanitizeUsername("a:b") == "a_b")
    }

    /// InputLocale is a KLID, the format of HKCU\Keyboard Layout\Preload\1 that wue.c copies
    @Test func inputLocaleIsAKLID() {
        #expect(WindowsLocale.inputLocale("hu-HU") == "0000040e")
        #expect(WindowsLocale.inputLocale("en-US") == "00000409")
    }

    /// The log lines of CreateUnattendXml() (wue.c:125-130, 343-360): the heading, no warning for an empty user
    /// name, a warning for a sanitized one, and no answer file for an unknown architecture or no options
    @Test func logLines() throws {
        var log: [String] = []
        _ = try #require(Unattend.create(arch: 2, flags: [.setUser, .noDataCollection], username: " Jo:e ", editionIndex: 1,
                                         uiLanguage: { "en-US" }, locale: nil, log: { log.append($0) }))
        #expect(log == ["Selected Windows User Experience options:", "• Disable data collection",
                        "• Use 'Jo_e' for local account name",
                        "WARNING: Local account name 'Jo:e' contained unallowed characters and has been sanitized"])
        log = []
        let x = try #require(Unattend.create(arch: 4, flags: [.setUser], username: "  ", editionIndex: 1, uiLanguage: { "en-US" },
                                             locale: nil, log: { log.append($0) }))
        #expect(log == ["Selected Windows User Experience options:"] && !x.contains("UserAccounts") && x.contains("\"arm64\""))
        log = []
        _ = Unattend.create(arch: 2, flags: [.setUser], username: "Guest", editionIndex: 1, uiLanguage: { "en-US" }, locale: nil,
                            log: { log.append($0) })
        #expect(log.last == "WARNING: 'Guest' is not allowed as local account name - Option ignored")
        for (a, f) in [(0, WUE.noDataCollection), (5, .noDataCollection), (2, [])] {
            log = []
            #expect(Unattend.create(arch: a, flags: f, username: "", editionIndex: 1, uiLanguage: { "en-US" }, locale: nil,
                                    log: { log.append($0) }) == nil)
            #expect(log == ["Note: No Windows User Experience options selected"])
        }
        #expect(Unattend.efiArch(0x09) == 2 && Unattend.efiArch(0x11) == 3 && Unattend.efiArch(0x05) == 1 && Unattend.efiArch(0) == 0)
    }

    /// The silent install disk layout keeps Rufus' trailing spaces (wue.c:182,195-196), and the UI language comes
    /// from GetUILanguage() only for a silent install
    @Test func silentInstallLayout() throws {
        var asked = 0
        let x = try #require(Unattend.create(arch: 2, flags: [.silentInstall], username: "", editionIndex: 3,
                                             uiLanguage: { asked += 1; return "hu-HU" }, locale: nil))
        #expect(x.contains("          <DiskID>1</DiskID> \n") && x.contains("          <DiskID>0</DiskID> \n"))
        #expect(x.contains("          <WillWipeDisk>true</WillWipeDisk> \n") && x.contains("<UILanguage>hu-HU</UILanguage>"))
        #expect(x.contains("              <Value>3</Value>\n") && asked == 1)
        _ = Unattend.create(arch: 2, flags: [.noDataCollection], username: "", editionIndex: 1,
                            uiLanguage: { asked += 1; return "" }, locale: nil)
        #expect(asked == 1)
    }

    /// GetUILanguage(): boot.wim image 2's first language
    @Test(.enabled(if: Fixture.mkisofs != nil)) func uiLanguageFromBootWim() throws {
        let xml = "<WIM><IMAGE INDEX=\"1\"><WINDOWS><LANGUAGES><LANGUAGE>de-DE</LANGUAGE></LANGUAGES></WINDOWS></IMAGE>" +
            "<IMAGE INDEX=\"2\"><WINDOWS><LANGUAGES><LANGUAGE>hu-HU</LANGUAGE><LANGUAGE>en-US</LANGUAGE></LANGUAGES></WINDOWS></IMAGE></WIM>"
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let iso = try Fixture.mkiso("uilang", ["sources/boot.wim": Fixture.wim(xml: xml, images: 2)], label: "UILANG", in: dir)
        var log: [String] = []
        #expect(Unattend.uiLanguage(imagePath: iso, log: { log.append($0) }) == "hu-HU" && log.isEmpty)
        let none = try Fixture.mkiso("uilang-none", ["readme.txt": Data()], label: "UILANG", in: dir)
        #expect(Unattend.uiLanguage(imagePath: none, log: { log.append($0) }) == "en-US")
        #expect(log.count == 1 && log[0].hasPrefix("Could not open WIM: Error "))
    }

    @Test(arguments: [WUE.defaultSelection, [.secureBootTPMMinRAM], [.noOnlineAccount, .setUser, .duplicateLocale, .noDataCollection,
                                                                 .disableBitLocker, .qolEnhancements, .silentInstall]])
    func wellFormed(_ f: WUE) throws {
        let xml = try #require(Unattend.create(arch: 2, flags: f, username: "User", editionIndex: 1,
                                               uiLanguage: { "hu-HU" }, locale: loc))
        let doc = try XMLDocument(xmlString: xml)
        #expect(doc.rootElement()?.name == "unattend")
        if f.contains(.secureBootTPMMinRAM) {
            #expect(xml.contains("BypassTPMCheck") && xml.contains("pass=\"windowsPE\""))
        }
        if f.contains(.setUser) { #expect(xml.contains("<Name>User</Name>")) }
        if f.contains(.duplicateLocale) { #expect(xml.contains("Central Europe Standard Time") && xml.contains("0000040e")) }
    }

    @Test func emptyFlags() { #expect(Unattend.create(arch: 2, flags: [], username: "", editionIndex: 1, uiLanguage: { "en-US" }, locale: nil) == nil) }

    /// wue.c ApplyWindowsCustomization() once the LabConfig keys are in the offline hive: with only the bypass in
    /// the windowsPE pass, replace_in_token_data(…, "<settings", "windowsPE", "disabled", FALSE) disables the pass.
    @Test func disableWindowsPEPass() throws {
        let xml = try #require(Unattend.create(arch: 2, flags: [.secureBootTPMMinRAM, .noDataCollection], username: "",
                                               editionIndex: 1, uiLanguage: { "en-US" }, locale: nil))
        let r = try #require(Unattend.replaceInTokenData(xml, token: "<settings", src: "windowsPE", rep: "disabled"))
        #expect(r.contains("  <settings pass=\"disabled\">\n") && !r.contains("pass=\"windowsPE\""))
        #expect(r.contains(Unattend.bypassSection))          // the commands stay, in a pass Setup never runs
        #expect(r.count == xml.count - "windowsPE".count + "disabled".count)
        _ = try XMLDocument(xmlString: r)
    }

    /// With other windowsPE data (silent install), removable_section is cut out instead.
    @Test func removeBypassSection() throws {
        let xml = try #require(Unattend.create(arch: 2, flags: [.secureBootTPMMinRAM, .silentInstall], username: "",
                                               editionIndex: 1, uiLanguage: { "en-US" }, locale: nil))
        let r = try #require(Unattend.removingBypassSection(xml))
        #expect(!r.contains("RunSynchronous") && !r.contains("LabConfig") && r.contains("pass=\"windowsPE\""))
        #expect(r.count == xml.count - Unattend.bypassSection.count)
        _ = try XMLDocument(xmlString: r)
        #expect(Unattend.removingBypassSection(r) == nil)
    }

    /// parser.c replace_in_token_data(): token match is case-insensitive and needs trailing whitespace, src is
    /// case-sensitive, at most 4 replacements per line, other lines untouched.
    @Test func replaceInTokenData() {
        let t = "a\n\t<SETTINGS\tx x x x x x\n<settingsx x\n<settings X\nend"
        #expect(Unattend.replaceInTokenData(t, token: "<settings", src: "x", rep: "y")
                == "a\n\t<SETTINGS\ty y y y x x\n<settingsx x\n<settings X\nend")
        #expect(Unattend.replaceInTokenData("a\n", token: "<settings", src: "x", rep: "y") == nil)
        #expect(Unattend.replaceInTokenData("<settings x\n", token: "<settings", src: "x", rep: "y") == "<settings y\n")
    }
}

/// Writes a sample answer file for the end-to-end helper tests (only when MACRUFUS_XML_OUT is set).
@Test(.enabled(if: ProcessInfo.processInfo.environment["MACRUFUS_XML_OUT"] != nil))
func writeSampleUnattend() throws {
    let loc = LocaleInfo(timeZone: "Central Europe Standard Time", inputLocale: "0000040e", systemLocale: "hu-HU",
                         userLocale: "hu-HU", uiLanguage: "hu-HU", uiLanguageFallback: "en-US")
    // MACRUFUS_XML_FLAGS=<UNATTEND_* bits> overrides the default selection below
    let f = ProcessInfo.processInfo.environment["MACRUFUS_XML_FLAGS"].flatMap { Int($0) }.map(WUE.init(rawValue:))
        ?? [.secureBootTPMMinRAM, .noOnlineAccount, .offlineInternalDrives, .setUser, .duplicateLocale, .noDataCollection]
    let xml = try #require(Unattend.create(arch: 2, flags: f, username: "User", editionIndex: 1, uiLanguage: { "hu-HU" }, locale: loc))
    try xml.write(toFile: ProcessInfo.processInfo.environment["MACRUFUS_XML_OUT"]!, atomically: true, encoding: .utf8)
}

@Suite struct RufusPorts {
    @Test func validLabel() {
        #expect(sanitizedFATLabel("CCCOMA_X64FRE_HU-HU_DV9") == "CCCOMA_X64F")
        #expect(sanitizedFATLabel("win.11 [x]") == "WIN_11 X")
        #expect(sanitizedFATLabel("ÁÉÍ", diskSize: 16 * GB) == "16 GB")
        #expect(sanitizedFATLabel("Ő.Ű", diskSize: 7_900_000_000) == "7_4 GB")
        // format.c:321, logged only when the size label replaces it
        var lines: [String] = []
        #expect(sanitizedFATLabel("Ő.Ű", diskSize: 7_900_000_000, log: { lines.append($0) }) == "7_4 GB")
        #expect(sanitizedFATLabel("WIN_11", diskSize: 7_900_000_000, log: { lines.append($0) }) == "WIN_11")
        #expect(lines == ["FAT label is mostly underscores. Using '7_4 GB' label instead."])
    }

    /// ToValidLabel() works on the first MAX_LABEL_SIZE (32) UTF-16 units of the label (Rufus f8f810e, after 4.16)
    @Test func validLabelSize() {
        // 30 unauthorized characters, then "ABC": only "AB" is within the first 32 units
        #expect(sanitizedFATLabel(String(repeating: "*", count: 30) + "ABC") == "AB")
        #expect(sanitizedFATLabel(String(repeating: "?", count: 32) + "ABC") == "")
        #expect(sanitizedNTFSLabel(String(repeating: "a", count: 31) + ".b") == String(repeating: "a", count: 31) + "_")
        // A surrogate pair is not cut in half: 31 units and a pair make 31
        #expect(sanitizedNTFSLabel(String(repeating: "a", count: 31) + "😀") == String(repeating: "a", count: 31))
        #expect(sanitizedNTFSLabel(String(repeating: "a", count: 30) + "😀") == String(repeating: "a", count: 30) + "😀")
        // A one character label gets the whole size label ("é" used to give "7_")
        #expect(sanitizedFATLabel("é", diskSize: 7_900_000_000) == "7_4 GB")
    }

    /// FormatThread()'s label buffer: 96 UTF-16 units from the edit control, 96 bytes of UTF-8, " (SILENT)" as it fits
    @Test func formatThreadLabelBuffer() {
        #expect(RufusConst.maxLabelSize == 32 && RufusConst.labelBufferSize == 97)
        #expect(formatThreadLabel("Win 11", appendSilent: false) == "Win 11")
        #expect(formatThreadLabel("Win 11", appendSilent: true) == "Win 11 (SILENT)")
        #expect(formatThreadLabel("Win 11 (SILENT)", appendSilent: true) == "Win 11 (SILENT)")
        #expect(formatThreadLabel(String(repeating: "a", count: 200), appendSilent: false).utf8.count == 96)
        #expect(formatThreadLabel(String(repeating: "a", count: 90), appendSilent: true) == String(repeating: "a", count: 90) + " (SILE")
        // Three bytes a character: 32 characters fill the buffer, the 33rd does not fit and is not cut in half
        #expect(formatThreadLabel(String(repeating: "中", count: 40), appendSilent: false) == String(repeating: "中", count: 32))
    }
    @Test func sizes() {
        #expect(rufusSize(16 * GB, fakeUnits: true) == "17 GB")
        #expect(rufusSize(15_518_924_800, fakeUnits: true) == "16 GB")
        #expect(rufusSize(7_751_073_792, fakeUnits: true) == "7.8GB")
        #expect(rufusSize(512, fakeUnits: false) == "512 bytes")
        #expect(rufusSize(5_627_738_112, fakeUnits: false) == "5.2 GB")
    }
}

@Suite struct ShellStream {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    // The last line without a line break, and output still in the pipe when the tool exits, are delivered
    @Test func deliversEverything() throws {
        let l = Lines()
        try Shell.stream("/bin/sh", ["-c", "printf 'a\\nb\\rc'"], onLine: l.add)
        #expect(l.all == ["a", "b", "c"])
        let m = Lines()
        try Shell.stream("/bin/sh", ["-c", "seq 1 50000; printf end"], onLine: m.add)
        #expect(m.all.count == 50001 && m.all.last == "end")
        let n = Lines()
        #expect {
            try Shell.stream("/bin/sh", ["-c", "echo one; printf 'failed: last'; exit 3"], onLine: n.add)
        } throws: { ($0 as? ShellError)?.status == 3 && ($0 as? ShellError)?.output == "one\nfailed: last\n" }
        #expect(n.all == ["one", "failed: last"])
    }
}
