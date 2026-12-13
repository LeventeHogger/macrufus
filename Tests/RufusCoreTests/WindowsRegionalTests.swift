import Foundation
import Testing
@testable import RufusCore

/// "Use the same regional options as this user's" (wue.c): macOS settings → what Windows would report. LCIDs and
/// names from Microsoft's [MS-LCID]; KLIDs and input profiles from "Keyboard identifiers and input method editors
/// for Windows" and "Default input profiles (input locales) in Windows"; UI languages from "Available language
/// packs for Windows".
@Suite struct WindowsRegionalTests {
    struct Case: CustomStringConvertible {
        let ui: String, locale: String, keyboard: String
        let input: String, user: String, uiLanguage: String
        var description: String { "\(ui) / \(locale) / \(keyboard)" }
    }

    static let matrix: [Case] = [
        // English UI, Hungarian region, US keyboard: no neutral "en" (0x0009) anywhere, no en-HU UI language
        Case(ui: "en-HU", locale: "en_HU", keyboard: "com.apple.keylayout.US", input: "00000409", user: "hu-HU", uiLanguage: "en-US"),
        Case(ui: "hu-HU", locale: "hu_HU", keyboard: "com.apple.keylayout.Hungarian", input: "0000040e", user: "hu-HU", uiLanguage: "hu-HU"),
        Case(ui: "hu-HU", locale: "hu_HU", keyboard: "com.apple.keylayout.Hungarian-QWERTY", input: "0000040e", user: "hu-HU", uiLanguage: "hu-HU"),
        Case(ui: "en-US", locale: "en_US", keyboard: "com.apple.keylayout.USInternational-PC", input: "00000409", user: "en-US", uiLanguage: "en-US"),
        Case(ui: "en-US", locale: "en_US", keyboard: "com.apple.keylayout.Dvorak", input: "00000409", user: "en-US", uiLanguage: "en-US"),
        Case(ui: "en-GB", locale: "en_GB", keyboard: "com.apple.keylayout.British", input: "00000809", user: "en-GB", uiLanguage: "en-GB"),
        Case(ui: "en-AU", locale: "en_AU", keyboard: "com.apple.keylayout.Australian", input: "00000c09", user: "en-AU", uiLanguage: "en-GB"),
        Case(ui: "en-DE", locale: "en_DE", keyboard: "com.apple.keylayout.ABC-QWERTZ", input: "00000407", user: "de-DE", uiLanguage: "en-US"),
        Case(ui: "de-DE", locale: "de_DE", keyboard: "com.apple.keylayout.German", input: "00000407", user: "de-DE", uiLanguage: "de-DE"),
        Case(ui: "de-CH", locale: "de_CH", keyboard: "com.apple.keylayout.SwissGerman", input: "00000807", user: "de-CH", uiLanguage: "de-DE"),
        Case(ui: "de-AT", locale: "de_AT", keyboard: "com.apple.keylayout.Austrian", input: "00000c07", user: "de-AT", uiLanguage: "de-DE"),
        Case(ui: "fr-FR", locale: "fr_FR", keyboard: "com.apple.keylayout.French-PC", input: "0000040c", user: "fr-FR", uiLanguage: "fr-FR"),
        Case(ui: "fr-CA", locale: "fr_CA", keyboard: "com.apple.keylayout.Canadian-CSA", input: "00000c0c", user: "fr-CA", uiLanguage: "fr-CA"),
        Case(ui: "es-ES", locale: "es_ES", keyboard: "com.apple.keylayout.Spanish-ISO", input: "00000c0a", user: "es-ES", uiLanguage: "es-ES"),
        Case(ui: "es-MX", locale: "es_MX", keyboard: "com.apple.keylayout.LatinAmerican", input: "0000080a", user: "es-MX", uiLanguage: "es-MX"),
        Case(ui: "es-419", locale: "es_AR", keyboard: "com.apple.keylayout.LatinAmerican", input: "0000080a", user: "es-AR", uiLanguage: "es-MX"),
        Case(ui: "it-IT", locale: "it_IT", keyboard: "com.apple.keylayout.Italian-Pro", input: "00000410", user: "it-IT", uiLanguage: "it-IT"),
        Case(ui: "pt-PT", locale: "pt_PT", keyboard: "com.apple.keylayout.Portuguese", input: "00000816", user: "pt-PT", uiLanguage: "pt-PT"),
        Case(ui: "pt-BR", locale: "pt_BR", keyboard: "com.apple.keylayout.Brazilian-ABNT2", input: "00000416", user: "pt-BR", uiLanguage: "pt-BR"),
        Case(ui: "pl-PL", locale: "pl_PL", keyboard: "com.apple.keylayout.PolishPro", input: "00000415", user: "pl-PL", uiLanguage: "pl-PL"),
        Case(ui: "cs-CZ", locale: "cs_CZ", keyboard: "com.apple.keylayout.Czech-QWERTY", input: "00000405", user: "cs-CZ", uiLanguage: "cs-CZ"),
        Case(ui: "sk-SK", locale: "sk_SK", keyboard: "com.apple.keylayout.Slovak", input: "0000041b", user: "sk-SK", uiLanguage: "sk-SK"),
        Case(ui: "ru-RU", locale: "ru_RU", keyboard: "com.apple.keylayout.RussianWin", input: "00000419", user: "ru-RU", uiLanguage: "ru-RU"),
        Case(ui: "uk-UA", locale: "uk_UA", keyboard: "com.apple.keylayout.Ukrainian-PC", input: "00000422", user: "uk-UA", uiLanguage: "uk-UA"),
        Case(ui: "el-GR", locale: "el_GR", keyboard: "com.apple.keylayout.Greek", input: "00000408", user: "el-GR", uiLanguage: "el-GR"),
        Case(ui: "tr-TR", locale: "tr_TR", keyboard: "com.apple.keylayout.Turkish-QWERTY-PC", input: "0000041f", user: "tr-TR", uiLanguage: "tr-TR"),
        Case(ui: "ja-JP", locale: "ja_JP", keyboard: "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese", input: "00000411", user: "ja-JP", uiLanguage: "ja-JP"),
        Case(ui: "ko-KR", locale: "ko_KR", keyboard: "com.apple.inputmethod.Korean.2SetKorean", input: "00000412", user: "ko-KR", uiLanguage: "ko-KR"),
        Case(ui: "zh-Hans-CN", locale: "zh-Hans_CN", keyboard: "com.apple.inputmethod.SCIM.ITABC", input: "00000804", user: "zh-CN", uiLanguage: "zh-CN"),
        Case(ui: "zh-Hant-TW", locale: "zh-Hant_TW", keyboard: "com.apple.inputmethod.TCIM.Zhuyin", input: "00000404", user: "zh-TW", uiLanguage: "zh-TW"),
        Case(ui: "zh-Hant-HK", locale: "zh-Hant_HK", keyboard: "com.apple.inputmethod.TYIM.Cangjie", input: "00000c04", user: "zh-HK", uiLanguage: "zh-TW"),
        Case(ui: "he-IL", locale: "he_IL", keyboard: "com.apple.keylayout.Hebrew-PC", input: "0000040d", user: "he-IL", uiLanguage: "he-IL"),
        Case(ui: "ar-SA", locale: "ar_SA", keyboard: "com.apple.keylayout.ArabicPC", input: "00000401", user: "ar-SA", uiLanguage: "ar-SA"),
        // Serbian: Cyrillic by default on macOS; Windows only has a Latin language pack
        Case(ui: "sr-RS", locale: "sr_RS", keyboard: "com.apple.keylayout.Serbian", input: "0000281a", user: "sr-Cyrl-RS", uiLanguage: "sr-Latn-RS"),
        Case(ui: "sr-Latn-RS", locale: "sr-Latn_RS", keyboard: "com.apple.keylayout.Serbian-Latin", input: "0000241a", user: "sr-Latn-RS", uiLanguage: "sr-Latn-RS"),
        Case(ui: "nb-NO", locale: "nb_NO", keyboard: "com.apple.keylayout.Norwegian", input: "00000414", user: "nb-NO", uiLanguage: "nb-NO"),
        Case(ui: "sv-SE", locale: "sv_SE", keyboard: "com.apple.keylayout.Swedish-Pro", input: "0000041d", user: "sv-SE", uiLanguage: "sv-SE"),
        Case(ui: "da-DK", locale: "da_DK", keyboard: "com.apple.keylayout.Danish", input: "00000406", user: "da-DK", uiLanguage: "da-DK"),
        Case(ui: "fi-FI", locale: "fi_FI", keyboard: "com.apple.keylayout.Finnish", input: "0000040b", user: "fi-FI", uiLanguage: "fi-FI"),
        Case(ui: "nl-NL", locale: "nl_NL", keyboard: "com.apple.keylayout.Dutch", input: "00000413", user: "nl-NL", uiLanguage: "nl-NL"),
        // A language without a Windows language pack (Catalan: an interface pack) and a region override
        Case(ui: "ca-ES", locale: "ca_ES", keyboard: "com.apple.keylayout.Spanish-ISO", input: "00000c0a", user: "ca-ES", uiLanguage: "en-US"),
        Case(ui: "en-US", locale: "en_US@rg=huzzzz", keyboard: "com.apple.keylayout.ABC", input: "00000409", user: "hu-HU", uiLanguage: "en-US"),
    ]

