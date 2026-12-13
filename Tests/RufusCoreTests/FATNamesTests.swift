import Foundation
import Testing
@testable import RufusCore

/// The names and times Windows' fastfat writes; the expected values come from volumes that Rufus' calls wrote in
/// WinPE (docs/TESTING.md, `--fsreplay`).
@Suite struct FATNamesTests {
    static func s(_ x: String) -> [UInt8] { Array(x.utf8) }

    @Test func validShortNamesNeedNoLongName() throws {
        let readme = try #require(FATNames.shortForm("README.TXT"))
        #expect(readme.name == Self.s("README  TXT") && readme.nt == 0)
        // One case per component: the NT flags keep the lower case
        let lower = try #require(FATNames.shortForm("readme.txt"))
        #expect(lower.name == Self.s("README  TXT") && lower.nt == FATNames.ntLowerBase | FATNames.ntLowerExt)
        let mixed = try #require(FATNames.shortForm("README.txt"))
        #expect(mixed.nt == FATNames.ntLowerExt)
        #expect(FATNames.shortForm("ldlinux.sys")?.nt == 0x18)
        #expect(FATNames.shortForm("EFI")?.name == Self.s("EFI        "))
    }

    static let hu = FATNames.CodePages(oem: 852, ansi: 1250)
    static let us = FATNames.CodePages(oem: 437, ansi: 1252)

    @Test func invalidShortNamesNeedAGeneratedName() {
        for n in ["a.b.c", ".hidden", "file.longext", "ABCDEFGHI.TXT", "x+y=z.txt", "[BOOT]x", "long file name.txt",
                  "a b", "€a.txt", "Ωa.txt"] {
            #expect(FATNames.shortForm(n, cp: Self.hu) == nil, "\(n)")
        }
    }

    /// A name whose upper case form is a valid 8.3 name keeps it, with a long name for mixed case or a character
    /// above 0x7F (WinPE, OEM 852)
    @Test func upperCasedNamesAreKeptWithALongName() throws {
        let cases: [(String, [UInt8])] = [
            ("rEADME6.txt", Self.s("README6 TXT")), ("MiXeD", Self.s("MIXED      ")), ("ext.Ab", Self.s("EXT     AB ")),
            ("Ab", Self.s("AB         ")), ("Ünïcödé.txt", [0x9A] + Self.s("NIC") + [0x99, 0x44, 0x90, 0x20] + Self.s("TXT")),
            ("café.TXT", Self.s("CAF") + [0x90] + Self.s("    TXT")), ("x.ááá", Self.s("X       ") + [0xB5, 0xB5, 0xB5]),
            ("Őa.txt", [0x8A] + Self.s("A      TXT")), ("Ña.txt", Self.s("NA      TXT")), ("Åa.txt", Self.s("AA      TXT")),
            ("ßa.txt", [0xE1] + Self.s("A      TXT")), ("Øa.txt", Self.s("OA      TXT")), ("Ěa.txt", [0xB7] + Self.s("A      TXT")),
            ("Łb.txt", [0x9D] + Self.s("B      TXT"))]
        for (n, want) in cases {
            let f = try #require(FATNames.shortForm(n, cp: Self.hu), "\(n)")
            #expect(f.name == want && f.longName && f.nt == 0, "\(n)")
        }
    }

