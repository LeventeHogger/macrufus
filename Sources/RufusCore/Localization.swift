import Foundation

// Port of Rufus' localization (parser.c get_supported_locales/get_loc_data_file, localization.c dispatch_loc_cmd/lmprintf).
//
// rufus.loc is a line based file:
//   l "<code>" "<name>" <lcid>, <lcid>…   starts a locale block
//   v <major>.<minor>                      version
//   b "<code>"                             base locale: load it first, then override (localization.c:265-273)
//   a "<attrs>"                            attributes, "r" = right to left
//   g <IDD_…>                              current dialog group
//   t <ID> "<text>"                        text for a control (or the dialog itself) of the current group, or a MSG_xxx
// Strings may continue on the next line with a leading quote (collated, parser.c:520-525).
// Escapes: \n → newline, \" → ", \\ → \, anything else is dropped (parser.c:492-515).

/// One `l` block of rufus.loc.
public struct LocaleEntry: Sendable, Hashable {
    public var code: String          // "hu-HU"
    public var name: String          // "Hungarian (Magyar)"
    public var lcids: [Int]          // Windows LCIDs this locale serves
    public var version: String       // "4.14"
    public var base: String?         // "en-US"
    public var rtl: Bool             // a "r"
    /// LOC_NEEDS_UPDATE: the version is older than the first locale's (parser.c:330-349)
    public var needsUpdate = false
    /// MSG_000 + n → text (only the entries present in this block).
    public var messages: [Int: String]
    /// group (IDD_…) → control id (IDC_…/IDS_…/IDOK/the group itself) → text.
    public var controls: [String: [String: String]]
}

/// The parsed loc file: all locales in file order (the language menu order, ui.c ShowLanguageMenu).
public struct LocFile: Sendable {
    public var locales: [LocaleEntry]

    public init(locales: [LocaleEntry]) { self.locales = locales }

    public func locale(named code: String) -> LocaleEntry? { locales.first { $0.code == code } }

    /// get_locale_from_lcid(lcid, fallback): first locale whose LCID list contains `lcid`, else the first locale.
    public func locale(lcid: Int, fallback: Bool = true) -> LocaleEntry? {
        if let l = locales.first(where: { $0.lcids.contains(lcid) }) { return l }
        return fallback ? locales.first : nil
    }

    // MARK: Parsing

    public static func parse(_ text: String) -> LocFile {
        var text = text
        return text.withUTF8 { parse(bytes: $0) }
    }

