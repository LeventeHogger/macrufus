import Foundation

// Ports of the Rufus 4.16 parser.c / syslinux.c / iso.c text helpers used by the ISO scanner and extractor.
// The Windows versions work on files through the MSVC CRT in text mode with `ccs=UNICODE`; these work on the
// file bytes and reproduce what the CRT does:
//   - the BOM picks the mode: FF FE = UTF-16LE, EF BB = UTF-8 (BOM written back), anything else = "ANSI" (each byte
//     is one character, the "C" locale maps bytes 1:1);
//   - reading in text mode turns CR LF into LF and stops at Ctrl-Z (0x1A, ANSI mode only);
//   - lines are read with fgetws(buf, 1024): at most 1023 characters per chunk (a longer line is several chunks);
//   - the output is written in text mode (LF becomes CR LF), then copied back unit by unit, dropping every unit
//     whose first byte is 0x0D when `dos2unix` is set.
public enum RufusParser {
    static let wspace: Set<UInt32> = [0x20, 0x09]   // parser.c wspace[] = L" \t"

    private enum Mode { case ansi, utf8, utf16 }

    /// The text of a file as the CRT gives it to fgetws(): UTF-16 code units (or bytes in ANSI mode).
    private static func decode(_ data: Data) -> (Mode, [UInt32])? {
        let b = [UInt8](data)
        // fread(&bom, sizeof(wchar_t), 1, fd_in) must succeed
        guard b.count >= 2 else { return nil }
        let mode: Mode = (b[0] == 0xFF && b[1] == 0xFE) ? .utf16 : (b[0] == 0xEF && b[1] == 0xBB) ? .utf8 : .ansi
        var units: [UInt32] = []
        switch mode {
        case .ansi:
            units.reserveCapacity(b.count)
            for x in b {
                if x == 0x1A { break }
                units.append(UInt32(x))
            }
        case .utf8:
            let start = (b.count >= 3 && b[2] == 0xBF) ? 3 : 2
            let s = String(decoding: b[start...], as: UTF8.self)
            units = s.utf16.map { UInt32($0) }
        case .utf16:
            var i = 2
            while i + 1 < b.count { units.append(UInt32(b[i]) | UInt32(b[i + 1]) << 8); i += 2 }
        }
        // Text mode: CR LF → LF
        var out: [UInt32] = []
        out.reserveCapacity(units.count)
        var i = 0
        while i < units.count {
            if units[i] == 0x0D && i + 1 < units.count && units[i + 1] == 0x0A { i += 1; continue }
            out.append(units[i]); i += 1
        }
        return (mode, out)
    }

    /// fgetws(buf, 1024, fd) loop: chunks of at most 1023 characters, each ending after a LF when there is one.
    private static func lines(_ u: [UInt32]) -> [ArraySlice<UInt32>] {
        var r: [ArraySlice<UInt32>] = []
        var s = 0
        while s < u.count {
            var e = s
            while e < u.count && e - s < 1023 {
                e += 1
                if u[e - 1] == 0x0A { break }
            }
            r.append(u[s..<e])
            s = e
        }
        return r
    }

    /// fputws() in text mode followed by the "copy back" loop of parser.c.
    private static func encode(_ u: [UInt32], mode: Mode, dos2unix: Bool) -> Data {
        copyBack(textOutput(u, mode: mode), mode: mode, dos2unix: dos2unix)
    }

    /// What fputws() leaves in the temporary file opened with _wfopen(…, outmode[mode]): text mode (LF written as
    /// CR LF), with the BOM the CRT writes for "ccs=UTF-8" and "ccs=UTF-16LE".
    private static func textOutput(_ u: [UInt32], mode: Mode) -> Data {
        var t: [UInt32] = []
        t.reserveCapacity(u.count + u.count / 16)
        for c in u { if c == 0x0A { t.append(0x0D) }; t.append(c) }
        switch mode {
        case .ansi:
            var bytes: [UInt8] = []
            bytes.reserveCapacity(t.count)
            for c in t {
                if c <= 0xFF {
                    bytes.append(UInt8(c))
                } else if let sc = Unicode.Scalar(c) {
                    // The "C" locale cannot represent it (only reachable with a non-ASCII replacement string):
                    // MacRufus writes it as UTF-8.
                    bytes += Array(String(Character(sc)).utf8)
                } else {
                    bytes.append(0x3F)
                }
            }
            return Data(bytes)
        case .utf8:
            return Data([0xEF, 0xBB, 0xBF] + Array(String(decoding: t.map { UInt16(truncatingIfNeeded: $0) }, as: UTF16.self).utf8))
        case .utf16:
            var bytes: [UInt8] = [0xFF, 0xFE]
            for c in t { bytes.append(UInt8(c & 0xFF)); bytes.append(UInt8((c >> 8) & 0xFF)) }
            return Data(bytes)
        }
    }

