import Foundation
import Security

/// The data the native Fido port takes from Fido.ps1, so that the script Rufus downloads for every session
/// (net.c DownloadISOThread(): `<fido_url>`, its `.sig`, Bled LZMA) brings new Windows releases and changed Microsoft
/// request parameters without a MacRufus release. MacRufus deviation: Rufus runs the script in PowerShell; MacRufus
/// reads its `$WindowsVersions` table, its globals and its request URLs, and runs its own port of the code. A script
/// whose requests no longer have the shape of this port's (a protocol change that needs new code) is not used, and
/// the built-in Fido 1.72 data is used instead.
public struct FidoScriptData: Sendable {
    /// "# Fido v1.72 - …"
    public var version: String
    public var windowsVersions: [RufusFido.WindowsVersion]
    /// Check-Locale / Get-Code-715-123130-Message (`locale`)
    public var localePage: FidoURLTemplate
    /// Get-Windows-Languages: vlscppe tags (`session`), ov-df mdt.js (`session`), the ov-df reply (`session`, `w`,
    /// `mdt`, `rticks`), getskuinformationbyproductedition (`edition`, `locale`, `session`)
    public var tags: FidoURLTemplate
    public var mdt: FidoURLTemplate
    public var ovdfReply: FidoURLTemplate
    public var skuInfo: FidoURLTemplate
    /// Get-Windows-Download-Links: GetProductDownloadLinksBySku (`sku`, `locale`, `session`) and its Referer
    public var downloadLinks: FidoURLTemplate
    public var referer: String
    /// The `-match` patterns that take w and rticks from mdt.js
    public var mdtWPattern: String
    public var mdtRticksPattern: String
    /// `$r.Errors[0].Type -eq <n>`: the error type of the 715-123130 ban
    public var banErrorType: Int

    public func localePageURL(_ locale: String) -> String { localePage.render([.locale: locale]) }
    public func tagsURL(session: String) -> String { tags.render([.session: session]) }
    public func mdtURL(session: String) -> String { mdt.render([.session: session]) }
    public func ovdfReplyURL(session: String, w: String, mdt t: Int64, rticks: String) -> String {
        ovdfReply.render([.session: session, .w: w, .mdt: String(t), .rticks: rticks])
    }
    public func skuInfoURL(edition: Int, locale: String, session: String) -> String {
        skuInfo.render([.edition: String(edition), .locale: locale, .session: session])
    }
    public func downloadLinksURL(sku: String, locale: String, session: String) -> String {
        downloadLinks.render([.sku: sku, .locale: locale, .session: session])
    }

    /// The w and rticks of mdt.js (`$matches[1]` of each pattern)
    public func parseMdt(_ js: String) -> (w: String, rticks: String)? {
        func first(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: js, range: NSRange(js.startIndex..., in: js)), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: js) else { return nil }
            return String(js[r])
        }
        guard let w = first(mdtWPattern), let rticks = first(mdtRticksPattern) else { return nil }
        return (w, rticks)
    }

    /// Fido.ps1 v1.72, the release this port follows
    public static let builtIn: FidoScriptData = {
        typealias T = FidoURLTemplate
        let sku = "https://www.microsoft.com/software-download-connector/api/"
        return FidoScriptData(
            version: RufusFido.version, windowsVersions: RufusFido.windowsVersions,
            localePage: T([.literal("https://www.microsoft.com/"), .variable(.locale), .literal("/software-download/windows11")]),
            tags: T([.literal("https://vlscppe.microsoft.com/tags?org_id=" + RufusFido.orgID + "&session_id="), .variable(.session)]),
            mdt: T([.literal("https://ov-df.microsoft.com/mdt.js?instanceId=" + RufusFido.instanceID + "&PageId=si&session_id="),
                    .variable(.session)]),
            ovdfReply: T([.literal("https://ov-df.microsoft.com/?session_id="), .variable(.session),
                          .literal("&CustomerId=" + RufusFido.instanceID + "&PageId=si&w="), .variable(.w), .literal("&mdt="),
                          .variable(.mdt), .literal("&rticks="), .variable(.rticks)]),
            skuInfo: T([.literal(sku + "getskuinformationbyproductedition?profile=" + RufusFido.profileID + "&productEditionId="),
                        .variable(.edition), .literal("&SKU=undefined&friendlyFileName=undefined&Locale="), .variable(.locale),
                        .literal("&sessionID="), .variable(.session)]),
            downloadLinks: T([.literal(sku + "GetProductDownloadLinksBySku?profile=" + RufusFido.profileID
                                       + "&productEditionId=undefined&SKU="), .variable(.sku),
                              .literal("&friendlyFileName=undefined&Locale="), .variable(.locale), .literal("&sessionID="),
                              .variable(.session)]),
            referer: RufusFido.referer, mdtWPattern: "[?&]w=([A-F0-9]+)", mdtRticksPattern: "rticks\\=\\\"\\+?(\\d+)",
            banErrorType: 9)
    }()
}