    // The parser works on UTF-8 bytes: rufus.loc is 1.4 MB, and walking it by Characters took ~0.15 s at launch.
    // Every syntax character is ASCII, and continuation bytes (0x80-0xBF) never equal one.
    static func parse(bytes b: UnsafeBufferPointer<UInt8>) -> LocFile {
        var locales: [LocaleEntry] = []
        var cur: LocaleEntry?
        var group = ""
        // The text of the last `t` so that a continuation line can be appended to it.
        var lastKey: (group: String, key: String, isMsg: Int?)?

        func flush() { if let c = cur { locales.append(c) } }
        func isBlank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 }
        // Character.isWhitespace for ASCII (keys, versions and groups are ASCII)
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || (c >= 0x09 && c <= 0x0D) }
        func string(_ s: Int, _ e: Int) -> String { String(decoding: UnsafeBufferPointer(rebasing: b[s..<e]), as: UTF8.self) }
        func skipBlanks(_ i: Int, _ end: Int) -> Int { var i = i; while i < end && isBlank(b[i]) { i += 1 }; return i }
        /// One UTF-8 sequence: a lead byte and its continuation bytes
        func nextScalar(_ i: Int, _ end: Int) -> Int { var i = i + 1; while i < end && b[i] & 0xC0 == 0x80 { i += 1 }; return i }
        func token(_ i: Int, _ end: Int) -> Int { var e = i; while e < end && !isSpace(b[e]) { e += 1 }; return e }

        var ls = 0
        while ls <= b.count {
            // Lines end with LF or CRLF
            var le = ls
            while le < b.count && b[le] != 0x0A { le += 1 }
            let next = le + 1
            if le > ls && b[le - 1] == 0x0D { le -= 1 }
            defer { ls = next }
            let t = skipBlanks(ls, le)
            guard t < le else { lastKey = nil; continue }
            let first = b[t]
            if first == UInt8(ascii: "#") { continue }
            if first == UInt8(ascii: "\"") {
                // Continuation of the previous string
                guard let k = lastKey, cur != nil, let (s, _) = quoted(b, t, le) else { continue }
                if let m = k.isMsg { cur!.messages[m, default: ""] += s }
                else { cur!.controls[k.group, default: [:]][k.key, default: ""] += s }
                continue
            }
            var r = first < 0x80 ? t + 1 : nextScalar(t, le)
            guard r < le && isBlank(b[r]) else { lastKey = nil; continue }
            r = skipBlanks(r, le)
            switch first {
            case UInt8(ascii: "l"):
                flush()
                guard let (code, r1) = quoted(b, r, le), let (name, r2) = quoted(b, r1, le) else { cur = nil; continue }
                let lcids = string(r2, le).split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\t" })
                    .compactMap { s -> Int? in
                        let t = s.lowercased()
                        return t.hasPrefix("0x") ? Int(t.dropFirst(2), radix: 16) : Int(t)
                    }
                cur = LocaleEntry(code: code, name: name, lcids: lcids, version: "", base: nil, rtl: false,
                                  messages: [:], controls: [:])
                group = ""
                lastKey = nil
            case UInt8(ascii: "v"):
                // "[v]ersion was already provided": the first one counts
                if cur?.version.isEmpty == true { cur?.version = string(r, token(r, le)) }
            case UInt8(ascii: "b"):
                cur?.base = quoted(b, r, le)?.0
            case UInt8(ascii: "a"):
                if let a = quoted(b, r, le)?.0, a.contains("r") { cur?.rtl = true }
            case UInt8(ascii: "g"):
                group = string(r, token(r, le))
                lastKey = nil
            case UInt8(ascii: "t"):
                guard cur != nil else { continue }
                let ke = token(r, le)
                let key = string(r, ke)
                guard let (s, _) = quoted(b, skipBlanks(ke, le), le) else { continue }
                if key.hasPrefix("MSG_"), let n = Int(key.dropFirst(4)) {
                    cur!.messages[n] = s
                    lastKey = (group, key, n)
                } else {
                    cur!.controls[group, default: [:]][key] = s
                    lastKey = (group, key, nil)
                }
            default:
                break
            }
        }
        flush()
        return LocFile(locales: versioned(locales))
    }

    /// get_supported_locales (parser.c:330-364): a block without a valid `v <major>.<minor>` is ignored; the first
    /// version is the base, and an older one marks its locale LOC_NEEDS_UPDATE.
    static func versioned(_ locales: [LocaleEntry]) -> [LocaleEntry] {
        func parse(_ v: String) -> (Int, Int)? {
            let n = v.split(separator: ",", omittingEmptySubsequences: false)
                .flatMap { $0.split(separator: ".", omittingEmptySubsequences: false) }
            guard n.count == 2, let a = Int(n[0]), let b = Int(n[1]) else { return nil }
            return (a, b)
        }
        var base: (Int, Int)?
        var out: [LocaleEntry] = []
        for var l in locales {
            guard let v = parse(l.version) else { continue }
            if let b = base { l.needsUpdate = v.0 < b.0 || (v.0 == b.0 && v.1 < b.1) } else { base = v }
            out.append(l)
        }
        return out
    }

    /// The entry of the language menu (ui.c ShowLanguageMenu): in a right-to-left UI, the name of a left-to-right
    /// language "English (Native)" is shown as LRE "(Native) " PDF "English " (strtok on "()").
    public func languageMenuTitle(_ e: LocaleEntry, rtlMode: Bool) -> String {
        guard rtlMode && !e.rtl else { return e.name }
        let tokens = e.name.split(whereSeparator: { $0 == "(" || $0 == ")" }).map(String.init)
        let l = tokens.first ?? "", r = tokens.count > 1 ? tokens[1] : "(null)"
        return "\u{202A}(\(r)) \u{202C}\(l)"
    }

    /// Reads a quoted string with Rufus' escapes from `b[i..<end]`; returns the string and the index after the closing
    /// quote.
    static func quoted(_ b: UnsafeBufferPointer<UInt8>, _ i: Int, _ end: Int) -> (String, Int)? {
        var i = i
        while i < end && (b[i] == 0x20 || b[i] == 0x09) { i += 1 }
        guard i < end && b[i] == UInt8(ascii: "\"") else { return nil }
        i += 1
        var out: [UInt8] = []
        var run = i                 // start of the bytes not copied yet
        while i < end {
            let c = b[i]
            if c == UInt8(ascii: "\\") {
                out.append(contentsOf: UnsafeBufferPointer(rebasing: b[run..<i]))
                i += 1
                guard i < end else { run = i; break }
                switch b[i] {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "\""): out.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): out.append(UInt8(ascii: "\\"))
                default: break          // ignore any other escape sequence
                }
                // Skip the whole escaped character
                i += 1
                while i < end && b[i] & 0xC0 == 0x80 { i += 1 }
                run = i
            } else if c == UInt8(ascii: "\"") {
                out.append(contentsOf: UnsafeBufferPointer(rebasing: b[run..<i]))
                return (String(decoding: out, as: UTF8.self), i + 1)
            } else {
                i += 1
            }
        }
        out.append(contentsOf: UnsafeBufferPointer(rebasing: b[run..<i]))
        return (String(decoding: out, as: UTF8.self), end)
    }
}

