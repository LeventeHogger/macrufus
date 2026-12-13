import Foundation
import Testing
@testable import RufusCore

@Suite struct LocalizationTests {
    static let file = Localization.loadFile(bundle: Bundle(for: Dummy.self))
    final class Dummy {}

    @Test func allLocalesParsed() {
        let f = Self.file
        #expect(f.locales.count == 38)
        #expect(f.locales.first?.code == "en-US")
        #expect(f.locales.map(\.code).contains("hu-HU"))
        #expect(f.locale(named: "hu-HU")?.name == "Hungarian (Magyar)")
        #expect(f.locale(named: "hu-HU")?.lcids == [0x040e])
        #expect(f.locale(named: "en-US")?.lcids.count == 18)
        // RTL flag: Arabic, Hebrew, Persian only
        #expect(f.locales.filter(\.rtl).map(\.code).sorted() == ["ar-SA", "fa-IR", "he-IL"])
        #expect(f.locale(named: "hu-HU")?.base == "en-US")
    }

    @Test func hungarianWithEnglishFallback() {
        let l = Localization(file: Self.file, code: "hu-HU")
        #expect(l.control("IDD_DIALOG", "IDC_START") == "Indítás")
        #expect(l.control("IDD_DIALOG", "IDS_DRIVE_PROPERTIES_TXT") == "Meghajtó tulajdonságai")
        // IDD_ABOUTBOX/IDOK is missing in hu-HU → en-US "OK"
        #expect(l.control("IDD_ABOUTBOX", "IDOK") == "OK")
        #expect(l.msg(118) == "Windows To Go")     // EN fallback
        #expect(l.msg(23) == "GB")
        #expect(l.msg(20) == "bájt")
        #expect(l.msg(208, 0) == "0 eszközt találtam")
        #expect(l.msg(35, 2, "") == "2 menet ")
        #expect(l.msg(30, "32 kilobájt") == "32 kilobájt (Alapértelmezett)")
        #expect(l.msg(250, "Duális UEFI/BIOS mód") == "Duális UEFI/BIOS mód engedélyezve")
        #expect(l.msg(147) == "MSG_147 UNTRANSLATED")
    }

    /// The byte-level parser: CRLF, escapes (unknown ones are dropped with their character), continuation lines,
    /// an unterminated string, unknown commands and a locale header without a name (its block is skipped)
    @Test func parserEdgeCases() {
        let text = #"""
        l "xx-XX" "X (Y)" 0x0409, 1033
        v 1.0
        b "en-US"
        a "r"
        g IDD_DIALOG
          t IDC_X "a\\b\"c\nd\qe\éf\"
         "cont\"
        	"more

        t MSG_001 "m"
        "x"
        # c
        t MSG_002 "unterminated
        z foo
        "after"

        t MSG_003"bad"
        t	MSG_006	"tabs"
        l "yy"
        t MSG_004 "lost"
        l "zz-ZZ" "Z"
        v 1.0
        g IDD_A
        t IDOK "ok"
        é foo
        "after é"
        t MSG_005 "ü"
        "ö"
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let f = LocFile.parse(text)
        #expect(f.locales.map(\.code) == ["xx-XX", "zz-ZZ"])
        let x = f.locales[0], z = f.locales[1]
        #expect(x.name == "X (Y)" && x.lcids == [1033, 1033] && x.version == "1.0" && x.base == "en-US" && x.rtl)
        #expect(x.messages == [1: "mx", 2: "unterminatedafter", 6: "tabs"])
        #expect(x.controls == ["IDD_DIALOG": ["IDC_X": "a\\b\"c\ndef\"cont\"more"]])
        #expect(z.messages == [5: "üö"] && z.controls == ["IDD_A": ["IDOK": "okafter é"]] && z.lcids.isEmpty)
    }

    @Test func multilineAndEscapes() {
        let en = Localization(file: Self.file, code: "en-US")
        #expect(en.msg(2) == "Another Rufus application is running.\nPlease close the first application before running another one.")
        let hu = Localization(file: Self.file, code: "hu-HU")
        #expect(hu.msg(162) == "Vedd ki innen a pipát a \"lassú\" formázáshoz")
        #expect(hu.msg(3, "X").hasPrefix("FIGYELMEZTETÉS: A(Z) 'X' ESZKÖZÖN"))
    }

    @Test func rtlWrapping() {
        let ar = Localization(file: Self.file, code: "ar-SA")
        #expect(ar.rtl)
        let s = ar.msg(208, 1)
        #expect(s.hasPrefix("\u{202B}") && s.hasSuffix("\u{202C}"))
        #expect(!Localization(file: Self.file, code: "en-US").msg(208, 1).hasPrefix("\u{202B}"))
    }

    @Test func printfFormatting() {
        #expect(CFormat.format("%0.1f%%", [.f(42.66)]) == "42.7%")
        #expect(CFormat.format("%02d:%02d:%02d", [1, 2, 3]) == "01:02:03")
        #expect(CFormat.format("Teszt minta: 0x%02X, 0x%02X", [0x55, 0xAA]) == "Teszt minta: 0x55, 0xAA")
        #expect(CFormat.format("%s (Disk %d) [%s]", ["NO_LABEL", 2, "16 GB"]) == "NO_LABEL (Disk 2) [16 GB]")
        #expect(CFormat.format("%lu%%", [37]) == "37%")
        #expect(CFormat.format("%d:%02d:%02d", [0, 5, 9]) == "0:05:09")
    }

