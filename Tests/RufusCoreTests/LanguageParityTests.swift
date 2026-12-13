import Foundation
import Testing
@testable import RufusCore

/// Language handling against Rufus 4.16: the initial locale (rufus.c:3358, 3672-3676, 3754-3756,
/// localization.c get_locale_from_lcid/get_locale_from_name), the loc file attributes (parser.c
/// get_supported_locales), the default locale's dialog texts, sizes and the language menu (ui.c ShowLanguageMenu).
@Suite struct LanguageParityTests {
    static let file = LocalizationTests.file

    /// macOS UI language (first of Locale.preferredLanguages) → the Windows UI language Rufus would read
    /// (GetUserDefaultUILanguage) → the locale get_locale_from_lcid(lcid, TRUE) picks.
    static let table: [(tag: String, lcid: Int, name: String, locale: String)] = [
        ("en-US", 0x0409, "en-US", "en-US"),
        ("en-GB", 0x0809, "en-GB", "en-US"),
        ("en", 0x0409, "en-US", "en-US"),
        ("en-HU", 0x0409, "en-US", "en-US"),          // English UI, Hungarian region: no en-HU UI language
        ("en-150", 0x0409, "en-US", "en-US"),
        ("de-HU", 0x0407, "de-DE", "de-DE"),          // German UI, Hungarian region
        ("de-AT", 0x0C07, "de-AT", "de-DE"),
        ("hu-HU", 0x040E, "hu-HU", "hu-HU"),
        ("hu", 0x040E, "hu-HU", "hu-HU"),
        ("zh-Hans-CN", 0x0804, "zh-CN", "zh-CN"),
        ("zh-Hans", 0x0804, "zh-CN", "zh-CN"),
        ("zh-Hans-SG", 0x1004, "zh-SG", "zh-CN"),
        ("zh-Hans-HU", 0x0804, "zh-CN", "zh-CN"),
        ("zh-Hant-TW", 0x0404, "zh-TW", "zh-TW"),
        ("zh-Hant", 0x0404, "zh-TW", "zh-TW"),
        ("zh-Hant-HK", 0x0C04, "zh-HK", "zh-TW"),
        ("zh-Hant-MO", 0x1404, "zh-MO", "zh-TW"),
        ("sr-Latn-RS", 0x241A, "sr-Latn-RS", "sr-RS"),
        ("sr-Latn", 0x241A, "sr-Latn-RS", "sr-RS"),
        ("sr-Latn-ME", 0x2C1A, "sr-Latn-ME", "sr-RS"),
        ("sr-Latn-BA", 0x181A, "sr-Latn-BA", "sr-RS"),
        // Serbian Cyrillic (macOS "sr"): 0x281A is not in rufus.loc's sr-RS list, Rufus falls back to English
        ("sr-RS", 0x281A, "sr-Cyrl-RS", "en-US"),
        ("sr", 0x281A, "sr-Cyrl-RS", "en-US"),
        ("sr-Cyrl-RS", 0x281A, "sr-Cyrl-RS", "en-US"),
        ("nb-NO", 0x0414, "nb-NO", "nb-NO"),
        ("nb", 0x0414, "nb-NO", "nb-NO"),
        ("nn-NO", 0x0814, "nn-NO", "en-US"),
        ("pt-PT", 0x0816, "pt-PT", "pt-PT"),
        ("pt-BR", 0x0416, "pt-BR", "pt-BR"),
        ("pt", 0x0416, "pt-BR", "pt-BR"),
        ("es-ES", 0x0C0A, "es-ES", "es-ES"),
        ("es-419", 0x580A, "es-419", "es-ES"),
        ("es-MX", 0x080A, "es-MX", "es-ES"),
        ("fr", 0x040C, "fr-FR", "fr-FR"),
        ("fr-CA", 0x0C0C, "fr-CA", "fr-FR"),
        ("ar-SA", 0x0401, "ar-SA", "ar-SA"),
        ("ar", 0x0C01, "ar-EG", "ar-SA"),
        ("he-IL", 0x040D, "he-IL", "he-IL"),
        ("fa-IR", 0x0429, "fa-IR", "fa-IR"),
        ("hr-HR", 0x041A, "hr-HR", "hr-HR"),
        ("uk-UA", 0x0422, "uk-UA", "uk-UA"),
        ("ja-JP", 0x0411, "ja-JP", "ja-JP"),
        ("ko-KR", 0x0412, "ko-KR", "ko-KR"),
        ("eu-ES", 0x042D, "eu-ES", "en-US"),
        ("de_DE@rg=huzzzz", 0x0407, "de-DE", "de-DE"),
        // A tag Windows has no LCID for: LOCALE_CUSTOM_UNSPECIFIED, not in any list → the first locale
        ("xx-YY", 0x1000, "xx-YY", "en-US"),
    ]