    /// RtlGenerate8dot3Name() as WinPE wrote it (OEM 852, ANSI 1250)
    @Test func generatedNames() {
        func gen(_ n: String, _ k: Int = 1) -> [UInt8] {
            var g = FATNames.Generator(n, cp: Self.hu)
            var r: [UInt8] = []
            for _ in 0..<k { r = g.next() }
            return r
        }
        #expect(gen(".hidden") == Self.s("HIDDEN~1   "))
        #expect(gen("...dots") == Self.s("DOTS~1     "))
        #expect(gen("file.longext") == Self.s("FILE~1  LON"))
        #expect(gen("ab.cd.ef.gh") == Self.s("ABCDEF~1GH "))
        #expect(gen("1234567.1234") == Self.s("123456~1123"))
        #expect(gen("md5sum.txt.bak") == Self.s("MD5SUM~1BAK"))
        #expect(gen("Readme3.new.txt") == Self.s("README~1TXT"))
        // A base of two characters or fewer gets the checksum at once
        #expect(gen("a.b.c") == Self.s("AB6162~1C  "))
        #expect(gen("a b") == Self.s("AB2761~1   "))
        #expect(gen("a.b c") == Self.s("A4F39~1 BC "))
        #expect(gen("€a.txt") == Self.s("A82F6~1 TXT"))
        #expect(gen("Ωa.txt") == Self.s("A452C~1 TXT"))
        #expect(gen("ab.é b") == Self.s("AB0749~1") + [0xC9] + Self.s("B "))
        // After four collisions: two characters and the checksum
        #expect(gen("verylongfilename5.txt", 5) == Self.s("VEE40B~1TXT"))
        #expect(gen("verylongfilename7.txt", 5) == Self.s("VE4A92~1TXT"))
        #expect(gen("TextFile6.Mine.txt", 5) == Self.s("TED150~1TXT"))
        // Characters above 0x7F: kept if the OEM code page has them, written in the ANSI code page
        #expect(gen("árvíztűrő") == [0xC1, 0x52, 0x56, 0xCD, 0x5A, 0x54] + Self.s("~1   "))
        #expect(gen("őőő bbb.txt") == [0xD5, 0xD5, 0xD5] + Self.s("BBB~1TXT"))
        #expect(gen("łłł eee.txt") == [0xA3, 0xA3, 0xA3] + Self.s("EEE~1TXT"))
        #expect(gen("ñño ccc.txt") == Self.s("NNOCCC~1TXT"))
        #expect(gen("ßßß ddd.txt") == [0xDF, 0xDF, 0xDF] + Self.s("DDD~1TXT"))
        #expect(gen("€€€ iii.txt") == Self.s("III~1   TXT"))
        #expect(gen("ΩΩΩ ooo.txt") == Self.s("OOO~1   TXT"))
        #expect(gen("日本語 ppp.txt") == Self.s("PPP~1   TXT"))
    }

    @Test func codePagesFollowTheLocale() {
        #expect(FATNames.CodePages(locale: Locale(identifier: "hu_HU")) == Self.hu)
        #expect(FATNames.CodePages(locale: Locale(identifier: "en_US")) == Self.us)
        #expect(FATNames.CodePages(locale: Locale(identifier: "en_GB")).oem == 850)
        #expect(FATNames.CodePages(locale: Locale(identifier: "ru_RU")) == FATNames.CodePages(oem: 866, ansi: 1251))
    }

    /// Windows' system locale follows the region, not the display language: the Mac's region stands for it.
    @Test(arguments: [
        ("en_HU", 852, 1250), ("hu_US", 437, 1252), ("en-Latn-HU", 852, 1250), ("de_HU", 852, 1250), ("hu_DE", 850, 1252),
        ("en_CH", 850, 1252), ("fr_CH", 850, 1252), ("en_RU", 866, 1251), ("en_JP", 932, 932), ("en_TW", 950, 950),
        ("en_CN", 936, 936), ("en_GR", 737, 1253), ("en_TR", 857, 1254), ("en_RS", 855, 1251), ("en_PL", 852, 1250),
        // hi-IN is Unicode-only: the user's language there; kk-KZ too, but the region's likely language is Russian
        ("en_IN", 437, 1252), ("hi_IN", 437, 1252), ("en_KZ", 866, 1251),
        // a region without a Windows locale: the user's language; then en-US
        ("de_AQ", 850, 1252), ("hi_AQ", 437, 1252), ("en", 437, 1252), ("hu", 852, 1250),
    ])
    func codePagesFollowTheRegion(_ id: String, _ oem: UInt32, _ ansi: UInt32) {
        #expect(FATNames.CodePages(locale: Locale(identifier: id)) == FATNames.CodePages(oem: oem, ansi: ansi))
        let l = Locale(identifier: id)
        // FreeDOS' code page (GetOEMCP()) is the same, where the region has a system locale
        if let r = l.region?.identifier,
           FATNames.CodePages.systemLocaleDefaults(region: r, language: l.language.languageCode!.identifier, script: nil) != nil {
            #expect(DOSLocale.oemCodePage(locale: l.language.languageCode!.identifier, region: r) == Int(oem))
        }
    }

