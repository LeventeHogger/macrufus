import Foundation

/// How Windows' fastfat names a file on a FAT volume: whether the name is a valid 8.3 name, the NT case flags
/// (directory entry byte 0x0C) that spare a long name, and the short names RtlGenerate8dot3Name() generates
/// (~1 to ~4, then the checksum form). Measured against Windows 11 fastfat in WinPE.
public enum FATNames {
    /// Directory entry byte 0x0C: the base / the extension is stored upper case but shown lower case.
    public static let ntLowerBase: UInt8 = 0x08
    public static let ntLowerExt: UInt8 = 0x10

    /// Characters FsRtlIsFatDbcsLegal() refuses in a short name, besides '.', control characters and space.
    static let shortIllegal: Set<UInt16> = Set("\"*+,/:;<=>?[\\]|".utf16)

    /// Win32 path normalisation of a component: trailing dots and spaces are dropped (CreateFile("a.") opens "a").
    public static func win32Component(_ s: String) -> String {
        var u = Array(s.utf16)
        while let l = u.last, l == 0x2E || l == 0x20 { u.removeLast() }
        return String(decoding: u, as: UTF16.self)
    }

    /// RtlUpcaseUnicodeChar() for one UTF-16 unit: Windows' upcase table (NTFS' $UpCase), no expansions (ß stays
    /// ß, µ stays µ, ÿ is Ÿ).
    public static func upcase(_ c: UInt16) -> UInt16 {
        if c >= 0x61 && c <= 0x7A { return c - 0x20 }
        if c < 0x80 { return c }
        return upcaseTable[Int(c)]
    }
    static let upcaseTable = FormatExNTFS.upcaseTable()

    public static func upcase(_ s: String) -> [UInt16] { s.utf16.map(upcase) }

    static func isLower(_ c: UInt16) -> Bool { upcase(c) != c }
    static func isUpper(_ c: UInt16) -> Bool {
        guard let sc = Unicode.Scalar(c) else { return false }
        return String(Character(sc)).lowercased().utf16.first != c
    }

    /// The system code pages fastfat converts short names with: the OEM code page (GetOEMCP()) for a name stored
    /// as it is, the ANSI code page (GetACP()) for a generated one. Measured on a Hungarian Windows (OEM 852, ANSI
    /// 1250): "x.ááá" is stored as X.\xB5\xB5\xB5, but "ááá bbb.txt" as \xC1\xC1\xC1BBB~1.TXT.
    public struct CodePages: Sendable, Equatable {
        public let oem: UInt32
        public let ansi: UInt32
        public init(oem: UInt32, ansi: UInt32) { self.oem = oem; self.ansi = ansi }

        /// The code pages of the short names the volume writers make. The helper runs as root, whose locale is not
        /// the user's: it takes the ones the GUI chose (FormatJob.fatCodePages).
        nonisolated(unsafe) public static var current = CodePages(locale: .current)

        /// Windows takes them from its system locale ("Language for non-Unicode programs"), which Setup sets for
        /// the region, whatever the display language. A Mac has no system locale, so its region stands for it: the
        /// region's most likely language (CLDR, "und-HU" is hu-Latn-HU) is the system locale; where that is
        /// Unicode-only (hi-IN), the user's language in that region (en-IN); without a region or a match, the
        /// user's language; and en-US's code pages when nothing else fits.
        public init(locale: Locale) {
            let language = locale.language.languageCode?.identifier ?? "en", script = locale.language.script?.identifier
            if let r = locale.region?.identifier, let w = Self.systemLocaleDefaults(region: r, language: language, script: script) {
                self.init(oem: UInt32(w.oem), ansi: UInt32(w.ansi))
            } else if let w = Self.windowsDefaults(language: language, script: script, region: nil), w.oem != 65001 {
                self.init(oem: UInt32(w.oem), ansi: UInt32(w.ansi))
            } else {
                // A Unicode-only locale cannot be Windows' system locale: the code pages of en-US then
                self.init(oem: 437, ansi: 1252)
            }
        }

