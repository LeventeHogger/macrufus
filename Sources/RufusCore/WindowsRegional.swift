import Foundation

/// wue.c CreateUnattendXml(), UNATTEND_OOBE_INTERNATIONAL_MASK: "Use the same regional options as this user's".
/// Rufus writes what Windows reports for the user running it:
///   InputLocale  = HKCU\Keyboard Layout\Preload\1  (the first keyboard: "0000040e")
///   SystemLocale = ToLocaleName(GetSystemDefaultLCID())
///   UserLocale   = ToLocaleName(GetUserDefaultLCID())
///   UILanguage   = ToLocaleName(GetUserDefaultUILanguage())
///   UILanguageFallback = HKLM\…\Nls\Language\InstallLanguageFallback ("en-US")
/// MacRufus deviation: macOS has none of these; this maps the Mac's settings to the values Windows would report for
/// the same settings. Windows only reports region-specific LCIDs (never a neutral one like 0x0009 "en"), its UI
/// language is always one of its language packs, and Preload\1 holds the input language of the keyboard: its KLID
/// when that is the language's own layout ("0000040e"), otherwise the language ID, with the layout in
/// Keyboard Layout\Substitutes ("00000c0a" → 0000040a for Spanish).
public enum WindowsRegional {
    /// What the Mac reports
    public struct MacSettings: Sendable {
        public var preferredLanguages: [String]      // Locale.preferredLanguages: "en-HU", "zh-Hans-CN"
        public var localeIdentifier: String          // Locale.current.identifier: "en_HU", "zh-Hans_CN", "en_US@rg=huzzzz"
        public var inputSourceID: String             // the current keyboard input source: "com.apple.keylayout.US"
        public var inputSourceLanguages: [String]    // its kTISPropertyInputSourceLanguages
        public var timeZone: String                  // IANA
        public init(preferredLanguages: [String], localeIdentifier: String, inputSourceID: String,
                    inputSourceLanguages: [String] = [], timeZone: String = "UTC") {
            self.preferredLanguages = preferredLanguages; self.localeIdentifier = localeIdentifier
            self.inputSourceID = inputSourceID; self.inputSourceLanguages = inputSourceLanguages; self.timeZone = timeZone
        }
    }

    public static func localeInfo(_ s: MacSettings) -> LocaleInfo {
        let user = userLocale(s.localeIdentifier)
        return LocaleInfo(timeZone: WindowsLocale.windowsTimeZone(s.timeZone),
                          inputLocale: inputLocale(sourceID: s.inputSourceID, languages: s.inputSourceLanguages),
                          systemLocale: user, userLocale: user,
                          uiLanguage: uiLanguage(s.preferredLanguages.first ?? "en-US"), uiLanguageFallback: "en-US")
    }

    // MARK: Locales

    /// The LCID of exactly this language (and script) in this region, when Windows has one
    static func regionLCID(_ lang: String, _ script: String?, _ region: String) -> UInt32? {
        let script = script ?? Locale.Language(identifier: "\(lang)-\(region)").maximalIdentifier.split(separator: "-")
            .dropFirst().first.map(String.init).flatMap { $0.count == 4 ? $0 : nil }
        for c in [script.map { "\(lang)-\($0)-\(region)" }, "\(lang)-\(region)"].compactMap({ $0 }) {
            guard let v = WindowsLocale.lcid(c), WindowsLocale.hasRegion(lcid: v),
                  let name = WindowsLocale.icuName(lcid: v), name.hasPrefix(lang + "_"), name.hasSuffix("_" + region) else { continue }
            return v
        }
        return nil
    }

    /// GetUserDefaultLCID() for the Mac's formats: the language in the region; a combination Windows has no locale
    /// for (English in Hungary) gives the region's own language, then the language's own region.
    public static func userLocale(_ identifier: String) -> String {
        let loc = Locale(identifier: identifier)
        let lang = loc.language.languageCode?.identifier ?? "en"
        let script = loc.language.script?.identifier
        var lcid: UInt32?
        if let r = loc.region?.identifier {
            lcid = regionLCID(lang, script, r)
            if lcid == nil {
                let m = Locale.Language(identifier: "und-\(r)")
                if let l = m.maximalIdentifier.split(separator: "-").first.map(String.init) {
                    lcid = regionLCID(l, Locale.Language(identifier: m.maximalIdentifier).script?.identifier, r)
                }
            }
        }
        if lcid == nil, let v = Localization.lcidForLanguageTag(script.map { "\(lang)-\($0)" } ?? lang) { lcid = UInt32(v) }
        return lcid.flatMap { WindowsLocale.localeName(lcid: $0) } ?? "en-US"
    }