/// The active translation: the selected locale merged over its base (en-US), like Rufus' msg_table.
public final class Localization: @unchecked Sendable {
    public let file: LocFile
    public let locale: LocaleEntry
    public let english: LocaleEntry
    public var rtl: Bool { locale.rtl }
    /// The default locale (the first of the file, en-US): msg_table == default_msg_table
    public let isDefault: Bool
    private var messages: [Int: String] = [:]
    private var controls: [String: [String: String]] = [:]
    /// default_msg_table
    private let englishMessages: [Int: String]
    /// MacRufus-only strings (not in rufus.loc): English plus Hungarian, English fallback.
    private let extra: [String: String]

    public init(file: LocFile, code: String) {
        self.file = file
        let loc = file.locale(named: code) ?? file.locales.first ?? LocaleEntry(code: "en-US", name: "English (English)",
            lcids: [0x0409], version: "", base: nil, rtl: false, messages: [:], controls: [:])
        locale = loc
        english = file.locale(named: "en-US") ?? loc
        isDefault = loc.code == (file.locales.first?.code ?? loc.code)
        // b "en-US" loads the base block first, then this block overrides it
        var chain: [LocaleEntry] = []
        var l: LocaleEntry? = loc
        var seen = Set<String>()
        while let c = l, !seen.contains(c.code) {
            chain.insert(c, at: 0); seen.insert(c.code)
            l = c.base.flatMap { file.locale(named: $0) }
        }
        for c in chain {
            messages.merge(c.messages) { _, new in new }
            for (g, d) in c.controls { controls[g, default: [:]].merge(d) { _, new in new } }
        }
        // Rufus does not apply dialog commands for the default locale (dispatch_loc_cmd skips them while
        // msg_table == default_msg_table): its dialogs keep the rufus.rc texts, which the en-US block repeats
        // except here
        if isDefault {
            for (g, d) in Self.rcTexts { controls[g, default: [:]].merge(d) { _, rc in rc } }
        }
        englishMessages = english.messages
        extra = MacRufusStrings.table(for: loc.code)
    }

    /// rufus.rc texts that differ from the en-US block (IDC_SELECT, IDC_START and IDCANCEL differ in case only,
    /// and are upper-cased anyway).
    static let rcTexts: [String: [String: String]] = ["IDD_DIALOG": ["IDS_IMAGE_OPTION_TXT": "Image option"]]

    /// Loads rufus.loc from the app bundle (Contents/Resources/loc/rufus.loc) or, in debug builds, the source tree.
    public static func loadFile(bundle: Bundle = .main) -> LocFile {
        var candidates: [URL] = []
        if let r = bundle.resourceURL { candidates.append(r.appendingPathComponent("loc/rufus.loc")) }
        #if DEBUG
        // Development builds and tests read the source tree (release builds must not embed the build path)
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/loc/rufus.loc")
        candidates.append(src)
        #endif
        candidates.append(Paths.resource("loc/rufus.loc"))
        for u in candidates {
            if let d = try? Data(contentsOf: u) { return LocFile.parse(String(decoding: d, as: UTF8.self)) }
        }
        return LocFile(locales: [])
    }

    // MARK: Lookups

    /// Raw format string of MSG_nnn (nil if absent in the locale and its base).
    public func format(_ id: Int) -> String? { messages[id] }