    @Test func localeSelectionTable() {
        for t in Self.table {
            let sys = Localization.systemUILanguage(preferredLanguages: [t.tag])
            #expect(sys.lcid == t.lcid, "\(t.tag): LCID 0x\(String(sys.lcid, radix: 16))")
            #expect(sys.name == t.name, "\(t.tag): name \(sys.name)")
            #expect(Localization.initialLocale(file: Self.file, saved: nil, preferredLanguages: [t.tag]) == t.locale, "\(t.tag)")
        }
    }

    /// The Locale setting is read after the command line and wins (rufus.c:3672-3676); a name that is not in the
    /// file falls back to the first locale, not to the system language (get_locale_from_name(name, TRUE)).
    @Test func savedLocaleByName() {
        #expect(Localization.initialLocale(file: Self.file, saved: "ja-JP", preferredLanguages: ["hu-HU"]) == "ja-JP")
        #expect(Localization.initialLocale(file: Self.file, saved: "xx-XX", preferredLanguages: ["hu-HU"]) == "en-US")
        #expect(Localization.initialLocale(file: Self.file, saved: "hu-hu", preferredLanguages: ["de-DE"]) == "en-US")
        #expect(Localization.initialLocale(file: Self.file, saved: "", preferredLanguages: ["de-DE"]) == "de-DE")
    }

    /// LOC_NEEDS_UPDATE: a version older than the first locale's (parser.c:330-349). Only sl-SI (v4.5) in 4.16.
    @Test func needsUpdateFlag() {
        #expect(Self.file.locales.filter(\.needsUpdate).map(\.code) == ["sl-SI"])
        let f = LocFile.parse("l \"a\" \"A\" 1\nv 4.14\nl \"b\" \"B\" 2\nv 4.9\nl \"c\" \"C\" 3\nv 5.0\nl \"d\" \"D\" 4\nv 4.14\n")
        #expect(f.locales.map(\.needsUpdate) == [false, true, false, false])
    }

    /// A locale block without a valid version is ignored (parser.c:299-302, 340-342, 361-364).
    @Test func localeWithoutVersionIgnored() {
        let f = LocFile.parse("l \"a\" \"A\" 1\nv 1.0\nl \"b\" \"B\" 2\nt MSG_001 \"x\"\nl \"c\" \"C\" 3\nv 1\nl \"d\" \"D\" 4\nv 1.0\n")
        #expect(f.locales.map(\.code) == ["a", "d"])
    }

    /// Rufus applies no dialog commands for the default locale (localization.c dispatch_loc_cmd), so English shows
    /// rufus.rc's "Image option"; the en-US block's "Image Option" is only the base of the other locales.
    @Test func defaultLocaleKeepsRCTexts() {
        let en = Localization(file: Self.file, code: "en-US")
        #expect(en.isDefault)
        #expect(en.control("IDD_DIALOG", "IDS_IMAGE_OPTION_TXT") == "Image option")
        #expect(en.control("IDD_DIALOG", "IDS_DEVICE_TXT") == "Device")
        let hu = Localization(file: Self.file, code: "hu-HU")
        #expect(!hu.isDefault)
        #expect(hu.control("IDD_DIALOG", "IDS_IMAGE_OPTION_TXT") == "Kép opció")
    }

    /// "Will use default UI locale 0x%04X" (localization.c get_language_id) when the selected locale serves the
    /// system UI language.
    @Test func languageIDLogLine() {
        let hu = Localization(file: Self.file, code: "hu-HU")
        #expect(hu.languageIDLog(systemLCID: 0x040E) == "Will use default UI locale 0x040E")
        #expect(hu.languageIDLog(systemLCID: 0x0409) == nil)
        let zh = Localization(file: Self.file, code: "zh-TW")
        #expect(zh.languageIDLog(systemLCID: 0x0C04) == "Will use default UI locale 0x0C04")
    }