    /// The copy back of parser.c:1244-1254: fread()/fwrite() of 1-byte units (2-byte ones in UTF-16 mode), every
    /// unit whose first byte is 0x0D dropped when `dos2unix` is set.
    private static func copyBack(_ temp: Data, mode: Mode, dos2unix: Bool) -> Data {
        guard dos2unix else { return mode == .utf16 ? temp.prefix(temp.count & ~1) : temp }
        let b = [UInt8](temp)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        let size = mode == .utf16 ? 2 : 1
        var i = 0
        while i + size <= b.count {
            if b[i] != 0x0D { out += b[i..<i + size] }
            i += size
        }
        return Data(out)
    }

    private static func wide(_ s: String) -> [UInt32] { s.utf16.map { UInt32($0) } }

    /// _wcsnicmp(a, b, n) == 0 with the "C" locale (ASCII case folding only)
    private static func hasPrefixNoCase(_ line: ArraySlice<UInt32>, at i: Int, _ token: [UInt32]) -> Bool {
        guard line.endIndex - i >= token.count else { return false }
        for k in 0..<token.count {
            var a = line[i + k], b = token[k]
            if a >= 0x41 && a <= 0x5A { a += 0x20 }
            if b >= 0x41 && b <= 0x5A { b += 0x20 }
            if a != b { return false }
        }
        return true
    }

    private static func skipSpaces(_ line: ArraySlice<UInt32>, _ i: Int) -> Int {
        var i = i
        while i < line.endIndex && wspace.contains(line[i]) { i += 1 }
        return i
    }

    private static func find(_ hay: [UInt32], _ needle: [UInt32], from: Int) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    /// parser.c replace_in_token_data(): for every line "[ ]token<space>data", replace up to MAX_OCCURRENCES (4)
    /// occurrences of `src` in data with `rep`. Returns the new file content, or nil when nothing was replaced
    /// (Rufus then leaves the file untouched).
    public static func replaceInTokenData(_ data: Data, token: String, src: String, rep: String, dos2unix: Bool) -> Data? {
        replaceInTokenDataFiles(data, token: token, src: src, rep: rep, dos2unix: dos2unix)?.result
    }

    /// The files replace_in_token_data() writes: `temp` is the content of "<file>~" (every line, replaced or not,
    /// fputws() in text mode), `result` what is copied back into the file, nil when nothing was replaced. nil when
    /// Rufus returns before it creates "<file>~": an empty token or source, a source equal to the replacement
    /// (strcmp(), byte for byte), a file shorter than its 2-byte BOM read.
    public static func replaceInTokenDataFiles(_ data: Data, token: String, src: String, rep: String,
                                               dos2unix: Bool) -> (temp: Data, result: Data?)? {
        if token.isEmpty || src.isEmpty { return nil }
        if Array(src.utf8) == Array(rep.utf8) { return nil }
        guard let (mode, text) = decode(data) else { return nil }
        let wtoken = wide(token), wsrc = wide(src), wrep = wide(rep)
        var out: [UInt32] = []
        out.reserveCapacity(text.count + 64)
        var replaced = false
        for chunk in lines(text) {
            var i = skipSpaces(chunk, chunk.startIndex)
            guard hasPrefixNoCase(chunk, at: i, wtoken) else { out += chunk; continue }
            i += wtoken.count
            let ns = skipSpaces(chunk, i) - i
            guard ns > 0 else { out += chunk; continue }
            i += ns
            // wcsstr() stops at the NUL the CRT appends: search within the chunk only
            let buf = Array(chunk)
            var pos = i - chunk.startIndex
            var frags: [Int] = [0]
            var hits: [Int] = []
            for _ in 0..<4 {
                guard let h = find(buf, wsrc, from: pos) else { break }
                hits.append(h)
                pos = h + wsrc.count
                frags.append(pos)
            }
            if hits.isEmpty { out += chunk; continue }
            for (j, h) in hits.enumerated() { out += buf[frags[j]..<h]; out += wrep }
            out += buf[frags[hits.count]...]
            replaced = true
        }
        let temp = textOutput(out, mode: mode)
        return (temp, replaced ? copyBack(temp, mode: mode, dos2unix: dos2unix) : nil)
    }