/// A request URL of Fido.ps1 (`$url = "…" + $Var` followed by `$url += …` lines), with the values this port fills in.
public struct FidoURLTemplate: Sendable, Equatable {
    public enum Variable: String, Sendable, CaseIterable {
        case locale, session, w, mdt, rticks, edition, sku
    }
    public enum Part: Sendable, Equatable { case literal(String), variable(Variable) }
    public var parts: [Part]
    public init(_ parts: [Part]) {
        // Adjacent literals joined, so that templates compare by meaning
        var p: [Part] = []
        for x in parts {
            if case .literal(let b) = x, case .literal(let a)? = p.last { p[p.count - 1] = .literal(a + b) } else { p.append(x) }
        }
        self.parts = p
    }
    public var variables: Set<Variable> {
        Set(parts.compactMap { if case .variable(let v) = $0 { return v } else { return nil } })
    }
    public func render(_ values: [Variable: String]) -> String {
        parts.map { p in
            switch p {
            case .literal(let s): return s
            case .variable(let v): return values[v] ?? ""
            }
        }.joined()
    }
}

/// Reading Fido.ps1: the signed download (net.c:883-918) and the parts of the script the port uses.
public enum FidoScript {
    public struct Failure: Error, CustomStringConvertible, Equatable {
        public let description: String
        public init(_ d: String) { description = d }
    }

    /// The largest script Rufus decompresses (net.c:900: `uncompressed_size < 1 * MB`)
    public static let maxScriptSize: UInt64 = 1 << 20

    /// net.c DownloadISOThread(): `compressed` must be signed by `sig` (ValidateOpensslSignature()), and its LZMA header's
    /// size (`*(uint64_t*)&compressed[5]`) below 1 MB and equal to what Bled decompresses. `log` gets Rufus' lines.
    public static func unpack(_ compressed: Data, signature sig: Data, key: SecKey? = nil,
                              log: (String) -> Void) -> Data? {
        let valid = key.map { RufusSignature.isValid(compressed, signature: sig, key: $0) }
            ?? RufusSignature.isValid(compressed, signature: sig)
        guard sig.count == RufusSignature.signatureSize, valid else {
            log("FATAL: Download signature is invalid ✗")
            return nil
        }
        log("Download signature is valid ✓")
        guard compressed.count >= 13 else { log("FATAL: Could not uncompressed download script"); return nil }
        let size = compressed.subdata(in: 5..<13).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard size < maxScriptSize, let script = Bled.uncompressBuffer(compressed, size: Int(size), type: Bled.lzma) else {
            log("FATAL: Could not uncompressed download script")
            return nil
        }
        return script
    }

    /// The data of a Fido.ps1 script, or why it cannot be used.
    public static func parse(_ script: Data) throws -> FidoScriptData {
        var text = String(decoding: script, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        // The Authenticode block is not code
        if let r = text.range(of: "# SIG # Begin signature block") { text = String(text[..<r.lowerBound]) }

        guard let version = firstMatch(#"^#\s*Fido v([0-9][0-9A-Za-z.]*)"#, in: text, options: [.anchorsMatchLines]) else {
            throw Failure("not a Fido script")
        }
        guard let tableStart = text.range(of: #"(?m)^\s*\$WindowsVersions\s*=\s*@\("#, options: .regularExpression) else {
            throw Failure("$WindowsVersions not found")
        }
        var p = PSArrayParser(Array(text[tableStart.upperBound...].unicodeScalars))
        let table = try p.parseArrayBody()
        let versions = try windowsVersions(table)

        // String globals ($OrgId, $ProfileId, $InstanceId…): their first assignment
        var globals: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("$"), let eq = t.firstIndex(of: "=") else { continue }
            let name = t[t.index(after: t.startIndex)..<eq].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), globals[name] == nil else { continue }
            var s = PSArrayParser(Array(t[t.index(after: eq)...].unicodeScalars))
            if let v = try? s.parseSingleString() { globals[name] = v }
        }