    @Test func renderHelperMessage() {
        let hu = Localization(file: Self.file, code: "hu-HU")
        #expect(hu.render(id: "MSG_239", args: ["@MSG_307"]).hasPrefix("Partíciók törlése"))
        #expect(hu.render(id: "MSG_218", args: ["2", "5"]) == "Fájlrendszer készítése: 2/5 feladat kész")
    }

    @Test func initialLanguageFromMacPreferences() {
        let f = Self.file
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["hu-HU"]) == "hu-HU")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["de-AT"]) == "de-DE")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["en-GB"]) == "en-US")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["zh-Hans-CN"]) == "zh-CN")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["zh-Hant-TW"]) == "zh-TW")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["pt-BR"]) == "pt-BR")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["fr"]) == "fr-FR")
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["ar-EG"]) == "ar-SA")
        // Unknown language → first locale (en-US)
        #expect(Localization.initialLocale(file: f, saved: nil, preferredLanguages: ["eu-ES"]) == "en-US")
        // Saved choice wins
        #expect(Localization.initialLocale(file: f, saved: "ja-JP", preferredLanguages: ["hu-HU"]) == "ja-JP")
    }

    /// Normalised conversion classes of a format: "s" (string), "d" (integer), "f" (floating point).
    static func argClasses(_ fmt: String) -> [Character] {
        CFormat.conversions(fmt).map { c in
            switch c {
            case "s", "S": return "s"
            case "f", "F", "e", "E", "g", "G": return "f"
            default: return "d"
            }
        }
    }

    /// Arguments of the English conversions, as Rufus passes them.
    static func args(_ fmt: String) -> [CArg] {
        argClasses(fmt).enumerated().map { i, c in c == "s" ? .s("arg\(i)") : c == "f" ? .f(1.5) : .i(Int64(i + 7)) }
    }

    /// Upstream rufus.loc translations whose conversions differ from en-US (rufus.loc is Rufus' file and stays as is).
    static let upstreamMismatches: Set<String> = [
        "ar-SA MSG_235", "ar-SA MSG_274", "hr-HR MSG_003", "hr-HR MSG_084", "he-IL MSG_034", "he-IL MSG_208",
        "it-IT MSG_318", "ja-JP MSG_134", "lv-LV MSG_153", "lv-LV MSG_154", "lv-LV MSG_155", "lv-LV MSG_156",
        "lt-LT MSG_281", "lt-LT MSG_318", "ms-MY MSG_097", "fa-IR MSG_084", "fa-IR MSG_104", "pt-BR MSG_234",
        "sr-RS MSG_114", "sr-RS MSG_116", "sr-RS MSG_281", "sr-RS MSG_325", "th-TH MSG_337",
    ]

    /// Every MSG of every locale, formatted with the argument types of the English string: nothing crashes, no
    /// "(null)", and only the known upstream mismatches take other arguments than en-US.
    @Test func everyLocaleMessageFormats() {
        let f = Self.file
        #expect(f.locales.count == 38)
        let en = Localization(file: f, code: "en-US")
        let ids = en.english.messages.keys.sorted()
        #expect(ids.count > 300)
        var mismatches = Set<String>()
        for l in f.locales {
            let loc = Localization(file: f, code: l.code)
            for id in ids {
                guard let english = en.format(id), let tr = loc.format(id) else { continue }
                let out = loc.msg(id, args: Self.args(english))
                #expect(!out.contains("(null)"), "\(l.code) MSG_\(id): \(out)")
                if Self.argClasses(tr) != Self.argClasses(english) { mismatches.insert(l.code + String(format: " MSG_%03d", id)) }
            }
        }
        #expect(mismatches == Self.upstreamMismatches)
        // The extra conversion of a translation prints nothing
        let sr = Localization(file: f, code: "sr-RS")
        #expect(!sr.msg(114, "6", ".04", "6", ".03").contains("(null)"))
    }

    /// MacRufus' own strings take the English arguments in every locale.
    @Test func macRufusStringsFormat() {
        for l in Self.file.locales {
            let loc = Localization(file: Self.file, code: l.code)
            let table = MacRufusStrings.table(for: l.code)
            #expect(Set(table.keys) == Set(MacRufusStrings.english.keys))
            for (k, v) in table {
                let english = MacRufusStrings.english[k] ?? ""
                #expect(Self.argClasses(v) == Self.argClasses(english), "\(l.code) \(k)")
                let out = loc.extra(k, args: Self.args(english))
                #expect(!out.contains("(null)") && !out.isEmpty)
            }
            #expect(MacRufusStrings.abortRetryIgnore[l.code] != nil, "\(l.code)")
        }
        #expect(MacRufusStrings.abortRetryIgnore["ko-KR"]?.0 == "중단")
    }

    /// err_helper_crash with an empty, a short and a long standard error, in every locale: the status and the
    /// text are arguments, never part of the format (a "%s" in stderr stays literal).
    @Test func helperCrashMessage() {
        let long = String(repeating: "dyld: Library not loaded %s %n %@ ", count: 400)
        for l in Self.file.locales {
            let loc = Localization(file: Self.file, code: l.code)
            for err in ["", "  the helper did not start\n", long] {
                let s = loc.helperCrash(status: 139, stderr: err)
                #expect(s.contains("(139)"))
                #expect(s.hasSuffix("(139). " + err.trimmingCharacters(in: .whitespacesAndNewlines)))
                #expect(!s.contains("(null)"))
            }
        }
        #expect(Localization(file: Self.file, code: "en-US").helperCrash(status: 1, stderr: " x \n")
                == "The privileged helper stopped unexpectedly (1). x")
    }
}