    /// lmprintf(MSG_nnn, …). Missing ids give "MSG_nnn UNTRANSLATED". RTL locales wrap the text in RLE … PDF.
    public func msg(_ id: Int, _ args: CArg...) -> String { msg(id, args: args) }

    public func msg(_ id: Int, args: [CArg]) -> String {
        // MSG_000 is the pass-through "%s" (localization.c default_msg_table[0])
        guard let f = id == 0 ? "%s" : messages[id] else { return String(format: "MSG_%03d UNTRANSLATED", id) }
        let s = CFormat.format(f, args)
        return rtl && !isDefault ? "\u{202B}" + s + "\u{202C}" : s
    }

    /// MSG_018 / MSG_019 ("Your version: %d.%d (Build %d)") with a MacRufus version: the part of the translated
    /// format from its first %d to its last (and a closing parenthesis right after it) becomes `version`, so the
    /// line reads "Your version: 1.0.0" in every language.
    public func versionMsg(_ id: Int, version: String) -> String {
        guard let f = messages[id] else { return String(format: "MSG_%03d UNTRANSLATED", id) }
        var s = f
        if let first = f.range(of: "%d"), let last = f.range(of: "%d", options: .backwards) {
            var end = last.upperBound
            if end < f.endIndex, f[end] == ")" { end = f.index(after: end) }
            s = f.replacingCharacters(in: first.lowerBound..<end, with: version)
        }
        return rtl && !isDefault ? "\u{202B}" + s + "\u{202C}" : s
    }

    /// lmprintf(MSG_nnn | MSG_RTF) (localization.c:384-396): for RTF, the RTL wrapping adds \rtlch … \ltrch.
    public func msgRTF(_ id: Int, _ args: CArg...) -> String {
        let s = msg(id, args: args)
        return rtl && !isDefault && messages[id] != nil ? "\\rtlch" + s + "\\ltrch" : s
    }

    /// SizeToHumanReadable (stdio.c:475-507): the units are the raw MSG_020… strings (not lmprintf), English for
    /// the log (copy_to_log), with LRM around the number in right-to-left mode otherwise.
    public func sizeToHumanReadable(_ size: UInt64, copyToLog: Bool, fakeUnits: Bool) -> String {
        let u = copyToLog ? SizeUnits(units: (20...25).map { englishMessages[$0] ?? "" }, rtl: false) : sizeUnits
        return u.format(size, fakeUnits: fakeUnits)
    }

    /// The units of SizeToHumanReadable(…, copy_to_log = FALSE, …) in the selected language
    public var sizeUnits: SizeUnits { SizeUnits(units: (20...25).map { messages[$0] ?? "" }, rtl: rtl) }

    /// get_language_id (localization.c:640-652): the line logged when the selected locale serves the system UI
    /// language. MacRufus deviation: the other two cases (a Windows language pack is installed or not) have no
    /// macOS counterpart and log nothing; MacRufus' own dialogs are always in the selected language.
    public func languageIDLog(systemLCID: Int) -> String? {
        locale.lcids.contains(systemLCID) ? String(format: "Will use default UI locale 0x%04X", systemLCID) : nil
    }

    /// Text of a dialog control (`t IDC_… "…"` in group `g IDD_…`), with en-US fallback.
    public func control(_ group: String, _ id: String) -> String? { controls[group]?[id] }

    /// MacRufus-only string by key (see MacRufusStrings).
    public func extra(_ key: String, _ args: CArg...) -> String { extra(key, args: args) }

    public func extra(_ key: String, args: [CArg]) -> String {
        CFormat.format(extra[key] ?? MacRufusStrings.english[key] ?? key, args)
    }

    /// Renders a helper message (MSG id + arguments). An argument "@MSG_307" is itself localized.
    public func render(id: String, args: [String]) -> String {
        let a: [CArg] = args.map { s in
            if s.hasPrefix("@MSG_"), let n = Int(s.dropFirst(5)) { return .s(msg(n)) }
            // "@MSG_011|3|1|0|2": a message with arguments of its own, as lmprintf() nested in lmprintf()
            if s.hasPrefix("@MSG_"), case let f = s.dropFirst(5).split(separator: "|", omittingEmptySubsequences: false),
               f.count > 1, let n = Int(f[0]) {
                return .s(msg(n, args: Localization.coerce(format(n) ?? "", f.dropFirst().map { .s(String($0)) })))
            }
            return .s(s)
        }
        if id.hasPrefix("MSG_"), let n = Int(id.dropFirst(4)) {
            // Numeric arguments are sent as decimal text; convert them when the format wants a number.
            return msg(n, args: Localization.coerce(format(n) ?? "", a))
        }
        // A MacRufusStrings key, for helper steps Rufus has no message for
        if id.hasPrefix("macrufus:") {
            return extra(String(id.dropFirst(9)), args: a)
        }
        return CFormat.format(id, a)
    }