        let checkLocale = try function("Check-Locale", in: text)
        let languages = try function("Get-Windows-Languages", in: text)
        let links = try function("Get-Windows-Download-Links", in: text)

        let localeURLs = try urlTemplates(checkLocale, globals: globals)
        guard localeURLs.count == 1 else { throw Failure("Check-Locale has \(localeURLs.count) requests") }
        let langURLs = try urlTemplates(languages, globals: globals)
        guard langURLs.count == 4 else { throw Failure("Get-Windows-Languages has \(langURLs.count) requests instead of 4") }
        // The UEFI Shell branch ($tag) is pbatard/UEFI-Shell's, built by the port's code
        let linkURLs = try urlTemplates(links, globals: globals, skipping: "$tag")
        guard linkURLs.count == 1 else { throw Failure("Get-Windows-Download-Links has \(linkURLs.count) requests instead of 1") }

        func slot(_ t: FidoURLTemplate, _ name: String, _ allowed: Set<FidoURLTemplate.Variable>) throws -> FidoURLTemplate {
            guard t.variables.isSubset(of: allowed), t.render([:]).hasPrefix("https://") else {
                throw Failure("unexpected \(name) request \(t.render([:]))")
            }
            return t
        }
        var matchVars: [String: String] = [:]
        if let re = try? NSRegularExpression(pattern: #"-match\s+'((?:[^']|'')*)'\s*\)\s*\{\s*\$(\w+)\s*=\s*\$matches\[1\]"#) {
            for m in re.matches(in: languages, range: NSRange(languages.startIndex..., in: languages)) {
                if let pr = Range(m.range(at: 1), in: languages), let vr = Range(m.range(at: 2), in: languages) {
                    matchVars[String(languages[vr])] = languages[pr].replacingOccurrences(of: "''", with: "'")
                }
            }
        }
        guard let wPattern = matchVars["w"], let rticksPattern = matchVars["rticks"],
              (try? NSRegularExpression(pattern: wPattern)) != nil, (try? NSRegularExpression(pattern: rticksPattern)) != nil else {
            throw Failure("the mdt.js patterns were not found")
        }
        guard let refLine = firstMatch(#"\$ref\s*=\s*(.+)$"#, in: links, options: [.anchorsMatchLines]) else {
            throw Failure("the Referer was not found")
        }
        var rp = PSArrayParser(Array(refLine.unicodeScalars))
        let referer = try rp.parseSingleString()
        let ban = firstMatch(#"Errors\[0\]\.Type\s+-eq\s+(\d+)"#, in: links).flatMap { Int($0) } ?? 9

        return FidoScriptData(
            version: version, windowsVersions: versions,
            localePage: try slot(localeURLs[0], "locale page", [.locale]),
            tags: try slot(langURLs[0], "tags", [.session]),
            mdt: try slot(langURLs[1], "mdt.js", [.session]),
            ovdfReply: try slot(langURLs[2], "ov-df", [.session, .w, .mdt, .rticks]),
            skuInfo: try slot(langURLs[3], "SKU information", [.edition, .locale, .session]),
            downloadLinks: try slot(linkURLs[0], "download links", [.sku, .locale, .session]),
            referer: referer, mdtWPattern: wPattern, mdtRticksPattern: rticksPattern, banErrorType: ban)
    }

    // MARK: Script structure