        /// The code pages of the Windows system locale for a region (see init(locale:)): nil when neither the
        /// region's likely language nor the user's language has a Windows locale with an OEM code page there.
        public static func systemLocaleDefaults(region: String, language: String, script: String?) -> (oem: Int, ansi: Int)? {
            let likely = Locale.Language(components: .init(languageCode: nil, script: nil, region: Locale.Region(region)))
            let m = Locale.Language(identifier: likely.maximalIdentifier)
            var candidates: [(String, String?)] = []
            if let l = m.languageCode?.identifier { candidates.append((l, m.script?.identifier)) }
            candidates.append((language, script))
            for (l, s) in candidates {
                if let w = windowsDefaults(language: l, script: s, region: region, exactRegion: true), w.oem != 65001 { return w }
            }
            return nil
        }

        /// LOCALE_IDEFAULTCODEPAGE and LOCALE_IDEFAULTANSICODEPAGE of the Windows locale closest to a language,
        /// script and region (language-Script-REGION, language-REGION, language-Script, language): 65001 for a
        /// Unicode-only locale, nil for a language Windows does not have. `exactRegion`: only locales of that region.
        public static func windowsDefaults(language: String, script: String?, region: String?,
                                           exactRegion: Bool = false) -> (oem: Int, ansi: Int)? {
            let l = language.lowercased()
            var candidates = [script.flatMap { s in region.map { "\(l)-\(s)-\($0)" } }, region.map { "\(l)-\($0)" }]
            if !exactRegion { candidates += [script.map { "\(l)-\($0)" }, l] }
            for case let n? in candidates { if let v = windowsLocales[n] { return v } }
            return nil
        }

        static let windowsLocales: [String: (oem: Int, ansi: Int)] = {
            var m: [String: (oem: Int, ansi: Int)] = [:]
            for line in LocaleCodePageData.table.split(separator: "\n") {
                let parts = line.split(separator: ":")
                let pages = parts[0].split(separator: " ")
                for n in parts[1].split(separator: " ") { m[String(n)] = (Int(pages[0])!, Int(pages[1])!) }
            }
            return m
        }()

        /// The bytes of one UTF-16 unit in a Windows code page; nil when the code page has no such character.
        /// Windows' own tables for the single-byte code pages (FATCodePageData, measured); CoreFoundation's for the
        /// double-byte ones. MacRufus deviation: CoreFoundation's tables of code pages 932, 936, 949 and 950 differ
        /// from Windows' in a few hundred characters.
        public func bytes(_ c: UInt16, _ cp: UInt32) -> [UInt8]? {
            if c < 0x80 { return [UInt8(c)] }
            if let t = CodePages.singleByteReverse[cp] { return t[c].map { [$0] } }
            let key = UInt64(cp) << 16 | UInt64(c)
            CodePages.lock.lock()
            defer { CodePages.lock.unlock() }
            if let hit = CodePages.cache[key] { return hit.isEmpty ? nil : hit }
            var out: [UInt8] = []
            let enc = CFStringConvertWindowsCodepageToEncoding(cp)
            if enc != kCFStringEncodingInvalidId, let s = CFStringCreateWithCharacters(nil, [c], 1) {
                var buf = [UInt8](repeating: 0, count: 4)
                var used: CFIndex = 0
                if CFStringGetBytes(s, CFRange(location: 0, length: 1), enc, 0, false, &buf, 4, &used) == 1, used > 0 {
                    out = Array(buf[0..<used])
                }
            }
            CodePages.cache[key] = out
            return out.isEmpty ? nil : out
        }
        nonisolated(unsafe) static var cache: [UInt64: [UInt8]] = [:]
        static let lock = NSLock()

        static let singleByteReverse: [UInt32: [UInt16: UInt8]] = FATCodePageData.singleByte.mapValues { high in
            var r: [UInt16: UInt8] = [:]
            for (i, c) in high.enumerated() where c != 0 { r[c] = UInt8(0x80 + i) }
            return r
        }

        /// WideCharToMultiByte()'s best fit for a character the code page lacks (Æ is A, ½ is 1 and µ is u in code
        /// page 852): the bytes and the character they stand for; nil when there is none.
        public func bestFit(_ c: UInt16, _ cp: UInt32) -> (bytes: [UInt8], char: UInt16)? {
            guard let b = CodePages.bestFits[cp]?[c] else { return nil }
            if b.count == 1, b[0] < 0x80 { return (b, UInt16(b[0])) }
            if b.count == 1, let t = FATCodePageData.singleByte[cp], t[Int(b[0]) - 0x80] != 0 { return (b, t[Int(b[0]) - 0x80]) }
            let enc = CFStringConvertWindowsCodepageToEncoding(cp)
            guard enc != kCFStringEncodingInvalidId, let s = String(bytes: b, encoding: String.Encoding(rawValue:
                CFStringConvertEncodingToNSStringEncoding(enc))), s.utf16.count == 1 else { return (b, 0x5F) }
            return (b, s.utf16.first!)
        }