    /// The English text of a helper message, which PrintInfoDebug() and PrintStatusDebug() add to the log
    /// (localization.c:526-540, default_msg_table)
    public func renderEnglish(id: String, args: [String]) -> String {
        guard id.hasPrefix("MSG_"), let n = Int(id.dropFirst(4)), let f = english.messages[n] ?? format(n) else {
            return render(id: id, args: args)
        }
        let a: [CArg] = args.map { s in
            if s.hasPrefix("@MSG_"), let m = Int(s.dropFirst(5)) { return .s(english.messages[m] ?? msg(m)) }
            return .s(s)
        }
        return CFormat.format(f, Localization.coerce(f, a))
    }

    /// Converts string arguments to numbers where the format string expects %d/%u/%x/%f.
    static func coerce(_ fmt: String, _ args: [CArg]) -> [CArg] {
        let specs = CFormat.conversions(fmt)
        return args.enumerated().map { i, a in
            guard i < specs.count, case .s(let s) = a else { return a }
            switch specs[i] {
            case "d", "i", "u", "x", "X", "c", "o": return Int64(s).map { .i($0) } ?? a
            case "f", "e", "g", "F", "E", "G": return Double(s).map { .f($0) } ?? a
            default: return a
            }
        }
    }

    // MARK: Language choice

    /// The locale Rufus starts with (rufus.c:3672-3676, 3754-3756): the saved Locale setting by name
    /// (get_locale_from_name(name, TRUE): an unknown name gives the first locale), otherwise the system UI language
    /// by LCID (get_locale_from_lcid(lcid, TRUE): no match gives the first locale). `-l` gives a name or an LCID;
    /// Rufus reads the setting after it, so a saved setting wins over a `-l` name.
    public static func initialLocale(file: LocFile, saved: String?, commandLineName: String? = nil,
                                     commandLineLCID: Int? = nil,
                                     preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        let first = file.locales.first?.code ?? "en-US"
        if let s = saved, !s.isEmpty { return file.locale(named: s)?.code ?? first }
        if let n = commandLineName { return file.locale(named: n)?.code ?? first }
        let lcid = commandLineLCID ?? systemUILanguage(preferredLanguages: preferredLanguages).lcid
        return file.locale(lcid: lcid)?.code ?? first
    }

    /// GetUserDefaultUILanguage() and ToLocaleName() of it: the first preferred macOS language as the Windows UI
    /// language of that language and region. A tag without a Windows LCID gives LOCALE_CUSTOM_UNSPECIFIED.
    public static func systemUILanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> (lcid: Int, name: String) {
        let tag = WindowsLocale.windowsTag(preferredLanguages.first ?? "en-US")
        guard let v = lcidForLanguageTag(tag) else { return (0x1000, tag) }
        return (v, WindowsLocale.localeName(lcid: UInt32(v)) ?? tag)
    }

    /// "hu-HU" → 0x040E, "de-HU" → 0x0407, "zh-Hant" → 0x0404, "nb" → 0x0414, "sr" → 0x281A (sr-Cyrl-RS).
    /// Windows UI languages always have a region: macOS tags are completed with their likely script and region,
    /// and a region Windows has no LCID for falls back to the language's (and script's) likely region.
    public static func lcidForLanguageTag(_ tag: String) -> Int? {
        let lang = Locale.Language(identifier: WindowsLocale.windowsTag(tag))
        guard let l = lang.languageCode?.identifier else { return nil }
        let script = lang.script?.identifier
        func parts(_ id: String) -> (s: String?, r: String?) {
            let x = Locale.Language(identifier: id)
            return (x.script?.identifier, x.region?.identifier)
        }
        var candidates: [String] = []
        if let r = lang.region?.identifier {
            if let s = script ?? parts(lang.maximalIdentifier).s { candidates.append("\(l)-\(s)-\(r)") }
            candidates.append("\(l)-\(r)")
        }
        let def = parts(Locale.Language(identifier: script.map { "\(l)-\($0)" } ?? l).maximalIdentifier)
        if let r = def.r {
            if let s = def.s { candidates.append("\(l)-\(s)-\(r)") }
            candidates.append("\(l)-\(r)")
        }
        for c in candidates {
            if let v = WindowsLocale.lcid(c), WindowsLocale.hasRegion(lcid: v) { return Int(v) }
        }
        return nil
    }
}