    /// parser.c insert_section_data(): add the line `data` after every line that starts with `section`.
    public static func insertSectionData(_ data: Data, section: String, insert: String, dos2unix: Bool) -> Data? {
        if section.isEmpty || insert.isEmpty { return nil }
        guard let (mode, text) = decode(data) else { return nil }
        let wsection = wide(section)
        var out: [UInt32] = []
        var inserted = false
        for chunk in lines(text) {
            let i = skipSpaces(chunk, chunk.startIndex)
            out += chunk
            guard hasPrefixNoCase(chunk, at: i, wsection) else { continue }
            out += wide(insert) + [0x0A]
            inserted = true
        }
        return inserted ? encode(out, mode: mode, dos2unix: dos2unix) : nil
    }

    /// parser.c get_token_data_file_indexed(token, filename, index) on the file's content: the data of the
    /// `index`th (from 1) line "[ ][<]token[ ]=[ ]data" (rufus.ini, loc and config files).
    public static func getTokenDataFile(_ token: String, _ data: Data, index: Int = 1) -> String? {
        guard !token.isEmpty, let (_, text) = decode(data) else { return nil }
        let wtoken = wide(token)
        var i = 0
        for chunk in lines(text) {
            guard let d = tokenDataLine(wtoken, Array(chunk)) else { continue }
            i += 1
            if i == index { return String(decoding: d.map { UInt16(truncatingIfNeeded: $0) }, as: UTF16.self) }
        }
        return nil
    }

    /// parser.c set_token_data_file(token, data, filename) on the file's content: every line "[ ]token[ ]=[ ]…"
    /// (not a ';' comment or '[' section) gets `value` as its data, or "token = value" is appended when there is
    /// none. The file keeps its BOM, lines are written CR LF. nil when Rufus writes nothing: an empty token or value.
    public static func setTokenDataFile(_ token: String, _ value: String, _ data: Data) -> Data? {
        if token.isEmpty || value.isEmpty { return nil }
        // An empty file (no BOM read) is ANSI
        let (mode, text) = decode(data) ?? (.ansi, [UInt8](data).map { UInt32($0) })
        let wtoken = wide(token), wdata = wide(value)
        var out: [UInt32] = []
        var found = false
        for chunk in lines(text) {
            var i = skipSpaces(chunk, chunk.startIndex)
            if i < chunk.endIndex && (chunk[i] == 0x3B || chunk[i] == 0x5B) { out += chunk; continue }   // ';' '['
            guard hasPrefixNoCase(chunk, at: i, wtoken) else { out += chunk; continue }
            i = skipSpaces(chunk, i + wtoken.count)
            guard i < chunk.endIndex && chunk[i] == 0x3D else { out += chunk; continue }               // '='
            i = skipSpaces(chunk, i + 1)
            out += chunk[chunk.startIndex..<i] + wdata + [0x0A]
            found = true
        }
        if !found { out += wtoken + wide(" = ") + wdata + [0x0A] }
        return encode(out, mode: mode, dos2unix: false)
    }

    /// parser.c get_token_data_buffer(token, n, buffer, buffer_size) where `buffer_size` = data.count.
    /// Rufus requires 4 < size ≤ 65536 and a NUL as last byte of the buffer.
    public static func getTokenDataBuffer(_ token: String, _ n: Int, _ data: Data) -> String? {
        guard data.count > 4 && data.count <= 65536 && data.last == 0 else { return nil }
        // utf8_to_wchar() of the NUL terminated buffer
        let bytes = data.prefix { $0 != 0 }
        let wbuf = Array(String(decoding: bytes, as: UTF8.self).utf16).map { UInt32($0) } + [0]
        let wtoken = wide(token)
        var i = 0, j = 0
        var done = false
        var result: [UInt32]?
        while j != n && !done {
            let start = i
            // unsigned int curly_count (parser.c:847): a '}' without its '{' wraps around, and the line runs on
            var curly: UInt32 = 0
            while (curly > 0 || (wbuf[i] != 0x0A && wbuf[i] != 0x0D)) && wbuf[i] != 0 {
                if wbuf[i] == 0x7B { curly &+= 1 }
                if wbuf[i] == 0x7D { curly &-= 1 }
                i += 1
            }
            let end = i
            if wbuf[i] == 0 { done = true } else { i += 1 }
            result = tokenDataLine(wtoken, Array(wbuf[start..<end]))
            if result != nil { j += 1 }
        }
        guard let r = result else { return nil }
        return String(decoding: r.map { UInt16(truncatingIfNeeded: $0) }, as: UTF16.self)
    }