    /// LOCALE_IDEFAULTCODEPAGE / LOCALE_IDEFAULTANSICODEPAGE of Windows' locales (Wine's locale.nls), for macOS
    /// locales, which always carry a script; the DOS codepage (GetOEMCP()) comes from the same table.
    @Test(arguments: [
        ("is_IS", 850, 1252), ("pt_PT", 850, 1252), ("pt_BR", 850, 1252), ("en_GB", 850, 1252), ("en_IE", 850, 1252),
        ("en_IN", 437, 1252), ("en_ZA", 437, 1252), ("en_SG", 437, 1252), ("en_US", 437, 1252), ("en", 437, 1252),
        ("en_HU", 437, 1252), ("af_ZA", 850, 1252), ("hu_HU", 852, 1250), ("sr_RS", 855, 1251), ("sr-Latn-RS", 852, 1250),
        ("bs-Cyrl-BA", 855, 1251), ("az-Cyrl-AZ", 866, 1251), ("az_AZ", 857, 1254), ("mk_MK", 866, 1251),
        ("kk_KZ", 65001, 65001), ("hi_IN", 65001, 65001), ("zh_TW", 950, 950), ("zh-Hans-HK", 936, 936),
        ("ja_JP", 932, 932), ("tk_TM", 852, 1250), ("dsb_DE", 850, 1252),
    ])
    func windowsLocaleCodePages(_ id: String, _ oem: Int, _ ansi: Int) {
        let l = Locale(identifier: id)
        let w = FATNames.CodePages.windowsDefaults(language: l.language.languageCode!.identifier, script: l.language.script?.identifier,
                                                   region: l.region?.identifier)
        #expect(w?.oem == oem && w?.ansi == ansi)
        // The region's system locale (codePagesFollowTheRegion), which is this one where its language is the region's
        if l.region == nil || ["hu_HU", "en_US", "ja_JP", "zh_TW", "is_IS", "pt_PT", "pt_BR", "en_GB", "en_IE", "en_ZA",
                                "en_SG", "sr_RS"].contains(id) {
            #expect(FATNames.CodePages(locale: l) == FATNames.CodePages(oem: UInt32(oem), ansi: UInt32(ansi)))
            #expect(DOSLocale.oemCodePage(locale: id.replacingOccurrences(of: "_", with: "-"), region: nil) == oem)
        }
    }

    @Test func unknownLanguageCodePages() {
        #expect(FATNames.CodePages.windowsDefaults(language: "xx", script: nil, region: "US") == nil)
        #expect(FATNames.CodePages(locale: Locale(identifier: "xx_US")) == Self.us)
        // The system locale of the Mac's region
        #expect(DOSLocale.oemCodePage(locale: "xx", region: "US") == 437)
        #expect(DOSLocale.oemCodePage(locale: "en", region: "GB") == 850)
        #expect(DOSLocale.oemCodePage(locale: "xx", region: nil) == 65001)
    }

    @Test func longNameChecksum() {
        #expect(FATNames.lfnChecksum(Self.s("README  TXT")) == 0x73)
        #expect(FATNames.lfnChecksum(Self.s("LONGFI~1TXT")) == 0xD4)
    }

    @Test func trailingDotsAndSpacesAreDropped() {
        #expect(FATNames.win32Component("name. . ") == "name")
        #expect(FATNames.win32Component(".hidden") == ".hidden")
    }

    @Test func timesAreLocalWithTenMillisecondUnits() {
        // 2026-12-10 20:39:29.226 UTC, bias +1 h
        let d = Date(timeIntervalSince1970: 1_796_935_169.226)
        let st = FATTime.stamp(d, bias: 3600)
        #expect(st.date == UInt16((2026 - 1980) << 9 | 12 << 5 | 10))
        #expect(st.time == UInt16(21 << 11 | 39 << 5 | 29 / 2))
        #expect(st.tenMs == 122)
        // Rounded up to the next 2 seconds (last write)
        let up = FATTime.stamp(d, bias: 3600, roundUp: true)
        #expect(up.time == UInt16(21 << 11 | 39 << 5 | 30 / 2) && up.tenMs == 0)
        // Before 1980: the earliest FAT date
        #expect(FATTime.stamp(Date(timeIntervalSince1970: 0), bias: 0) == FATTime.Stamp(date: 0x21, time: 0, tenMs: 0))
    }