    /// SizeToHumanReadable (stdio.c:475-507): the raw unit strings (no RLE/PDF of lmprintf), LRM around the number
    /// in right-to-left mode unless the text goes to the log in English.
    @Test func sizeToHumanReadable() {
        let en = Localization(file: Self.file, code: "en-US")
        #expect(en.sizeToHumanReadable(16_008_609_792, copyToLog: false, fakeUnits: true) == "16 GB")
        #expect(en.sizeToHumanReadable(512, copyToLog: false, fakeUnits: false) == "512 bytes")
        let ar = Localization(file: Self.file, code: "ar-SA")
        let gb = ar.format(23)!, bytes = ar.format(20)!
        #expect(ar.sizeToHumanReadable(16_008_609_792, copyToLog: false, fakeUnits: true) == "\u{200E}16\u{200E} \(gb)")
        #expect(ar.sizeToHumanReadable(512, copyToLog: false, fakeUnits: false) == "\u{200E}512\u{200E} \(bytes)")
        #expect(ar.sizeToHumanReadable(1536, copyToLog: false, fakeUnits: false) == "\u{200E}1.5\u{200E} \(ar.format(21)!)")
        // fake units below 8: no marks and no space (the "%0.1f%s" branch)
        #expect(ar.sizeToHumanReadable(1_500_000_000, copyToLog: false, fakeUnits: true) == "1.5\(gb)")
        #expect(ar.sizeToHumanReadable(16_008_609_792, copyToLog: true, fakeUnits: true) == "16 GB")
        #expect(!ar.sizeToHumanReadable(1 << 30, copyToLog: false, fakeUnits: false).contains("\u{202B}"))
    }