/// printf-style formatting of Rufus format strings with typed arguments (%s %d %u %lu %x %X %c %f %%, flags, width, precision).
public enum CArg: Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral {
    case s(String), i(Int64), f(Double)
    public init(stringLiteral value: String) { self = .s(value) }
    public init(integerLiteral value: Int) { self = .i(Int64(value)) }
    public init(floatLiteral value: Double) { self = .f(value) }
}

public enum CFormat {
    /// The conversion characters of `fmt`, in order.
    static func conversions(_ fmt: String) -> [Character] {
        var out: [Character] = []
        let it = Array(fmt)
        var i = 0
        while i < it.count {
            if it[i] == "%" {
                i += 1
                if i < it.count && it[i] == "%" { i += 1; continue }
                while i < it.count && "-+ #0123456789.*hlzjtLI".contains(it[i]) { i += 1 }
                if i < it.count { out.append(it[i]) }
            }
            i += 1
        }
        return out
    }

    public static func format(_ fmt: String, _ args: [CArg]) -> String {
        var out = ""
        let chars = Array(fmt)
        var i = 0, argi = 0
        func next() -> CArg? { defer { argi += 1 }; return argi < args.count ? args[argi] : nil }
        while i < chars.count {
            let c = chars[i]
            guard c == "%" else { out.append(c); i += 1; continue }
            var j = i + 1
            if j < chars.count && chars[j] == "%" { out.append("%"); i = j + 1; continue }
            var flags = "", width = "", precision: String?
            while j < chars.count && "-+ #0".contains(chars[j]) { flags.append(chars[j]); j += 1 }
            while j < chars.count && chars[j].isNumber { width.append(chars[j]); j += 1 }
            if j < chars.count && chars[j] == "." {
                j += 1; var p = ""
                while j < chars.count && chars[j].isNumber { p.append(chars[j]); j += 1 }
                precision = p
            }
            while j < chars.count && "hlzjtLI".contains(chars[j]) { j += 1 }
            guard j < chars.count else { out.append(contentsOf: String(chars[i...])); break }
            let conv = chars[j]
            let spec = "%" + flags + width + (precision.map { "." + $0 } ?? "")
            let a = next()
            switch conv {
            case "s", "S":
                var s: String
                // A missing argument (a translation with more conversions than Rufus passes) prints nothing: Windows
                // would read whatever follows on the stack
                switch a { case .s(let v): s = v; case .i(let v): s = String(v); case .f(let v): s = String(v); case nil: s = "" }
                if let p = precision, let n = Int(p), s.count > n { s = String(s.prefix(n)) }
                if let w = Int(width), s.count < w {
                    let pad = String(repeating: " ", count: w - s.count)
                    s = flags.contains("-") ? s + pad : pad + s
                }
                out += s
            case "d", "i", "u", "x", "X", "o", "c":
                let v: Int64
                switch a { case .i(let x): v = x; case .f(let x): v = Int64(x); case .s(let x): v = Int64(x) ?? 0; case nil: v = 0 }
                if conv == "c" {
                    out += String(UnicodeScalar(UInt32(truncatingIfNeeded: v)).map { Character($0) } ?? " ")
                } else {
                    let c2 = conv == "i" ? "d" : String(conv)
                    let unsigned = conv == "u" || conv == "x" || conv == "X" || conv == "o"
                    out += unsigned ? String(format: spec + "ll" + c2, UInt64(bitPattern: v)) : String(format: spec + "ll" + c2, v)
                }
            case "f", "F", "e", "E", "g", "G":
                let v: Double
                switch a { case .f(let x): v = x; case .i(let x): v = Double(x); case .s(let x): v = Double(x) ?? 0; case nil: v = 0 }
                out += String(format: spec + String(conv), v)
            default:
                out.append(contentsOf: String(chars[i...j]))
            }
            i = j + 1
        }
        return out
    }
}