        static let bestFits: [UInt32: [UInt16: [UInt8]]] = FATCodePageData.bestFit.mapValues { table in
            var m: [UInt16: [UInt8]] = [:]
            for w in table.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
                let p = w.split(separator: ":")
                var head = Substring(p[0]), n = 0, step = 0
                if let i = head.firstIndex(where: { $0 == "+" || $0 == "*" }) {
                    step = head[i] == "+" ? 1 : 0
                    n = Int(head[head.index(after: i)...])!
                    head = head[..<i]
                }
                let c = Int(head, radix: 16)!
                let hex = Array(p[1])
                let b = stride(from: 0, to: hex.count, by: 2).map { UInt8(String(hex[$0..<($0 + 2)]), radix: 16)! }
                for k in 0...n { m[UInt16(c + k)] = step == 1 ? [b[0] &+ UInt8(k)] : b }
            }
            return m
        }

        /// RtlUpcaseUnicodeToOemN() for one character, best fit included, then upper case: Ñ is N and µ is U in
        /// code page 852. The OEM bytes and the character they stand for.
        public func oem(_ c: UInt16) -> (bytes: [UInt8], char: UInt16)? {
            if let b = bytes(c, oem) { return (b, c) }
            guard let f = bestFit(c, oem) else { return nil }
            let u = FATNames.upcase(f.char)
            if u != f.char, let b = bytes(u, oem) { return (b, u) }
            return f
        }