    /// parser.c get_token_data_line()
    static func tokenDataLine(_ wtoken: [UInt32], _ line: [UInt32]) -> [UInt32]? {
        let l = ArraySlice(line + [0])
        guard l[0] != 0 else { return nil }
        var i = skipSpaces(l, 0)
        if l[i] == 0x3C { i += 1 }   // '<'
        i = skipSpaces(l, i)
        guard hasPrefixNoCase(l, at: i, wtoken) else { return nil }
        i += wtoken.count
        i = skipSpaces(l, i)
        var xml = false
        if l[i] == 0x3E { xml = true } else if l[i] != 0x3D { return nil }
        i += 1
        i = skipSpaces(l, i)
        var quoteth = false
        if l[i] == 0x22 { quoteth = true; i += 1 }
        let r = i
        while l[i] != 0 && ((l[i] != 0x22 && l[i] != 0x3C) || (l[i] == 0x22 && !quoteth) || (l[i] == 0x3C && !xml)) { i += 1 }
        var e = i   // exclusive end
        while e - 1 >= r && (l[e - 1] == 0x0D || l[e - 1] == 0x0A) { e -= 1 }
        return e > r ? Array(l[r..<e]) : nil
    }

    /// parser.c sanitize_label(): GRUB version suffix normalisation (operates on bytes, ASCII rules).
    public static func sanitizeLabel(_ label: String) -> String {
        let remove = ["-i386", "-i686", "-amd64", "-x86-64", ".x86-64",
                      "-x64", "-armhf", "-arm64", "-aarch64", "-32-bit", "-64-bit", "-32bit", "-64bit",
                      "-intel", "-cd", "-dvd", "-standard", "-live", "-install", "-server", "-net",
                      "-desktop", "-lts", "-studio", "-baseos", "-kde", "-xfce", "-lxde", "-gnome",
                      "-mate", "-unstable", "-debug", "-release", "-final", "-stream", "-cinnamon",
                      "-cinn", "-leap", "-tumbleweed", "-budgie", "-ws", "-iot", "-ostree", ".iso"]
        var b: [UInt8] = Array(label.utf8)
        for i in 0..<b.count {
            var c = Int8(bitPattern: b[i])   // char is signed on Windows
            if c >= 0x41 && c <= 0x5A { c += 0x20 }
            if (c < 0x30 && c != 0x2E) || (c > 0x39 && c < 0x61) || c > 0x7A { c = 0x2D }
            b[i] = UInt8(bitPattern: c)
        }
        var i = 0
        while i < b.count && b[i] == 0x2D { i += 1 }
        b.removeFirst(i)
        if b.count <= 1 { return String(decoding: b, as: UTF8.self) }
        while b.count > 1 && b[b.count - 1] == 0x2D { b.removeLast() }
        if b.count <= 1 { return String(decoding: b, as: UTF8.self) }
        var k = 0
        while b.count >= 2 && k < b.count - 2 {
            if b[k] == 0x2D && b[k + 1] == 0x2D {
                // memmove + len-- + i-- (then i++): the same position is checked again
                b.remove(at: k + 1)
                continue
            }
            k += 1
        }
        for r in remove {
            let rb = Array(r.utf8)
            if let p = firstIndex(of: rb, in: b) { b.removeSubrange(p..<(p + rb.count)) }
        }
        return String(decoding: b, as: UTF8.self)
    }