/// Strings MacRufus adds (no Rufus equivalent): English and Hungarian, English fallback for every other language.
public enum MacRufusStrings {
    public static let english: [String: String] = [
        "verify": "Verify after write",
        "verifying": "Verifying: %s",
        "err_helper_crash": "The privileged helper stopped unexpectedly (%d). %s",
        "err_auth": "Administrator authorization was cancelled.",
        "admin_prompt": "MacRufus wants to write to the selected drive.",
        "about_icons": "Toolbar icons: Axialis Fluent Pro 2018 Icon Set (CC BY-ND 4.0).",
        "about_port": "macOS port: MacRufus %s, based on Rufus %s by Pete Batard (GPLv3).\nMacRufus: https://github.com/LeventeHogger/macrufus\nRufus: https://github.com/pbatard/rufus",
        "update_manual": "Quit MacRufus and copy the new version from the disk image",
        "readonly_mount": "Note: the drive is mounted read-only so that macOS leaves it as written. To add files, eject it and plug it in again.",
        "err_app_gone": "MacRufus was moved to another disk, deleted or ejected while it was running, so it cannot start its helper. Quit MacRufus and open it again from where it is now.",
        "err_app_replaced": "MacRufus was replaced (for example by a newer version) while it was running. Quit MacRufus and open it again.",
        "privacy_denied": "macOS did not allow MacRufus to access '%s'.\n\nOpen System Settings > Privacy & Security > Files & Folders and turn on \"%s\" under MacRufus (or give MacRufus Full Disk Access), then try again.",
        "privacy_full": "macOS did not allow MacRufus to access '%s'.\n\nOpen System Settings > Privacy & Security > Full Disk Access, add MacRufus and turn it on, then try again.",
        "privacy_desktop": "Desktop Folder",
        "privacy_documents": "Documents Folder",
        "privacy_downloads": "Downloads Folder",
        "privacy_removableVolumes": "Removable Volumes",
        "privacy_networkVolumes": "Network Volumes",
    ]
    public static let hungarian: [String: String] = [
        "verify": "Ellenőrzés írás után",
        "verifying": "Ellenőrzés: %s",
        "err_helper_crash": "A rendszergazdai segédprogram váratlanul leállt (%d). %s",
        "err_auth": "A rendszergazdai engedélyezés megszakítva.",
        "admin_prompt": "A MacRufus írni szeretne a kiválasztott meghajtóra.",
        "about_icons": "Eszköztár ikonok: Axialis Fluent Pro 2018 ikonkészlet (CC BY-ND 4.0).",
        "about_port": "macOS port: MacRufus %s, Pete Batard Rufus %s programja alapján (GPLv3).\nMacRufus: https://github.com/LeventeHogger/macrufus\nRufus: https://github.com/pbatard/rufus",
        "update_manual": "Lépjen ki, majd másolja át az új verziót a lemezképből",
        "readonly_mount": "Megjegyzés: a meghajtó csak olvashatóan van csatolva, hogy a macOS ne módosítsa. Fájlok hozzáadásához adja ki, majd csatlakoztassa újra.",
        "err_app_gone": "A MacRufust futás közben másik lemezre helyezték át, törölték, vagy kiadták a lemezét, ezért nem tudja elindítani a segédprogramját. Lépjen ki a MacRufusból, és nyissa meg újra onnan, ahol most van.",
        "err_app_replaced": "A MacRufust futás közben lecserélték (például egy újabb verzióra). Lépjen ki a MacRufusból, és nyissa meg újra.",
        "privacy_denied": "A macOS nem engedte, hogy a MacRufus hozzáférjen ehhez: '%s'.\n\nNyissa meg a Rendszerbeállítások > Adatvédelem és biztonság > Fájlok és mappák részt, és a MacRufus alatt kapcsolja be ezt: „%s” (vagy adjon a MacRufusnak teljes lemezhozzáférést), majd próbálja újra.",
        "privacy_full": "A macOS nem engedte, hogy a MacRufus hozzáférjen ehhez: '%s'.\n\nNyissa meg a Rendszerbeállítások > Adatvédelem és biztonság > Teljes lemezhozzáférés részt, adja hozzá a MacRufust és kapcsolja be, majd próbálja újra.",
        "privacy_desktop": "Íróasztal mappa",
        "privacy_documents": "Dokumentumok mappa",
        "privacy_downloads": "Letöltések mappa",
        "privacy_removableVolumes": "Cserélhető kötetek",
        "privacy_networkVolumes": "Hálózati kötetek",
    ]

