import Foundation
import Carbon

/// dos_locale.c SetDOSLocale(): the DOS keyboard and codepage for FreeDOS / MS-DOS, and the CONFIG.SYS /
/// AUTOEXEC.BAT that select them.
///
/// Rufus reads the Windows keyboard layout id (GetKeyboardLayoutNameA), the system language
/// (GetSystemDefaultLangID) and the OEM codepage (GetOEMCP). On macOS the GUI derives the same three values from the
/// current keyboard input source and the user's locale (`DOSLocale.currentMacInputs()`), resolves them with Rufus'
/// own tables (`resolveKeyboard`) and stores the result in `FormatJob.dosKeyboardLayout` / `dosCodePage`; the
/// helper then writes the files with `files(keyboard:codePage:freeDOS:)`.
public enum DOSLocale {
    /// The inputs of get_kb() / GetOEMCP() on a Mac.
    public struct Inputs: Sendable, Equatable {
        public var kbid: UInt32          // Windows KLID equivalent of the current keyboard layout
        public var systemLangID: UInt16  // GetSystemDefaultLangID() equivalent (primary language is enough)
        public var oemCodePage: Int      // GetOEMCP() equivalent
        public var sourceID: String      // the macOS input source id, for the log
        public init(kbid: UInt32, systemLangID: UInt16, oemCodePage: Int, sourceID: String) {
            self.kbid = kbid; self.systemLangID = systemLangID; self.oemCodePage = oemCodePage; self.sourceID = sourceID
        }
    }

    // MARK: - get_kb()

    /// get_kb(): three passes over the switch: the KLID, then PRIMARYLANGID(KLID), then the system's primary language.
    public static func keyboard(kbid: UInt32, systemLangID: UInt16, log: ((String) -> Void)? = nil) -> String {
        log?(String(format: "Windows KBID 0x%08x", kbid))
        var id = kbid
        for pass in 0..<3 {
            if let kb = DOSLocaleData.kbForKBID(id) { return kb }
            if pass == 0 {
                // If we didn't get a match 1st time around, try to match the primary language of the keyboard
                id = id & 0x3ff
            } else if pass == 1 {
                // If we still didn't get a match, use the system's primary language
                id = UInt32(systemLangID & 0x3ff)
                log?(String(format: "Unable to match KBID, trying LangID 0x%04x", id))
            }
        }
        log?("Unable to match KBID and LangID - defaulting to US")
        return "us"
    }

    // MARK: - SetDOSLocale()

    static func kbdrv(_ kb: String, freeDOS: Bool) -> Int? {
        (freeDOS ? DOSLocaleData.fdKB : DOSLocaleData.msKB).firstIndex { $0.contains(kb) }
    }
    /// kb_to_hr()
    public static func keyboardName(_ kb: String) -> String? { DOSLocaleData.kbHR.first { $0.0 == kb }?.1 }
    /// cp_to_hr()
    public static func codePageName(_ cp: Int) -> String? { DOSLocaleData.cpHR.first { $0.0 == cp }?.1 }

    /// The resolved choice: keyboard code, its KEYBOARD.SYS driver, codepage and its EGA file.
    public struct Choice: Sendable, Equatable {
        public var keyboard: String
        public var driver: String        // kbdrv_data[kbdrv].name
        public var codePage: Int
        public var ega: String
    }

    /// The keyboard/codepage resolution of SetDOSLocale() (before any file is written).
    public static func choose(keyboard kbIn: String, oemCodePage: Int, freeDOS: Bool, log: ((String) -> Void)? = nil) -> Choice {
        var kb = kbIn
        // We have a keyboard ID, but that doesn't mean it's supported
        var drv = kbdrv(kb, freeDOS: freeDOS)
        if drv == nil {
            log?("Keyboard id '\(kb)' is not supported - falling back to 'us'")
            kb = "us"
            drv = kbdrv(kb, freeDOS: freeDOS)   // Always succeeds
        }
        let d = drv!
        log?("Will use DOS keyboard '\(kb)' [\(keyboardName(kb) ?? "(null)")]")
        var cp = oemCodePage
        var ega = freeDOS ? DOSLocaleData.fdEGA(cp) : DOSLocaleData.msEGA(cp)
        if ega == nil {
            // We need to use the fallback CP from the keyboard we got above, as 437 is not always available
            log?("Unable to find an EGA file with codepage \(cp) [\(codePageName(cp) ?? "(null)")]")
            cp = DOSLocaleData.kbdrv[d].defaultCP
            ega = freeDOS ? "ega.cpx" : "ega.cpi"
        } else if freeDOS {
            // fd_upgrade_cp(): transliteration of the codepage (to add currency symbol, etc - FreeDOS only)
            if cp == 850 { cp = 858 }
        }
        log?("Will use codepage \(cp) [\(codePageName(cp) ?? "(null)")]")
        return Choice(keyboard: kb, driver: DOSLocaleData.kbdrv[d].name, codePage: cp, ega: ega!)
    }