    static func firstMatch(_ pattern: String, in s: String, options: NSRegularExpression.Options = []) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// The text of `function <name>` up to the next function or #region/#endregion line
    static func function(_ name: String, in text: String) throws -> String {
        guard let start = text.range(of: "(?m)^function " + NSRegularExpression.escapedPattern(for: name) + "\\b",
                                     options: .regularExpression) else { throw Failure("function \(name) not found") }
        let rest = text[start.upperBound...]
        let end = rest.range(of: #"(?m)^(function |#region|#endregion)"#, options: .regularExpression)?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// The `$url = …` / `$url += …` sequences of a function, in order. Statements naming `skipping` (the UEFI Shell
    /// branch) are left out with the rest of their sequence.
    static func urlTemplates(_ body: String, globals: [String: String], skipping: String? = nil) throws -> [FidoURLTemplate] {
        var out: [FidoURLTemplate] = []
        var cur: [FidoURLTemplate.Part]?
        var skipped = false
        func flush() { if let c = cur, !skipped { out.append(FidoURLTemplate(c)) }; cur = nil; skipped = false }
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            let assign = t.range(of: #"^\$url\s*=\s*"#, options: .regularExpression)
            let append = t.range(of: #"^\$url\s*\+=\s*"#, options: .regularExpression)
            guard let r = assign ?? append else { continue }
            if assign != nil { flush(); cur = [] } else if cur == nil { continue }
            let expr = String(t[r.upperBound...])
            if let s = skipping, expr.contains(s) { skipped = true }
            if skipped { continue }
            cur! += try concatenation(expr, globals: globals)
        }
        flush()
        return out
    }

    /// `"literal" + $Var + …`: literals, string globals inlined, the request values this port knows
    static func concatenation(_ expr: String, globals: [String: String]) throws -> [FidoURLTemplate.Part] {
        let known: [String: FidoURLTemplate.Variable] = [
            "$QueryLocale": .locale, "$SessionId[$SessionIndex]": .session, "$SessionId[$Entry.SessionIndex]": .session,
            "$w": .w, "$rticks": .rticks, "[DateTimeOffset]::Now.ToUnixTimeMilliSeconds()": .mdt,
            "$EditionId": .edition, "$Entry.SkuId": .sku,
        ]
        var parts: [FidoURLTemplate.Part] = []
        var p = PSArrayParser(Array(expr.unicodeScalars))
        while true {
            p.skipSpaces()
            if p.atEnd { break }
            if p.peek == "\"" || p.peek == "'" {
                parts.append(.literal(try p.parseString()))
            } else {
                let term = p.takeTerm()
                if let v = known[term] {
                    parts.append(.variable(v))
                } else if term.hasPrefix("$"), let g = globals[String(term.dropFirst())] {
                    parts.append(.literal(g))
                } else {
                    throw Failure("unknown value '\(term)' in a request URL")
                }
            }
            p.skipSpaces()
            if p.atEnd { break }
            guard p.peek == "+" else { throw Failure("unexpected request URL expression '\(expr)'") }
            p.advance()
        }
        return parts
    }

    /// $WindowsVersions: @( @(@(name, pageType), @(release, @(edition, id|@(ids)), …), …), … )
    static func windowsVersions(_ table: [PSValue]) throws -> [RufusFido.WindowsVersion] {
        func bad(_ why: String) -> Failure { Failure("$WindowsVersions: " + why) }
        var out: [RufusFido.WindowsVersion] = []
        for v in table {
            guard case .array(let a) = v, a.count >= 2, case .array(let head) = a[0], head.count >= 2,
                  case .string(let name) = head[0], case .string(let page) = head[1] else { throw bad("a version is malformed") }
            var releases: [RufusFido.Release] = []
            for r in a.dropFirst() {
                guard case .array(let ra) = r, ra.count >= 2, case .string(let rname) = ra[0] else { throw bad("a release of \(name) is malformed") }
                var editions: [RufusFido.Edition] = []
                for e in ra.dropFirst() {
                    guard case .array(let ea) = e, ea.count == 2, case .string(let ename) = ea[0] else {
                        throw bad("an edition of \(name) \(rname) is malformed")
                    }
                    let ids: [Int]
                    switch ea[1] {
                    case .int(let i): ids = [i]
                    case .array(let l):
                        ids = try l.map { if case .int(let i) = $0 { return i }; throw bad("an edition ID of \(name) is not a number") }
                    default: throw bad("an edition ID of \(name) is not a number")
                    }
                    guard !ids.isEmpty, ids.count <= 2 else { throw bad("\(name) \(rname) has \(ids.count) edition IDs") }
                    editions.append(RufusFido.Edition(name: ename, ids: ids))
                }
                releases.append(RufusFido.Release(name: rname, editions: editions))
            }
            out.append(RufusFido.WindowsVersion(name: name, pageType: page, releases: releases))
        }
        guard !out.isEmpty else { throw bad("empty") }
        return out
    }
}

/// A value of a PowerShell array literal
enum PSValue: Equatable { case string(String), int(Int), array([PSValue]) }

/// The subset of PowerShell that Fido's data uses: `@( … )` arrays, "…" and '…' strings, integers, `#` comments.
/// Inside `@( )`, statements are separated by new lines or `;`, and each statement's value is unrolled into the array
/// (`@(@(1,2) <newline> @(3,4))` has 4 elements, `@(@(1,2), @(3,4))` has 2), as PowerShell does.
struct PSArrayParser {
    let s: [Unicode.Scalar]
    var i = 0
    init(_ s: [Unicode.Scalar]) { self.s = s }

    var atEnd: Bool { i >= s.count }
    var peek: Unicode.Scalar? { atEnd ? nil : s[i] }
    mutating func advance() { i += 1 }
    func fail(_ why: String) -> FidoScript.Failure { FidoScript.Failure("$WindowsVersions: \(why) at offset \(i)") }

    mutating func skipSpaces() {
        while let c = peek {
            if c == " " || c == "\t" || c == "\r" { advance() }
            else if c == "`", i + 1 < s.count, s[i + 1] == "\n" { i += 2 }       // line continuation
            else if c == "#" { while let d = peek, d != "\n" { _ = d; advance() } }
            else if c == "<", i + 1 < s.count, s[i + 1] == "#" {
                i += 2
                while !atEnd, !(s[i] == "#" && i + 1 < s.count && s[i + 1] == ">") { advance() }
                i += 2
            } else { break }
        }
    }
    mutating func skipSpacesAndNewlines() {
        while true {
            skipSpaces()
            if peek == "\n" { advance() } else { break }
        }
    }

    /// After `@(`: the elements up to the matching `)`
    mutating func parseArrayBody() throws -> [PSValue] {
        var items: [PSValue] = []
        while true {
            skipSpacesAndNewlines()
            guard let c = peek else { throw fail("missing ')'") }
            if c == ")" { advance(); return items }
            if c == ";" { advance(); continue }
            // A statement: a comma list, which may continue on the next line after a comma
            var list = [try parseValue()]
            while true {
                skipSpaces()
                guard peek == "," else { break }
                advance()
                skipSpacesAndNewlines()
                list.append(try parseValue())
            }
            if list.count == 1, case .array(let a) = list[0] { items += a } else { items += list }
            skipSpaces()
            guard let e = peek, e == "\n" || e == ";" || e == ")" else { throw fail("unexpected '\(peek.map(String.init) ?? "")'") }
        }
    }

    mutating func parseValue() throws -> PSValue {
        skipSpaces()
        guard let c = peek else { throw fail("missing value") }
        if c == "@", i + 1 < s.count, s[i + 1] == "(" { i += 2; return .array(try parseArrayBody()) }
        if c == "\"" || c == "'" { return .string(try parseString()) }
        if c == "-" || ("0"..."9").contains(c) {
            var t = ""
            if c == "-" { t.append("-"); advance() }
            while let d = peek, ("0"..."9").contains(d) { t.unicodeScalars.append(d); advance() }
            guard let n = Int(t) else { throw fail("bad number") }
            return .int(n)
        }
        throw fail("unsupported value '\(c)'")
    }

    /// "…" (backtick escapes, "" for a quote; `$` expansions are refused) or '…' ('' for a quote)
    mutating func parseString() throws -> String {
        guard let q = peek else { throw fail("missing string") }
        advance()
        var out = ""
        while let c = peek {
            advance()
            if c == q {
                if peek == q { out.unicodeScalars.append(q); advance(); continue }
                return out
            }
            if q == "\"" && c == "`", let e = peek {
                advance()
                switch e {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "0": out.append("\0")
                default: out.unicodeScalars.append(e)
                }
                continue
            }
            if q == "\"" && c == "$", let n = peek, n.properties.isAlphabetic || n == "{" || n == "(" {
                throw fail("expanding string")
            }
            out.unicodeScalars.append(c)
        }
        throw fail("unterminated string")
    }

    /// A whole line that is one string literal (a `$Name = "…"` value)
    mutating func parseSingleString() throws -> String {
        skipSpaces()
        guard peek == "\"" || peek == "'" else { throw fail("not a string") }
        let v = try parseString()
        skipSpaces()
        guard atEnd else { throw fail("not a single string") }
        return v
    }

    /// A variable or call term of a concatenation, up to the next top-level `+`
    mutating func takeTerm() -> String {
        var t = ""
        var depth = 0
        while let c = peek {
            if depth == 0 && (c == "+" || c == " " || c == "\t") { break }
            if c == "(" || c == "[" { depth += 1 }
            if c == ")" || c == "]" { depth -= 1 }
            t.unicodeScalars.append(c)
            advance()
        }
        return t
    }
}