    @Test(arguments: matrix) func macSettings(_ c: Case) {
        let l = WindowsRegional.localeInfo(.init(preferredLanguages: [c.ui], localeIdentifier: c.locale, inputSourceID: c.keyboard,
                                                 timeZone: "Europe/Budapest"))
        #expect(l.inputLocale == c.input)
        #expect(l.userLocale == c.user && l.systemLocale == c.user)
        #expect(l.uiLanguage == c.uiLanguage)
        #expect(WindowsRegional.languagePacks.contains(l.uiLanguage))
        #expect(l.uiLanguageFallback == "en-US" && l.timeZone == "Central Europe Standard Time")
    }

    /// Windows reports region-specific LCIDs only: every user locale of the matrix is one
    @Test func onlyRegionSpecificLCIDs() throws {
        for c in Self.matrix {
            let v = try #require(WindowsLocale.lcid(c.user), "\(c.user)")
            #expect(WindowsLocale.hasRegion(lcid: v), "\(c.user)")
            #expect(UInt32(c.input, radix: 16).map { WindowsLocale.hasRegion(lcid: $0) } == true, "\(c.input)")
        }
    }

    /// Input sources missing from the table take the region-specific LCID of their language
    @Test func unknownInputSources() {
        #expect(WindowsRegional.inputLocale(sourceID: "com.apple.keylayout.Kazakh", languages: ["kk", "be"]) == "0000043f")
        #expect(WindowsRegional.inputLocale(sourceID: "com.example.layout", languages: ["uk"]) == "00000422")
        #expect(WindowsRegional.inputLocale(sourceID: "com.example.layout", languages: []) == "00000409")
    }

    /// The KLIDs of the table are the documented ones: low word a language ID with a region, layout variants in the
    /// high word; input languages are region-specific
    @Test func keyboardTable() {
        for k in WindowsRegional.keyboards {
            #expect(WindowsLocale.hasRegion(lcid: k.lang), "\(k.id)")
            #expect(k.klid & 0xFFFF != 0 && k.klid >> 16 <= 6, "\(k.id)")
        }
        #expect(WindowsRegional.keyboard("com.apple.keylayout.USInternational-PC")?.klid == 0x0002_0409)
        #expect(WindowsRegional.keyboard("com.apple.keylayout.Dvorak")?.klid == 0x0001_0409)
        #expect(WindowsRegional.keyboard("com.apple.keylayout.Spanish")?.klid == 0x0000_040A)
        #expect(Set(WindowsRegional.keyboards.map(\.id)).count == WindowsRegional.keyboards.count)
    }
}