    /// Abort/Retry/Ignore: Rufus takes them from Windows (user32.dll.mui 802/803/804). These are the
    /// labels a Windows message box of that language shows (without the & accelerator).
    /// The labels of the system's UI language, as Rufus loads them from that language's user32.dll.mui
    /// (stdlg.c:676-682), whatever language Rufus itself is set to
    public static func abortRetryIgnoreLabels(systemLanguage: String = Localization.systemUILanguage().name)
        -> (String, String, String) {
        if let l = abortRetryIgnore[systemLanguage] { return l }
        let lang = systemLanguage.split(separator: "-").first.map(String.init) ?? ""
        if let k = abortRetryIgnore.keys.sorted().first(where: { $0.split(separator: "-").first.map(String.init) == lang }) {
            return abortRetryIgnore[k]!
        }
        return ("Abort", "Retry", "Ignore")
    }

    public static let abortRetryIgnore: [String: (String, String, String)] = [
        "en-US": ("Abort", "Retry", "Ignore"),
        "ar-SA": ("إيقاف", "إعادة المحاولة", "تجاهل"),
        "bg-BG": ("Прекрати", "Повтори", "Пренебрегни"),
        "zh-CN": ("中止", "重试", "忽略"),
        "zh-TW": ("中止", "重試", "略過"),
        "hr-HR": ("Prekini", "Pokušaj ponovo", "Zanemari"),
        "cs-CZ": ("Přerušit", "Opakovat", "Ignorovat"),
        "da-DK": ("Afbryd", "Prøv igen", "Ignorer"),
        "nl-NL": ("Afbreken", "Opnieuw", "Negeren"),
        "fi-FI": ("Keskeytä", "Yritä uudelleen", "Ohita"),
        "fr-FR": ("Abandonner", "Réessayer", "Ignorer"),
        "de-DE": ("Abbrechen", "Wiederholen", "Ignorieren"),
        "el-GR": ("Ματαίωση", "Επανάληψη", "Παράβλεψη"),
        "he-IL": ("בטל", "נסה שוב", "התעלם"),
        "hu-HU": ("Megszakítás", "Újra", "Kihagyás"),
        "id-ID": ("Batalkan", "Coba lagi", "Abaikan"),
        "it-IT": ("Interrompi", "Riprova", "Ignora"),
        "ja-JP": ("中止", "再試行", "無視"),
        "ko-KR": ("중단", "다시 시도", "무시"),
        "lv-LV": ("Pārtraukt", "Mēģināt vēlreiz", "Ignorēt"),
        "lt-LT": ("Nutraukti", "Kartoti", "Nepaisyti"),
        "ms-MY": ("Henti Paksa", "Cuba semula", "Abaikan"),
        "nb-NO": ("Avbryt", "Prøv igjen", "Ignorer"),
        "fa-IR": ("لغو", "امتحان مجدد", "نادیده گرفتن"),
        "pl-PL": ("Przerwij", "Ponów próbę", "Ignoruj"),
        "pt-BR": ("Anular", "Repetir", "Ignorar"),
        "pt-PT": ("Abortar", "Repetir", "Ignorar"),
        "ro-RO": ("Abandon", "Reîncercare", "Ignorare"),
        "ru-RU": ("Прервать", "Повторить", "Пропустить"),
        "sr-RS": ("Prekini", "Pokušaj ponovo", "Zanemari"),
        "sk-SK": ("Prerušiť", "Opakovať", "Ignorovať"),
        "sl-SI": ("Prekini", "Poskusi znova", "Prezri"),
        "es-ES": ("Anular", "Reintentar", "Omitir"),
        "sv-SE": ("Avbryt", "Försök igen", "Ignorera"),
        "th-TH": ("ยกเลิก", "ลองใหม่", "ละเว้น"),
        "tr-TR": ("Durdur", "Yeniden Dene", "Yoksay"),
        "uk-UA": ("Перервати", "Повторити", "Пропустити"),
        "vi-VN": ("Hủy bỏ", "Thử lại", "Bỏ qua"),
    ]

    public static func table(for code: String) -> [String: String] {
        var t = english
        if code == "hu-HU" { t.merge(hungarian) { _, n in n } }
        return t
    }
}