    /// The 38 Windows language packs ("Available language packs for Windows", Microsoft Learn)
    public static let languagePacks: Set<String> = [
        "ar-SA", "bg-BG", "cs-CZ", "da-DK", "de-DE", "el-GR", "en-GB", "en-US", "es-ES", "es-MX", "et-EE", "fi-FI",
        "fr-CA", "fr-FR", "he-IL", "hr-HR", "hu-HU", "it-IT", "ja-JP", "ko-KR", "lt-LT", "lv-LV", "nb-NO", "nl-NL",
        "pl-PL", "pt-BR", "pt-PT", "ro-RO", "ru-RU", "sk-SK", "sl-SI", "sr-Latn-RS", "sv-SE", "th-TH", "tr-TR",
        "uk-UA", "zh-CN", "zh-TW",
    ]

    /// GetUserDefaultUILanguage() for the first preferred macOS language: the Windows display language (language
    /// pack) of that language and region. Languages Windows only has as interface packs on top of another fall back
    /// to UILanguageFallback's en-US.
    public static func uiLanguage(_ tag: String) -> String {
        let l = Locale.Language(identifier: WindowsLocale.windowsTag(tag))
        let lang = l.languageCode?.identifier ?? "en"
        let region = l.region?.identifier
        let latinAmerica: Set<String> = ["419", "MX", "AR", "BO", "CL", "CO", "CR", "CU", "DO", "EC", "GT", "HN", "NI", "PA",
                                         "PE", "PR", "PY", "SV", "US", "UY", "VE"]
        switch lang {
        case "en": return ["GB", "IE", "AU", "NZ", "IN", "ZA"].contains(region ?? "") ? "en-GB" : "en-US"
        case "es": return latinAmerica.contains(region ?? "") ? "es-MX" : "es-ES"
        case "fr": return region == "CA" ? "fr-CA" : "fr-FR"
        case "pt": return region == nil || region == "BR" ? "pt-BR" : "pt-PT"
        case "zh": return l.script?.identifier == "Hant" || ["TW", "HK", "MO"].contains(region ?? "") ? "zh-TW" : "zh-CN"
        case "sr": return "sr-Latn-RS"
        case "nb", "no", "nn": return "nb-NO"
        case "iw": return "he-IL"
        default:
            return languagePacks.first { $0.hasPrefix(lang + "-") } ?? "en-US"
        }
    }

    // MARK: Keyboards