    /// Short names Windows 11 (build 26300) fastfat gave these names with hu-HU (852, 1250) and en-US (437, 1252) as
    /// the system locale, as stored: valid 8.3 names in the OEM code page with its best fits (µ is U and Æ is A in
    /// 852), generated ones through RtlIsValidOemCharacter() and in the ANSI code page.
    static let measuredHU: [(String, String)] = [
        ("árvíz.txt", "b55256d65a202020545854"),
        ("x.ááá", "5820202020202020b5b5b5"),
        ("ááá bbb.txt", "c1c1c14242427e31545854"),
        ("tűzfal.txt", "54eb5a46414c2020545854"),
        ("őz.doc", "8a5a202020202020444f43"),
        ("Ñandú.txt", "4e414e44e9202020545854"),
        ("€uro.txt", "55524f7e31202020545854"),
        ("日本語.txt", "384530337e312020545854"),
        ("naïve café.txt", "4e41495645437e31545854"),
        ("Æble.txt", "41424c4520202020545854"),
        ("ÿes.txt", "5945532020202020545854"),
        ("µ.txt", "5520202020202020545854"),
        ("½.txt", "3120202020202020545854"),
        ("Ωmega.txt", "4d4547417e312020545854"),
        ("Hosszú fájlnév 1.txt", "484f53535ada7e31545854"),
        ("Fájl ő.txt", "46c14a4cd57e3120545854"),
        ("ő.txt", "8a20202020202020545854"),
        ("© copy.txt", "43434f50597e3120545854"),
        ("™ trade.txt", "5454524144457e31545854"),
        ("œuvre complète.txt", "4f55565245437e31545854"),
        ("Š long.txt", "8a4c4f4e477e3120545854"),
        ("Ø long.txt", "4f4c4f4e477e3120545854"),
        ("‰ long.txt", "254c4f4e477e3120545854"),
        ("¹ long.txt", "314c4f4e477e3120545854"),
        ("¾ long.txt", "334c4f4e477e3120545854"),
        ("® long.txt", "524c4f4e477e3120545854"),
        ("µµ long name.txt", "55554c4f4e477e31545854"),
        ("ﬁle.txt", "4c45394341447e31545854"),
        ("Ékezetes név 1.txt", "c94b455a45547e31545854"),
    ]
    static let measuredUS: [(String, String)] = [
        ("árvíz.txt", "415256495a202020545854"),
        ("x.ááá", "5820202020202020414141"),
        ("ááá bbb.txt", "c1c1c14242427e31545854"),
        ("tűzfal.txt", "54555a46414c2020545854"),
        ("őz.doc", "4f5a202020202020444f43"),
        ("Ñandú.txt", "a5414e4455202020545854"),
        ("€uro.txt", "55524f7e31202020545854"),
        ("日本語.txt", "384530337e312020545854"),
        ("naïve café.txt", "4e41cf5645437e31545854"),
        ("Æble.txt", "92424c4520202020545854"),
        ("ÿes.txt", "5945532020202020545854"),
        ("µ.txt", "e620202020202020545854"),
        ("½.txt", "ab20202020202020545854"),
        ("Ωmega.txt", "ea4d454741202020545854"),
        ("Hosszú fájlnév 1.txt", "484f53535ada7e31545854"),
        ("Fájl ő.txt", "46c14a4c4f7e3120545854"),
        ("ő.txt", "4f20202020202020545854"),
        ("© copy.txt", "43434f50597e3120545854"),
        ("™ trade.txt", "5454524144457e31545854"),
        ("œuvre complète.txt", "4f55565245437e31545854"),
        ("Š long.txt", "534c4f4e477e3120545854"),
        ("Ø long.txt", "4f4c4f4e477e3120545854"),
        ("‰ long.txt", "254c4f4e477e3120545854"),
        ("¹ long.txt", "314c4f4e477e3120545854"),
        ("Ã long.txt", "414c4f4e477e3120545854"),
        ("® long.txt", "524c4f4e477e3120545854"),
        ("µµ long name.txt", "b5b54c4f4e477e31545854"),
        ("ﬁle.txt", "4c45394341447e31545854"),
        ("Ékezetes név 1.txt", "c94b455a45547e31545854"),
    ]

    @Test func measuredShortNames() {
        for (cp, cases) in [(Self.hu, Self.measuredHU), (Self.us, Self.measuredUS)] {
            for (name, hex) in cases {
                let want = stride(from: 0, to: hex.count, by: 2).map {
                    UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16)!
                }
                var g = FATNames.Generator(name, cp: cp)
                let got = FATNames.shortForm(name, cp: cp)?.name ?? g.next()
                #expect(got == want, "\(name) in \(cp.oem): \(got.map { String(format: "%02x", $0) }.joined())")
            }
        }
    }

    @Test func windowsUpcaseAndBestFits() {
        #expect(FATNames.upcase(0xB5) == 0xB5 && FATNames.upcase(0xFF) == 0x178 && FATNames.upcase(0xDF) == 0xDF)
        #expect(Self.hu.bestFit(0xC6, 852)! == ([0x41], 0x41) && Self.hu.bestFit(0xB5, 852)! == ([0x75], 0x75))
        #expect(Self.hu.oem(0xB5)! == ([0x55], 0x55))
        #expect(Self.us.bytes(0xB5, 437) == [0xE6] && Self.us.bestFit(0xB5, 437) == nil)
        // Code page 720, which macOS cannot convert, from Windows' table
        #expect(Self.us.bytes(0x0627, 720) == [0x9F])
    }
}