        /// A character of a generated short name in the ANSI code page, best fit included and upper case: nil when
        /// it takes more than a byte or there is none.
        func ansi(_ c: UInt16) -> UInt8? {
            if let b = bytes(c, ansi) { return b.count == 1 ? b[0] : nil }
            guard let f = bestFit(c, ansi), f.bytes.count == 1 else { return nil }
            let u = FATNames.upcase(f.char)
            if u != f.char, let b = bytes(u, ansi), b.count == 1 { return b[0] }
            return f.bytes[0]
        }
    }

    /// The 11-byte short name fastfat stores when the upper case form of `name` is a valid 8.3 name in the OEM code
    /// page (FatSelectNames()), and the NT case flags. `longName`: an LFN is written as well, because a component
    /// mixes cases or a character is above 0x7F (FatEvaluateNameCase(), code page invariant; the flags are 0 then).
    /// nil when the name gets a generated short name.
    public static func shortForm(_ name: String, cp: CodePages = .current) -> (name: [UInt8], nt: UInt8, longName: Bool)? {
        let u = Array(name.utf16)
        guard !u.isEmpty, u.first != 0x2E else { return nil }
        let dots = u.indices.filter { u[$0] == 0x2E }
        guard dots.count <= 1 else { return nil }
        let base = dots.isEmpty ? u : Array(u[..<dots[0]])
        let ext = dots.isEmpty ? [] : Array(u[(dots[0] + 1)...])
        guard !base.isEmpty, !(dots.count == 1 && ext.isEmpty) else { return nil }
        func conv(_ part: [UInt16]) -> [UInt8]? {
            var out: [UInt8] = []
            for c in part {
                guard c > 0x20, !shortIllegal.contains(c), let o = cp.oem(upcase(c)) else { return nil }
                out += o.bytes
            }
            return out
        }
        guard let b = conv(base), let e = conv(ext), (1...8).contains(b.count), e.count <= 3 else { return nil }
        var nt: UInt8 = 0
        var longName = u.contains { $0 >= 0x80 }
        for (part, flag) in [(base, ntLowerBase), (ext, ntLowerExt)] {
            let lower = part.contains(where: isLower), upper = part.contains(where: isUpper)
            if lower && upper { longName = true }
            if lower { nt |= flag }
        }
        if longName { nt = 0 }
        var out = [UInt8](repeating: 0x20, count: 11)
        out.replaceSubrange(0..<b.count, with: b)
        out.replaceSubrange(8..<8 + e.count, with: e)
        if out[0] == 0xE5 { out[0] = 0x05 }
        return (out, nt, longName)
    }

    /// RtlGenerate8dot3Name(): the short names to try, in order, for a name that is not a valid 8.3 name.
    public struct Generator {
        let base: [UInt8]
        let ext: [UInt8]
        let checksum: UInt16
        var index = 0

        public init(_ name: String, cp: CodePages = .current) {
            var u = Array(name.utf16)
            // Leading dots go before the extension is looked for ("...dots" is DOTS~1)
            while u.first == 0x2E { u.removeFirst() }
            let dot = u.lastIndex(of: 0x2E) ?? u.count
            // Spaces and dots go; characters FAT refuses become "_". Other characters go through the OEM code page
            // and back as they are, best fit included, and are upper cased (RtlIsValidOemCharacter()); they go
            // when the code page has nothing for them (€ and 日 in 437 and 852), and are written in the ANSI code
            // page. Measured on Windows 11 with en-US (437, 1252) and hu-HU (852, 1250) as the system locale:
            // "Hosszú fájlnév.txt" is HOSSZ\xDA~1.TXT under both (437 has ú, not Ú), "Š long.txt" SLONG~1.TXT
            // under en-US, "© copy.txt" CCOPY~1.TXT under hu-HU (852 has no ©) and "¶ long.txt" _LONG~1.TXT (a
            // control character in 437 and 852).
            func map(_ c: UInt16) -> [UInt8] {
                if c <= 0x20 || c == 0x2E { return [] }
                if shortIllegal.contains(c) { return [UInt8(ascii: "_")] }
                if c < 0x80 { return [UInt8(upcase(c))] }
                let r: UInt16
                if cp.bytes(c, cp.oem) != nil { r = c } else if let f = cp.bestFit(c, cp.oem) { r = f.char } else { return [] }
                let u = upcase(r)
                guard cp.oem(u) != nil else { return [] }
                if u == 0x20 || u == 0x2E { return [] }
                if u < 0x20 || shortIllegal.contains(u) { return [UInt8(ascii: "_")] }
                if u < 0x80 { return [UInt8(u)] }
                guard let a = cp.ansi(u) else { return [UInt8(ascii: "_")] }
                return [a]
            }
            func take(_ part: ArraySlice<UInt16>, _ n: Int) -> [UInt8] {
                var out: [UInt8] = []
                for c in part {
                    let b = map(c)
                    if out.count + b.count > n { break }
                    out += b
                }
                return out
            }
            base = take(u[..<dot], 6)
            ext = dot < u.count ? take(u[(dot + 1)...], 3) : []
            checksum = FATNames.checksum(Array(name.utf16))
        }

        /// The next candidate (11 bytes, space padded): BASE~1 to BASE~4, then the first two characters and the
        /// checksum (BA1234~1, BA1234~2, …); a base of two characters or fewer has the checksum from the start.
        public mutating func next() -> [UInt8] {
            index += 1
            var prefix: [UInt8]
            var n = index
            let hex = Array(String(format: "%04X", checksum).utf8)
            if base.count <= 2 {
                prefix = base + hex
            } else if index <= 4 {
                prefix = base
            } else {
                n = index - 4
                prefix = Array(base.prefix(2)) + hex
            }
            let tail = Array("~\(n)".utf8)
            prefix = Array(prefix.prefix(8 - tail.count))
            var out = [UInt8](repeating: 0x20, count: 11)
            for (i, b) in (prefix + tail).enumerated() { out[i] = b }
            for (i, b) in ext.enumerated() { out[8 + i] = b }
            if out[0] == 0xE5 { out[0] = 0x05 }
            return out
        }
    }

    /// The checksum RtlGenerate8dot3Name() inserts, of the name as given (not upper cased).
    public static func checksum(_ u: [UInt16]) -> UInt16 {
        var c: UInt16 = 0
        for x in u { c = c &* 0x25 &+ x }
        var t = Int32(truncatingIfNeeded: Int64(c) &* 314159269)
        if t < 0 { t = 0 &- t }
        var t64 = Int64(t)
        t64 -= ((t64 &* 1152921497) >> 60) &* 1000000007
        let r = UInt16(truncatingIfNeeded: t64)
        return ((r & 0xF000) >> 12) | ((r & 0x0F00) >> 4) | ((r & 0x00F0) << 4) | ((r & 0x000F) << 12)
    }

    /// The long name checksum of a short name (LFN entries, byte 13).
    public static func lfnChecksum(_ n: [UInt8]) -> UInt8 {
        var s: UInt8 = 0
        for b in n.prefix(11) { s = ((s & 1) << 7) &+ (s >> 1) &+ b }
        return s
    }

    /// "NAME.EXT" of an 11-byte short name in upper case, for lookups of entries without a long name (those are
    /// ASCII: a name with other characters always gets a long name).
    public static func display(_ n: [UInt8]) -> [UInt16] {
        var b = Array(n[0..<8]), e = Array(n[8..<11])
        if b.first == 0x05 { b[0] = 0xE5 }
        while b.last == 0x20 { b.removeLast() }
        while e.last == 0x20 { e.removeLast() }
        func u(_ x: [UInt8]) -> [UInt16] { x.map { $0 < 0x80 ? UInt16($0) : 0x5F } }
        return e.isEmpty ? u(b) : u(b) + [0x2E] + u(e)
    }
}