    /// SetDOSLocale(path, bFreeDOS): the files to create in the volume root, with Rufus' content. Rufus writes
    /// them with fopen("w+") (text mode), so every "\n" becomes CRLF.
    public static func files(keyboard: String, codePage: Int, freeDOS: Bool, log: ((String) -> Void)? = nil) -> [(name: String, data: Data)] {
        let c = choose(keyboard: keyboard, oemCodePage: codePage, freeDOS: freeDOS, log: log)
        let us = keyboardName("us") ?? "", us437 = codePageName(437) ?? ""
        func crlf(_ s: String) -> Data {
            Data(s.replacingOccurrences(of: "\n", with: "\r\n").unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
        }
        if c.codePage == 437 && c.keyboard == "us" {
            // Nothing much to do if US/US - just notify in autoexec.bat
            let a = "@echo off\nset PATH=.;\\;\\LOCALE\necho Using \(us) keyboard with \(us437) codepage [437]\n"
            return [("AUTOEXEC.BAT", crlf(a))]
        }
        var cfg = ""
        if freeDOS {
            cfg += "!MENUCOLOR=7,0\nMENU\nMENU   FreeDOS Language Selection Menu\n"
            cfg += "MENU   " + String(repeating: "\u{CD}", count: 31) + "\nMENU\n"
        } else {
            cfg += "[MENU]\n"
        }
        cfg += "MENUDEFAULT=1,5\n"
        // Menu item max: 70 characters
        let item = freeDOS ? "MENU " : "MENUITEM="
        let sep = freeDOS ? ")" : ","
        cfg += "\(item)1\(sep) Use \(keyboardName(c.keyboard) ?? "(null)") keyboard with \(codePageName(c.codePage) ?? "(null)") codepage [\(c.codePage)]\n"
        cfg += "\(item)2\(sep) Use \(us) keyboard with \(us437) codepage [437]\n"
        cfg += freeDOS ? "MENU\n12?\n" : "[1]\ndevice=\\locale\\display.sys con=(ega,,1)\n[2]\n"
        var bat = "@echo off\nset PATH=.;\\;\\LOCALE\n"
        if freeDOS { bat += "display con=(ega,,1)\n" }
        bat += "GOTO %CONFIG%\n"
        bat += ":1\n"
        bat += "mode con codepage prepare=((\(c.codePage)) \\locale\\\(c.ega)) > NUL\n"
        bat += "mode con codepage select=\(c.codePage) > NUL\n"
        bat += "keyb \(c.keyboard),,\\locale\\\(c.driver)\n"
        bat += ":2\n"
        return [("CONFIG.SYS", crlf(cfg)), ("AUTOEXEC.BAT", crlf(bat))]
    }

    // MARK: - The Mac side (GUI)

    /// What the GUI stores in FormatJob.dosKeyboardLayout / dosCodePage: get_kb() resolved on the Mac's inputs, and
    /// the OEM codepage.
    public static func forCurrentMac(log: ((String) -> Void)? = nil) -> (keyboard: String, codePage: Int) {
        let i = currentMacInputs()
        log?("macOS keyboard input source '\(i.sourceID)'")
        return (keyboard(kbid: i.kbid, systemLangID: i.systemLangID, log: log), i.oemCodePage)
    }

    /// The current keyboard layout and locale of the Mac, translated to the values Windows would report.
    public static func currentMacInputs() -> Inputs {
        var sourceID = "", langs: [String] = []
        if let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() {
            if let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) {
                sourceID = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
            }
            if let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) {
                langs = Unmanaged<CFArray>.fromOpaque(p).takeUnretainedValue() as? [String] ?? []
            }
        }
        let locale = Locale.preferredLanguages.first ?? Locale.current.identifier
        return inputs(sourceID: sourceID, sourceLanguages: langs, locale: locale, region: Locale.current.region?.identifier)
    }

    /// Pure part of `currentMacInputs()`, for tests.
    public static func inputs(sourceID: String, sourceLanguages: [String], locale: String, region: String?) -> Inputs {
        let short = sourceID.replacingOccurrences(of: "com.apple.keylayout.", with: "")
        var kbid: UInt32
        if let k = macLayoutKLID[short] {
            kbid = k
        } else if let l = sourceLanguages.first, let id = langID(l) {
            // Unknown layout: its primary language, which get_kb() then matches in its 2nd pass
            kbid = UInt32(id)
        } else {
            kbid = 0x0409
        }
        let sys = langID(locale) ?? 0x09
        return Inputs(kbid: kbid, systemLangID: sys, oemCodePage: oemCodePage(locale: locale, region: region), sourceID: sourceID)
    }

    /// Windows primary language ids (PRIMARYLANGID, winnt.h LANG_*) for ISO 639-1 codes.
    static let langIDs: [String: UInt16] = [
        "ar": 0x01, "bg": 0x02, "ca": 0x03, "zh": 0x04, "cs": 0x05, "da": 0x06, "de": 0x07, "el": 0x08, "en": 0x09,
        "es": 0x0a, "fi": 0x0b, "fr": 0x0c, "he": 0x0d, "hu": 0x0e, "is": 0x0f, "it": 0x10, "ja": 0x11, "ko": 0x12,
        "nl": 0x13, "nb": 0x14, "no": 0x14, "nn": 0x14, "pl": 0x15, "pt": 0x16, "rm": 0x17, "ro": 0x18, "ru": 0x19,
        "hr": 0x1a, "sr": 0x1a, "bs": 0x1a, "sk": 0x1b, "sq": 0x1c, "sv": 0x1d, "th": 0x1e, "tr": 0x1f, "ur": 0x20,
        "id": 0x21, "uk": 0x22, "be": 0x23, "sl": 0x24, "et": 0x25, "lv": 0x26, "lt": 0x27, "tg": 0x28, "fa": 0x29,
        "vi": 0x2a, "hy": 0x2b, "az": 0x2c, "eu": 0x2d, "mk": 0x2f, "af": 0x36, "ka": 0x37, "fo": 0x38, "hi": 0x39,
        "mt": 0x3a, "ga": 0x3c, "ms": 0x3e, "kk": 0x3f, "ky": 0x40, "sw": 0x41, "tk": 0x42, "uz": 0x43, "tt": 0x44,
        "bn": 0x45, "pa": 0x46, "gu": 0x47, "ta": 0x49, "te": 0x4a, "kn": 0x4b, "ml": 0x4c, "mr": 0x4e, "mn": 0x50,
        "cy": 0x52, "km": 0x53, "lo": 0x54, "gl": 0x56, "si": 0x5b, "am": 0x5e, "ne": 0x61, "fy": 0x62, "ps": 0x63,
        "fil": 0x64, "ha": 0x68, "yo": 0x6a, "lb": 0x6e, "kl": 0x6f, "ig": 0x70, "ug": 0x80, "mi": 0x81, "br": 0x7e,
    ]
    static func langID(_ identifier: String) -> UInt16? {
        let lang = identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)?.lowercased() ?? ""
        return langIDs[lang]
    }

    /// GetOEMCP() as Windows sets it for the system locale of the Mac's region (LOCALE_IDEFAULTCODEPAGE,
    /// FATNames.CodePages), else for the user's locale. Locales without an OEM codepage report 65001 (as in Rufus when Windows' OEM codepage is UTF-8), which has no EGA file,
    /// so SetDOSLocale() uses the keyboard's default codepage.
    public static func oemCodePage(locale: String, region: String?) -> Int {
        let l = Locale(identifier: locale)
        let language = l.language.languageCode?.identifier ?? "en", script = l.language.script?.identifier
        // GetOEMCP() is the system locale's: the Mac's region stands for it, as for short FAT names
        if let r = region ?? l.region?.identifier,
           let w = FATNames.CodePages.systemLocaleDefaults(region: r, language: language, script: script) {
            return w.oem
        }
        return FATNames.CodePages.windowsDefaults(language: language, script: script, region: l.region?.identifier ?? region)?.oem ?? 65001
    }

    /// macOS keyboard layouts (com.apple.keylayout.*) → the Windows KLID of the equivalent layout.
    static let macLayoutKLID: [String: UInt32] = [
        "US": 0x0409, "ABC": 0x0409, "USExtended": 0x0409, "ABC-Extended": 0x0409, "USInternational-PC": 0x20409,
        "ABC-India": 0x4009, "Dvorak": 0x10409, "Dvorak-Left": 0x30409, "Dvorak-Right": 0x40409, "DVORAK-QWERTYCMD": 0x10409,
        "Colemak": 0x0409, "British": 0x0809, "British-PC": 0x0809, "Irish": 0x1809, "Irish-Extended": 0x1809,
        "Australian": 0x0409, "Canadian": 0x1009, "Canadian-CSA": 0x11009,
        "French": 0x040c, "French-PC": 0x040c, "French-numerical": 0x040c, "Belgian": 0x080c,
        "SwissFrench": 0x100c, "German": 0x0407, "Austrian": 0x0407, "SwissGerman": 0x0807,
        "Italian": 0x0410, "Italian-Pro": 0x0410, "Spanish": 0x040a, "Spanish-ISO": 0x040a,
        "Portuguese": 0x0816, "Brazilian": 0x0416, "Brazilian-ABNT2": 0x0416, "Brazilian-Pro": 0x0416,
        "Dutch": 0x0413, "Danish": 0x0406, "Norwegian": 0x0414, "NorwegianExtended": 0x0414, "NorwegianSami-PC": 0x0414,
        "Swedish": 0x041d, "Swedish-Pro": 0x041d, "SwedishSami-PC": 0x041d, "Finnish": 0x040b, "FinnishExtended": 0x040b,
        "FinnishSami-PC": 0x040b, "Icelandic": 0x040f, "Faroese": 0x0438,
        "Hungarian": 0x040e, "Hungarian-QWERTY": 0x1040e, "Polish": 0x10415, "PolishPro": 0x0415,
        "Czech": 0x0405, "Czech-QWERTY": 0x10405, "Slovak": 0x041b, "Slovak-QWERTY": 0x1041b,
        "Slovenian": 0x0424, "Croatian": 0x041a, "Croatian-PC": 0x041a, "Serbian": 0x0c1a, "Serbian-Latin": 0x081a,
        "Romanian": 0x0418, "Romanian-Standard": 0x10418, "Bulgarian": 0x30402, "Bulgarian-Phonetic": 0x20402,
        "Russian": 0x0419, "RussianWin": 0x0419, "Russian-Phonetic": 0x20419, "Ukrainian": 0x0422, "Ukrainian-PC": 0x20422,
        "Byelorussian": 0x0423, "Macedonian": 0x042f, "Greek": 0x0408, "GreekPolytonic": 0x60408,
        "Turkish": 0x1041f, "Turkish-QWERTY": 0x041f, "Turkish-QWERTY-PC": 0x041f, "Turkish-Standard": 0x1041f,
        "Hebrew": 0x040d, "Hebrew-PC": 0x040d, "Hebrew-QWERTY": 0x040d, "Arabic": 0x0401, "Arabic-PC": 0x0401,
        "Arabic-QWERTY": 0x0401, "Estonian": 0x0425, "Latvian": 0x0426, "Lithuanian": 0x0427, "Maltese": 0x043a,
        "Georgian-QWERTY": 0x0437, "Armenian-HMQWERTY": 0x042b, "Armenian-WesternQWERTY": 0x0001042b,
        "Kazakh": 0x043f, "Kyrgyz-Cyrillic": 0x0440, "Mongolian": 0x0450, "Tajik": 0x0428, "Turkmen": 0x0442,
        "Uyghur": 0x0480, "Persian": 0x0429, "Persian-ISIRI2901": 0x0429, "Afghan-Dari": 0x0429, "Pashto": 0x0463,
        "Urdu": 0x0420, "Devanagari": 0x0439, "Devanagari-QWERTY": 0x0439, "Hindi": 0x0439, "Bangla": 0x0445,
        "Bangla-QWERTY": 0x0445, "Gujarati": 0x0447, "Punjabi": 0x0446, "Tamil": 0x0449, "Telugu": 0x044a,
        "Kannada": 0x044b, "Malayalam": 0x044c, "Thai": 0x041e, "Thai-PattaChote": 0x0001041e, "Vietnamese": 0x042a,
        "Khmer": 0x0453, "Lao": 0x0454, "Azeri": 0x042c, "Uzbek-Cyrillic": 0x0843, "Welsh": 0x0452, "Irish-Gaelic": 0x0452,
        "Maori": 0x0481, "Hawaiian": 0x0475, "Inuktitut-Nunavut": 0x0001045d, "Sinhala": 0x045b, "Tibetan-Wylie": 0x0451,
        "Nepali": 0x0461, "Dhivehi-QWERTY": 0x0465, "Yiddish-QWERTY": 0x040d, "Sami-PC": 0x0001083b,
    ]
}