    public static func firstIndex(of needle: [UInt8], in hay: [UInt8], from: Int = 0) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        for i in from...(hay.count - needle.count) where hay[i] == needle[0] {
            if Array(hay[i..<(i + needle.count)]) == needle { return i }
        }
        return nil
    }

    /// parser.c replace_char()
    public static func replaceChar(_ s: String, _ c: Character, _ rep: String) -> String {
        // .literal: every occurrence, as the byte loop of Rufus, also before a combining mark
        s.replacingOccurrences(of: String(c), with: rep, options: .literal)
    }

    /// Rufus' static_strcpy()/safe_strcpy() into a char[size] buffer: at most size-1 bytes.
    /// (A UTF-8 sequence cut in the middle is dropped, Swift strings cannot hold the partial bytes.)
    public static func truncated(_ s: String, size: Int) -> String {
        let u = Array(s.utf8)
        if u.count < size { return s }
        return String(decoding: u[0..<(size - 1)], as: UTF8.self).replacingOccurrences(of: "\u{FFFD}", with: "")
    }

    // MARK: - syslinux.c GetSyslinuxVersion()

    /// Returns (version, ext) from an isolinux.bin/ldlinux.sys buffer. `buf` is the file content; Rufus' buffers are
    /// always NUL terminated (ReadISOFileToBuffer adds one). MacRufus fix: a second NUL, as a version that ends the
    /// file has its terminator overwritten with '/', and the name comparison stops at the end of the file; Rufus
    /// reads past its buffer in both cases.
    public static func syslinuxVersion(_ data: Data) -> (UInt16, String) {
        var buf = [UInt8](data) + [0, 0]
        let size = data.count
        guard size >= 256 else { return (0, "") }
        let LINUX = Array("LINUX ".utf8)
        let unauthorized: [UInt8] = Array("<>:|*?\\/".utf8)
        var i = 64
        while i < size - 64 {
            defer { i += 1 }
            guard buf[i] == LINUX[0], Array(buf[i..<(i + 6)]) == LINUX else { continue }
            let iso = buf[i - 3] == 0x49 && buf[i - 2] == 0x53 && buf[i - 1] == 0x4F
            let sys = buf[i - 3] == 0x53 && buf[i - 2] == 0x59 && buf[i - 1] == 0x53
            guard iso || sys else { continue }
            i += 6
            var p = 0
            let major = strtoul(buf, i, &p)
            var version: UInt16 = 0
            if major < 256 {
                let minor = strtoul(buf, p + 1, &p)
                if minor < 256 { version = UInt16((major << 8) + minor) }
            }
            if version == 0 { continue }
            buf[p] = 0x2F   // '/'
            var j = 0
            while i + j < size && p + 1 + j < size && buf[i + j] == buf[p + 1 + j] && buf[i + j] != 0x20 { j += 1 }
            if buf[p + j + 1] == 0x2D { j += 1 }
            if j >= 4 {
                buf[p + j] = 0x2F
                p += j
            }
            var len = 0
            while buf[p + len] != 0 { len += 1 }
            var k = len - 1
            while k > 0 {
                if buf[p + k] == 0x20 || buf[p + k] == 0x2A { buf[p + k] = 0 } else { break }
                k -= 1
            }
            len = 0
            while buf[p + len] != 0 { len += 1 }
            for m in 1..<max(len, 1) where unauthorized.contains(buf[p + m]) { buf[p + m] = 0x5F }
            let ext = buf[p + 1] == 0 ? "" : String(decoding: buf[p..<(p + len)], as: UTF8.self)
            return (version, ext)
        }
        return (0, "")
    }

    /// C strtoul(&buf[at], &end, 10) on a NUL terminated byte buffer.
    static func strtoul(_ buf: [UInt8], _ at: Int, _ end: inout Int) -> UInt {
        var i = at
        while i < buf.count && (buf[i] == 0x20 || (buf[i] >= 0x09 && buf[i] <= 0x0D)) { i += 1 }
        var neg = false
        if i < buf.count && (buf[i] == 0x2B || buf[i] == 0x2D) { neg = buf[i] == 0x2D; i += 1 }
        let digitsStart = i
        var v: UInt = 0
        while i < buf.count && buf[i] >= 0x30 && buf[i] <= 0x39 {
            let (m, o1) = v.multipliedReportingOverflow(by: 10)
            let (a, o2) = m.addingReportingOverflow(UInt(buf[i] - 0x30))
            v = (o1 || o2) ? UInt.max : a
            i += 1
        }
        if i == digitsStart { end = at; return 0 }
        end = i
        return neg ? 0 &- v : v
    }
}