/// A name or a '/' separated path as the Windows file systems compare names: UTF-16 code units, case folded one
/// unit at a time through an upcase table. Never a Swift String: String equality and hashing use canonical
/// equivalence, which makes NFC "café" and NFD "cafe\u{301}" one name, where fastfat, exfat.sys, udfs.sys and
/// ntfs.sys keep two.
public struct VolumeNameKey: Hashable, Sendable, CustomStringConvertible {
    public let units: [UInt16]
    public init(units: [UInt16]) { self.units = units }
    public static let root = VolumeNameKey(units: [])

    /// The path of a child named `name` (already case folded).
    public func appending(_ name: [UInt16]) -> VolumeNameKey {
        VolumeNameKey(units: units.isEmpty ? name : units + [0x2F] + name)
    }

    /// True for this path itself and every path below it.
    public func covers(_ other: VolumeNameKey) -> Bool {
        if units.isEmpty { return true }
        return other.units.count >= units.count && other.units.starts(with: units)
            && (other.units.count == units.count || other.units[units.count] == 0x2F)
    }

    /// `other` with this path as its prefix replaced by `to` (a directory moved from here to there).
    public func moving(_ other: VolumeNameKey, to: VolumeNameKey) -> VolumeNameKey {
        VolumeNameKey(units: to.units + other.units.dropFirst(units.count))
    }

    public var description: String { String(decoding: units, as: UTF16.self) }
}

/// FAT and exFAT timestamps as Windows writes them: local time with the system's current bias (fastfat and
/// exfat.sys convert with ExSystemTimeToLocalTime(), which does not look up the daylight saving rules of the date).
public enum FATTime {
    public struct Stamp: Equatable, Sendable {
        public var date: UInt16
        public var time: UInt16
        /// 10 ms units within the 2-second interval (0...199)
        public var tenMs: UInt8
        public init(date: UInt16, time: UInt16, tenMs: UInt8) { self.date = date; self.time = time; self.tenMs = tenMs }
    }

    /// The current UTC offset in seconds (ExpTimeZoneBias).
    public static func bias(_ tz: TimeZone = .current) -> Int { tz.secondsFromGMT() }

    /// `roundUp`: fastfat rounds last-write times up to the next 2-second boundary.
    public static func stamp(_ d: Date, bias: Int = FATTime.bias(), roundUp: Bool = false) -> Stamp {
        var t = d.timeIntervalSince1970 + Double(bias)
        var ms = Int64((t * 1000).rounded(.down))
        if roundUp { ms = (ms + 1999) / 2000 * 2000 }
        t = Double(ms) / 1000
        let days = Int64((t / 86400).rounded(.down))
        let secs = Int(Int64(t.rounded(.down)) - days * 86400)
        // Civil date from days since 1970-01-01
        let z = days + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        var y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let dd = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        if m <= 2 { y += 1 }
        guard y >= 1980 else { return Stamp(date: 0x21, time: 0, tenMs: 0) }
        guard y <= 2107 else { return Stamp(date: 0xFF9F, time: 0xBF7D, tenMs: 199) }
        let date = UInt16((y - 1980) << 9 | m << 5 | dd)
        let time = UInt16((secs / 3600) << 11 | ((secs / 60) % 60) << 5 | (secs % 60) / 2)
        let rem = Int(ms % 2000 + 2000) % 2000
        return Stamp(date: date, time: time, tenMs: UInt8(rem / 10))
    }
}