    /// macOS keyboard input sources → the Windows input language (Preload\1) and keyboard layout (KLID) of the
    /// same layout, from Microsoft's "Keyboard identifiers and input method editors for Windows" and "Default input
    /// profiles (input locales) in Windows". Input methods match by prefix.
    public static let keyboards: [(id: String, lang: UInt32, klid: UInt32)] = [
        // English
        ("keylayout.US", 0x0409, 0x0000_0409), ("keylayout.ABC", 0x0409, 0x0000_0409), ("keylayout.USExtended", 0x0409, 0x0000_0409),
        ("keylayout.Colemak", 0x0409, 0x0000_0409), ("keylayout.USInternational-PC", 0x0409, 0x0002_0409),
        ("keylayout.Dvorak", 0x0409, 0x0001_0409), ("keylayout.DVORAK-QWERTYCMD", 0x0409, 0x0001_0409),
        ("keylayout.Dvorak-Left", 0x0409, 0x0003_0409), ("keylayout.Dvorak-Right", 0x0409, 0x0004_0409),
        ("keylayout.British", 0x0809, 0x0000_0809), ("keylayout.British-PC", 0x0809, 0x0000_0809),
        ("keylayout.Australian", 0x0C09, 0x0000_0409), ("keylayout.Canadian", 0x1009, 0x0000_0409),
        ("keylayout.NewZealand", 0x1409, 0x0000_0409), ("keylayout.Irish", 0x1809, 0x0000_1809),
        ("keylayout.IrishExtended", 0x083C, 0x0000_1809), ("keylayout.ABC-India", 0x4009, 0x0000_4009),
        // German, French, Dutch
        ("keylayout.German", 0x0407, 0x0000_0407), ("keylayout.ABC-QWERTZ", 0x0407, 0x0000_0407),
        ("keylayout.German-DIN-2137", 0x0407, 0x0000_0407), ("keylayout.Austrian", 0x0C07, 0x0000_0407),
        ("keylayout.SwissGerman", 0x0807, 0x0000_0807), ("keylayout.SwissFrench", 0x100C, 0x0000_100C),
        ("keylayout.French", 0x040C, 0x0000_040C), ("keylayout.French-PC", 0x040C, 0x0000_040C),
        ("keylayout.French-numerical", 0x040C, 0x0000_040C), ("keylayout.ABC-AZERTY", 0x040C, 0x0000_040C),
        ("keylayout.Belgian", 0x080C, 0x0000_080C), ("keylayout.Canadian-CSA", 0x0C0C, 0x0001_1009),
        ("keylayout.CanadianFrench-PC", 0x0C0C, 0x0000_1009), ("keylayout.Dutch", 0x0413, 0x0000_0413),
        // Southern Europe
        ("keylayout.Spanish", 0x0C0A, 0x0000_040A), ("keylayout.Spanish-ISO", 0x0C0A, 0x0000_040A),
        ("keylayout.LatinAmerican", 0x080A, 0x0000_080A), ("keylayout.Italian", 0x0410, 0x0000_0410),
        ("keylayout.Italian-Pro", 0x0410, 0x0000_0410), ("keylayout.Portuguese", 0x0816, 0x0000_0816),
        ("keylayout.Brazilian", 0x0416, 0x0000_0416), ("keylayout.Brazilian-Pro", 0x0416, 0x0000_0416),
        ("keylayout.Brazilian-ABNT2", 0x0416, 0x0001_0416), ("keylayout.Greek", 0x0408, 0x0000_0408),
        ("keylayout.GreekPolytonic", 0x0408, 0x0006_0408), ("keylayout.Maltese", 0x043A, 0x0000_043A),
        ("keylayout.Albanian", 0x041C, 0x0000_041C),
        // Central and Eastern Europe
        ("keylayout.Hungarian", 0x040E, 0x0000_040E), ("keylayout.Hungarian-QWERTY", 0x040E, 0x0001_040E),
        ("keylayout.Polish", 0x0415, 0x0001_0415), ("keylayout.PolishPro", 0x0415, 0x0000_0415),
        ("keylayout.Czech", 0x0405, 0x0000_0405), ("keylayout.Czech-QWERTY", 0x0405, 0x0001_0405),
        ("keylayout.Slovak", 0x041B, 0x0000_041B), ("keylayout.Slovak-QWERTY", 0x041B, 0x0001_041B),
        ("keylayout.Slovenian", 0x0424, 0x0000_0424), ("keylayout.Slovenian-QWERTZ", 0x0424, 0x0000_0424),
        ("keylayout.Croatian", 0x041A, 0x0000_041A), ("keylayout.Croatian-PC", 0x041A, 0x0000_041A),
        ("keylayout.Serbian", 0x281A, 0x0000_0C1A), ("keylayout.Serbian-Latin", 0x241A, 0x0000_081A),
        ("keylayout.Macedonian", 0x042F, 0x0001_042F), ("keylayout.Bulgarian", 0x0402, 0x0003_0402),
        ("keylayout.Bulgarian-Phonetic", 0x0402, 0x0004_0402), ("keylayout.Romanian", 0x0418, 0x0000_0418),
        ("keylayout.Romanian-Standard", 0x0418, 0x0001_0418), ("keylayout.Russian", 0x0419, 0x0000_0419),
        ("keylayout.RussianWin", 0x0419, 0x0000_0419), ("keylayout.Russian-Phonetic", 0x0419, 0x0002_0419),
        ("keylayout.Ukrainian", 0x0422, 0x0002_0422), ("keylayout.Ukrainian-PC", 0x0422, 0x0002_0422),
        ("keylayout.Ukrainian-QWERTY", 0x0422, 0x0002_0422), ("keylayout.Byelorussian", 0x0423, 0x0000_0423),
        ("keylayout.Estonian", 0x0425, 0x0000_0425), ("keylayout.Latvian", 0x0426, 0x0002_0426),
        ("keylayout.Lithuanian", 0x0427, 0x0001_0427), ("keylayout.Lithuanian-LST1582", 0x0427, 0x0002_0427),
        // Nordic
        ("keylayout.Norwegian", 0x0414, 0x0000_0414), ("keylayout.NorwegianExtended", 0x0414, 0x0000_0414),
        ("keylayout.Swedish", 0x041D, 0x0000_041D), ("keylayout.Swedish-Pro", 0x041D, 0x0000_041D),
        ("keylayout.Danish", 0x0406, 0x0000_0406), ("keylayout.Finnish", 0x040B, 0x0000_040B),
        ("keylayout.FinnishExtended", 0x040B, 0x0000_040B), ("keylayout.Icelandic", 0x040F, 0x0000_040F),
        ("keylayout.Faroese", 0x0438, 0x0000_0406),
        // Turkish, Middle East
        ("keylayout.Turkish-QWERTY-PC", 0x041F, 0x0000_041F), ("keylayout.Turkish-QWERTY", 0x041F, 0x0000_041F),
        ("keylayout.Turkish", 0x041F, 0x0001_041F), ("keylayout.Turkish-Standard", 0x041F, 0x0001_041F),
        ("keylayout.Hebrew", 0x040D, 0x0002_040D), ("keylayout.Hebrew-PC", 0x040D, 0x0002_040D),
        ("keylayout.Hebrew-QWERTY", 0x040D, 0x0002_040D), ("keylayout.Arabic", 0x0401, 0x0000_0401),
        ("keylayout.ArabicPC", 0x0401, 0x0000_0401), ("keylayout.Arabic-QWERTY", 0x0401, 0x0000_0401),
        ("keylayout.Arabic-AZERTY", 0x1401, 0x0002_0401), ("keylayout.Arabic-NorthAfrica", 0x1401, 0x0002_0401),
        ("keylayout.Persian", 0x0429, 0x0000_0429), ("keylayout.Persian-QWERTY", 0x0429, 0x0000_0429),
        ("keylayout.Persian-ISIRI2901", 0x0429, 0x0005_0429),
        // Asia
        ("keylayout.Thai", 0x041E, 0x0000_041E), ("keylayout.Thai-QWERTY", 0x041E, 0x0000_041E),
        ("keylayout.Thai-PattaChote", 0x041E, 0x0001_041E), ("keylayout.Vietnamese", 0x042A, 0x0000_042A),
        ("inputmethod.VietnameseIM", 0x042A, 0x0000_042A), ("inputmethod.Kotoeri", 0x0411, 0x0000_0411),
        ("keylayout.KANA", 0x0411, 0x0000_0411), ("inputmethod.Korean", 0x0412, 0x0000_0412),
        ("keylayout.2SetHangul", 0x0412, 0x0000_0412), ("keylayout.3SetHangul", 0x0412, 0x0000_0412),
        ("keylayout.390Hangul", 0x0412, 0x0000_0412), ("keylayout.GJCRomaja", 0x0412, 0x0000_0412),
        ("keylayout.HNCRomaja", 0x0412, 0x0000_0412), ("inputmethod.SCIM", 0x0804, 0x0000_0804),
        ("keylayout.PinyinKeyboard", 0x0804, 0x0000_0804), ("keylayout.WubihuaKeyboard", 0x0804, 0x0000_0804),
        ("inputmethod.TCIM", 0x0404, 0x0000_0404), ("keylayout.ZhuyinBopomofo", 0x0404, 0x0000_0404),
        ("keylayout.ZhuyinEten", 0x0404, 0x0000_0404), ("keylayout.CangjieKeyboard", 0x0404, 0x0000_0404),
        ("keylayout.TraditionalPinyinKeyboard", 0x0404, 0x0000_0404),
        ("keylayout.TraditionalWubihuaKeyboard", 0x0404, 0x0000_0404), ("inputmethod.TYIM", 0x0C04, 0x0000_0404),
        ("keylayout.Devanagari", 0x0439, 0x0001_0439), ("keylayout.Devanagari-QWERTY", 0x0439, 0x0001_0439),
    ]

    /// The keyboard entry of an input source ID ("com.apple.keylayout.Hungarian"); input methods by prefix
    static func keyboard(_ sourceID: String) -> (lang: UInt32, klid: UInt32)? {
        let id = sourceID.hasPrefix("com.apple.") ? String(sourceID.dropFirst(10)) : sourceID
        if let k = keyboards.first(where: { $0.id == id }) { return (k.lang, k.klid) }
        if id.hasPrefix("inputmethod."), let k = keyboards.first(where: { $0.id.hasPrefix("inputmethod.") && id.hasPrefix($0.id) }) {
            return (k.lang, k.klid)
        }
        return nil
    }

    /// Preload\1 for the current input source: its Windows input language; a layout not in the table takes the
    /// region-specific LCID of its language.
    public static func inputLocale(sourceID: String, languages: [String]) -> String {
        if let k = keyboard(sourceID) { return String(format: "%08x", k.lang) }
        for l in languages where !l.isEmpty {
            if let v = Localization.lcidForLanguageTag(l) { return String(format: "%08x", v) }
        }
        return "00000409"
    }
}