    /// Log and status lines with a size: copy_to_log = FALSE (most uprintf() lines too) takes the selected language's
    /// units, TRUE takes English. The scan and the helper get the units from the GUI (ScanOptions, FormatJob).
    @Test func logLineUnits() throws {
        let hu = Localization(file: Self.file, code: "hu-HU"), ar = Localization(file: Self.file, code: "ar-SA")
        #expect(hu.sizeUnits.units == (20...25).map { hu.format($0)! })
        #expect(hu.sizeUnits.format(512) == "512 bájt" && !hu.sizeUnits.rtl)
        #expect(ar.sizeUnits.rtl)
        for n: UInt64 in [512, 1536, 5_627_738_112] {
            #expect(ar.sizeUnits.format(n) == ar.sizeToHumanReadable(n, copyToLog: false, fakeUnits: false))
        }
        #expect(SizeUnits.english.format(512) == hu.sizeToHumanReadable(512, copyToLog: true, fakeUnits: false))
        // rufus.c:1099-1108, DisplayISOProps(): FALSE
        var lines: [String] = []
        var r = ImgReport(); r.projectedSize = 1000; r.mismatchSize = 700
        RufusImageScan.displayISOProps(r, size: hu.sizeUnits) { lines.append($0) }
        #expect(lines.contains("  Size: 1000 bájt (Projected)"))
        #expect(lines.contains("  ERROR: Detected that file on disk has been truncated by 700 bájt!"))
        // iso.c:235-237: the log line TRUE (English), the status FALSE
        let iso = RufusISO(imagePath: "/nonexistent.iso")
        iso.sizeUnits = hu.sizeUnits
        var log: [String] = [], status: [String] = []
        iso.log = { log.append($0) }
        iso.status = { status.append($0) }
        iso.printExtractedFile("a.txt", 100)
        #expect(log == ["Extracting: /a.txt (100 bytes)"])
        #expect(status == ["/a.txt (100 bájt)"])
        // The units travel in the job; a job of an older GUI (no sizeUnits) means English
        var job = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 1 << 30, mediaName: "Test"))
        job.sizeUnits = ar.sizeUnits
        let data = try JSONEncoder().encode(job)
        #expect(try JSONDecoder().decode(FormatJob.self, from: data).sizeUnits == ar.sizeUnits)
        var old = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["sizeUnits"] = nil
        let oldJob = try JSONDecoder().decode(FormatJob.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(oldJob.sizeUnits == nil)
    }

    /// Info.plist CFBundleLocalizations (scripts/build-app.sh): one macOS language for every rufus.loc locale, the one
    /// MacRufus itself picks that locale for, so system panels follow the macOS language where Rufus has it.
    @Test func bundleLocalizations() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = try String(contentsOf: repo.appendingPathComponent("scripts/build-app.sh"), encoding: .utf8)
        let start = try #require(script.range(of: "LOCALIZATIONS=\""))
        let end = try #require(script[start.upperBound...].firstIndex(of: "\""))
        let list = script[start.upperBound..<end].split(whereSeparator: \.isWhitespace).map(String.init)
        let picked = list.map { Localization.initialLocale(file: Self.file, saved: nil, preferredLanguages: [$0]) }
        #expect(picked.sorted() == Self.file.locales.map(\.code).sorted())
        // The system's choice among them: Rufus' language, or English where Rufus falls back to it
        for (tag, want) in [("hu-HU", "hu"), ("pt", "pt-BR"), ("zh-Hant-HK", "zh-Hant"), ("sr-Latn-RS", "sr-Latn"),
                            ("sr", "en"), ("sr-Cyrl", "en"), ("et", "en")] {
            #expect(Bundle.preferredLocalizations(from: list, forPreferences: [tag]) == [want], "\(tag)")
        }
    }

    /// ShowLanguageMenu (ui.c:1529-1560): file order, the selected locale checked, and in a right-to-left UI the
    /// left-to-right names rewritten as LRE "(native) " PDF "English ".
    @Test func languageMenuTitles() {
        let f = Self.file
        #expect(f.languageMenuTitle(f.locale(named: "hu-HU")!, rtlMode: false) == "Hungarian (Magyar)")
        #expect(f.languageMenuTitle(f.locale(named: "hu-HU")!, rtlMode: true) == "\u{202A}(Magyar) \u{202C}Hungarian ")
        #expect(f.languageMenuTitle(f.locale(named: "ar-SA")!, rtlMode: true) == "Arabic (العربية)")
        #expect(f.languageMenuTitle(f.locale(named: "pt-BR")!, rtlMode: true) == "\u{202A}(Português do Brasil) \u{202C}Portuguese Brazilian ")
    }

    /// A language change (rufus.c:2323-2336, 3854-3864, WM_INITDIALOG): the process globals survive, the new
    /// dialog's controls start from the template, then InitDialog, GetDevices(0), EnableControls and UpdateImage
    /// run again. The image, the boot selection default, the user's file system and the label flag are kept; the
    /// label text, the check boxes, the passes and the cluster size are not.
    @Test func relaunchKeepsGlobalsOnly() {
        let hu = Localization(file: Self.file, code: "hu-HU")
        for userLabel in [true, false] {
            var u = UIRulesTests.withImage(UIRulesTests.win11())
            u.selectFileSystem(index: u.fsCombo.items.firstIndex { $0.data == 2 }!)      // NTFS, by the user
            u.clusterCombo.setCurSel(u.clusterCombo.count - 1)
            if userLabel { u.labelEditedByUser("MYLABEL") }
            u.quickFormat.checked = false
            u.badBlocks.checked = true
            u.passesCombo.setCurSel(2)
            u.imageOptionChanged(index: 1)
            #expect(u.selectedFS == 2 && u.imopWinSel == 1)

            var n = u.relaunched(loc: hu)
            #expect(n.loc === hu)
            // Kept: the globals
            #expect(n.imagePath == u.imagePath && n.img.label == u.img.label)
            #expect(n.selectedFS == 2 && n.selectionDefault == .image && n.imopWinSel == 1)
            #expect(n.userChangedLabel == userLabel)
            #expect(n.advancedModeDevice == u.advancedModeDevice && n.advancedModeFormat == u.advancedModeFormat)
            // Reset: image_options (rufus.c:3858) and every control of the new dialog
            #expect(n.imageOptions == RufusConst.imopWinToGoBit)
            #expect(n.label == "" && n.quickFormat.checked && n.extendedLabel.checked && !n.badBlocks.checked)
            #expect(n.passesCombo.selected == 0 && n.passesCombo.items.first?.text == hu.msg(34, 1))
            #expect(n.bootCombo.items.isEmpty && n.fsCombo.items.isEmpty && n.deviceIndex == -1)

            // InitDialog + WM_INITDIALOG
            n.setBootOptions(shortImagePath: "win11.iso")
            n.toggleImageOptions()
            n.deviceChanged(deviceIndex: 0, drive: UIRulesTests.drive(16_008_609_792))
            n.enableControls(true, remove: false)
            n.updateImage(shortImagePath: "win11.iso")
            #expect(n.bootCombo.items[1].text == "win11.iso" && n.bootCombo.selected == 1)
            #expect(n.fsCombo.curData == 2)
            #expect(n.imageOptionCombo.selected == 1)
            // SetProposedLabel returns early when the user changed the label: the new edit stays empty
            #expect(n.label == (userLabel ? "" : u.img.label))
            #expect(n.startEnabled)
        }
    }
}
