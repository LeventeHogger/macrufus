import Foundation

/// Fido (https://github.com/pbatard/Fido, GPLv3, by Pete Batard): the Windows/UEFI Shell ISO downloader that Rufus
/// runs as a PowerShell script (DownloadISOThread()), ported natively from Fido.ps1 v1.72. This part holds the 1.72
/// data (FidoScriptData.builtIn; FidoScript.swift reads newer scripts), the parsing of Microsoft's replies; the
/// dialog and the requests are in MacRufus' FidoDownload.swift.
public enum RufusFido {
    /// FIDO_VERSION (rufus.h): the token of the script URL in Fido.ver
    public static let versionToken = "z1"
    /// The Fido.ps1 release this port follows
    public static let version = "1.72"

    // MARK: Data (Fido.ps1 #region Data)

    public struct Edition: Sendable, Equatable {
        public let name: String
        /// productEditionId(s); Windows 11 has one per CPU family (x64, ARM64). For the UEFI Shell: 0 = Release, 1 = Debug.
        public let ids: [Int]
    }
    public struct Release: Sendable { public let name: String; public let editions: [Edition] }
    public struct WindowsVersion: Sendable {
        public let name: String
        /// The page type: `windows11`, `Windows10ISO`, `UEFI_SHELL 2.2`…
        public let pageType: String
        public let releases: [Release]
        public var isUEFIShell: Bool { pageType.hasPrefix("UEFI_SHELL") }
    }

    static func shell(_ tags: [String]) -> [Release] {
        tags.map { Release(name: $0, editions: [Edition(name: "Release", ids: [0]), Edition(name: "Debug", ids: [1])]) }
    }

    /// $WindowsVersions
    public static let windowsVersions: [WindowsVersion] = [
        WindowsVersion(name: "Windows 11", pageType: "windows11", releases: [
            // Thanks to Microsoft's hare-brained decision not to treat ARM64 as a CPU arch,
            // like they did for x86 and x64, we have to handle multiple IDs for each release...
            Release(name: "26H2 (Build 26300.9457 - 2026.09)", editions: [
                Edition(name: "Windows 11 Home/Pro/Edu", ids: [3813, 3816]),
                Edition(name: "Windows 11 Home China ", ids: [3814, 3817]),
                Edition(name: "Windows 11 Pro China ", ids: [3815, 3818]),
            ]),
        ]),
        WindowsVersion(name: "Windows 10", pageType: "Windows10ISO", releases: [
            Release(name: "22H2 v1 (Build 19045.2965 - 2023.05)", editions: [
                Edition(name: "Windows 10 Home/Pro/Edu", ids: [2618]),
                Edition(name: "Windows 10 Home China ", ids: [2378]),
            ]),
        ]),
        WindowsVersion(name: "UEFI Shell 2.2", pageType: "UEFI_SHELL 2.2", releases: shell([
            "26H2 (edk2-stable202608)", "26H1 (edk2-stable202602)", "25H2 (edk2-stable202511)", "25H1 (edk2-stable202505)",
            "24H2 (edk2-stable202411)", "24H1 (edk2-stable202405)", "23H2 (edk2-stable202311)", "23H1 (edk2-stable202305)",
            "22H2 (edk2-stable202211)", "22H1 (edk2-stable202205)", "21H2 (edk2-stable202108)", "21H1 (edk2-stable202105)",
            "20H2 (edk2-stable202011)",
        ])),
        WindowsVersion(name: "UEFI Shell 2.0", pageType: "UEFI_SHELL 2.0", releases: [
            Release(name: "4.632 [20100426]", editions: [Edition(name: "Release", ids: [0])]),
        ]),
    ]

    /// $ltrm: the left-to-right mark around the release names
    public static let ltrm = "\u{200E}"

    /// Get-Windows-Releases: the release names as shown, with the LRM before them and after ')'
    public static func releases(_ v: WindowsVersion) -> [String] {
        v.releases.map { ltrm + $0.name.replacingOccurrences(of: ")", with: ")" + ltrm) }
    }

    /// Get-Windows-Editions: the China editions are only offered with a Chinese locale
    public static func editions(_ r: Release, locale: String) -> [Edition] {
        r.editions.filter { !$0.name.contains("China") || locale.hasPrefix("zh") }
    }

    // MARK: Localization

    /// $EnglishMessages, in the order of the `-LocData` string DownloadISOThread() passes (net.c), whose messages are
    /// `selected_locale->txt[0]|MSG_135|…`: the entries after the locale name map to `locMessages`.
    public static let english = ["en-US", "Version", "Release", "Edition", "Language", "Architecture", "Download", "Continue",
                                 "Back", "Close", "Cancel", "Error", "Please wait...", "Download using a browser",
                                 "Download of Windows ISOs is unavailable due to Microsoft having altered their website to prevent it.",
                                 "PowerShell 3.0 or later is required to run this script.", "Do you want to go online and download it?",
                                 "This feature is not available on this platform."]
    public static let locMessages = [135, 136, 137, 138, 139, 40, 140, 141, 6, 7, 42, 142, 143, 144, 145, 146, 199]

    /// $Localized from `-LocData`, or nil when it starts with en-US (the English strings are used as they are)
    public static func localized(_ locData: [String]) -> [String]? {
        guard let first = locData.first, !first.hasPrefix("en-US") else { return nil }
        var l = locData
        // Adjust the $Localized array if we have more or fewer strings than in $EnglishMessages
        while l.count < english.count { l.append(english[l.count]) }
        return Array(l.prefix(english.count))
    }

    /// Get-Translation
    public static func translate(_ text: String, _ localized: [String]?) -> String {
        guard let i = english.firstIndex(of: text) else { return "(Untranslated)" }
        guard let l = localized, !l[i].isEmpty else { return text }
        return l[i]
    }

    /// Select-Language: whether a Microsoft language name suits the system locale (CurrentUICulture.Name). Fido's
    /// own quirks are kept (cz for Czech, ar for Bulgarian, $Locale for Spanish).
    public static func selectLanguage(_ name: String, sysLocale s: String, locale: String) -> Bool {
        func like(_ p: String) -> Bool { name.range(of: p, options: .caseInsensitive) != nil }
        func eq(_ p: String) -> Bool { name.caseInsensitiveCompare(p) == .orderedSame }
        func sw(_ p: String) -> Bool { s.lowercased().hasPrefix(p) }
        func ieq(_ p: String) -> Bool { s.caseInsensitiveCompare(p) == .orderedSame }
        return (sw("ar") && like("Arabic")) || (ieq("pt-BR") && like("Brazil")) || (sw("ar") && like("Bulgar"))
            || (ieq("zh-CN") && like("Chinese") && like("simp")) || (ieq("zh-TW") && like("Chinese") && like("trad"))
            || (sw("hr") && like("Croat")) || (sw("cz") && like("Czech")) || (sw("da") && like("Danish"))
            || (sw("nl") && like("Dutch")) || (ieq("en-US") && eq("English"))
            || (sw("en") && like("English") && (like("inter") || like("ingdom")))
            || (sw("et") && like("Eston")) || (sw("fi") && like("Finn")) || (ieq("fr-CA") && like("French") && like("Canad"))
            || (sw("fr") && eq("French")) || (sw("de") && like("German")) || (sw("el") && like("Greek"))
            || (sw("he") && like("Hebrew")) || (sw("hu") && like("Hungar")) || (sw("id") && like("Indones"))
            || (sw("it") && like("Italia")) || (sw("ja") && like("Japan")) || (sw("ko") && like("Korea"))
            || (sw("lv") && like("Latvia")) || (sw("lt") && like("Lithuania")) || (sw("ms") && like("Malay"))
            || (sw("nb") && like("Norw")) || (sw("fa") && like("Persia")) || (sw("pl") && like("Polish"))
            || (ieq("pt-PT") && eq("Portuguese")) || (sw("ro") && like("Romania")) || (sw("ru") && like("Russia"))
            || (sw("sr") && like("Serbia")) || (sw("sk") && like("Slovak")) || (sw("sl") && like("Slovenia"))
            || (ieq("es-ES") && eq("Spanish")) || (sw("es") && locale.caseInsensitiveCompare("es-ES") != .orderedSame && like("Spanish"))
            || (sw("sv") && like("Swed")) || (sw("th") && like("Thai")) || (sw("tr") && like("Turk"))
            || (sw("uk") && like("Ukrain")) || (sw("vi") && like("Vietnam"))
    }

    /// Get-Arch-From-Type
    public static func archName(_ type: Int) -> String {
        switch type {
        case 0: return "x86"
        case 1: return "x64"
        case 2: return "ARM64"
        default: return "Unknown"
        }
    }

    // MARK: Microsoft endpoints (Fido.ps1 #region Globals, Get-Windows-Languages, Get-Windows-Download-Links)

    public static let defaultTimeout: TimeInterval = 30
    /// MacRufus' cap on a reply held in memory (Fido's replies are a few kB)
    public static let maxReply: Int64 = 16 * 1024 * 1024

    /// The exception Invoke-WebRequest throws for a finished request, nil when it returns the body. `status` is 0
    /// when no response came; `error` is the transport error (also after a 2xx response: the body is truncated),
    /// `code` its URLError code; `tooLarge`: the body went beyond maxReply or its Content-Length.
    public static func webRequestError(status: Int, error: String?, code: Int? = nil, host: String? = nil,
                                       tooLarge: Bool, redirects: Bool) -> String? {
        if status == 0 {
            if let e = error, e.lowercased().contains("timed out") { return "The operation has timed out." }
            // WebExceptionStatus.NameResolutionFailure, also what a Windows without a network gets (URLError
            // cannotFindHost, dnsLookupFailed, notConnectedToInternet)
            if let code, [-1003, -1006, -1009].contains(code), let host { return "The remote name could not be resolved: '\(host)'" }
            return "Unable to connect to the remote server" + (error.map { ": " + $0 } ?? "")
        }
        if (300..<400).contains(status) && !redirects {
            return "The maximum redirection count has been exceeded. To increase the number of redirections allowed, "
                + "supply a higher value to the -MaximumRedirection parameter."
        }
        guard (200..<300).contains(status) else {
            return "The remote server returned an error: (\(status)) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)."
        }
        // A reply cut short must not be parsed as a complete one
        if tooLarge { return "Unable to read data from the transport connection: the reply is larger than \(maxReply) bytes." }
        if let e = error {
            if e.lowercased().contains("timed out") { return "The operation has timed out." }
            return "Unable to read data from the transport connection: \(e.hasSuffix(".") ? String(e.dropLast()) : e)."
        }
        return nil
    }

    public static let orgID = "y6jn8c31"
    public static let profileID = "606624d44113"
    public static let instanceID = "560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175"
    /// The Referer GetProductDownloadLinksBySku needs, else Microsoft's servers may deny it
    public static let referer = "https://www.microsoft.com/software-download/windows11"

    public struct APIError: Sendable, Equatable { public let type: Int; public let value: String }
    public struct Sku: Sendable, Equatable { public let id: String; public let language: String; public let localizedLanguage: String }
    public struct SkuInfo: Sendable { public var skus: [Sku] = []; public var errors: [APIError] = []; public init() {} }
    public struct DownloadOption: Sendable, Equatable { public let type: Int; public let uri: String }
    public struct DownloadLinks: Sendable { public var options: [DownloadOption] = []; public var errors: [APIError] = [] }

    static func errors(_ o: [String: Any]) -> [APIError] {
        ((o["Errors"] as? [[String: Any]]) ?? []).map {
            APIError(type: ($0["Type"] as? Int) ?? -1, value: ($0["Value"] as? String) ?? "")
        }
    }

    /// The reply of getskuinformationbyproductedition (nil: not JSON, as Invoke-RestMethod would return no object)
    public static func parseSkuInfo(_ data: Data) -> SkuInfo? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var r = SkuInfo()
        r.errors = errors(o)
        for s in (o["Skus"] as? [[String: Any]]) ?? [] {
            let id = (s["Id"] as? String) ?? (s["Id"] as? Int).map(String.init) ?? ""
            r.skus.append(Sku(id: id, language: (s["Language"] as? String) ?? "", localizedLanguage: (s["LocalizedLanguage"] as? String) ?? ""))
        }
        return r
    }

    /// The reply of GetProductDownloadLinksBySku
    public static func parseDownloadLinks(_ data: Data) -> DownloadLinks? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var r = DownloadLinks()
        r.errors = errors(o)
        for p in (o["ProductDownloadOptions"] as? [[String: Any]]) ?? [] {
            r.options.append(DownloadOption(type: (p["DownloadType"] as? Int) ?? -1, uri: (p["Uri"] as? String) ?? ""))
        }
        return r
    }

    /// One language of Get-Windows-Languages: the SKU of each edition ID (session index) that has it
    public struct Language: Sendable, Equatable {
        public let name: String
        public let displayName: String
        public var data: [(session: Int, sku: String)]
        public init(name: String, displayName: String, data: [(session: Int, sku: String)]) {
            self.name = name; self.displayName = displayName; self.data = data
        }
        public static func == (a: Language, b: Language) -> Bool {
            a.name == b.name && a.displayName == b.displayName && a.data.map(\.session) == b.data.map(\.session)
                && a.data.map(\.sku) == b.data.map(\.sku)
        }
    }

    /// Adds the SKUs of one session to the ordered language list ($languages[$Sku.Language])
    public static func merge(_ skus: [Sku], session: Int, into langs: inout [Language]) {
        for s in skus {
            if let i = langs.firstIndex(where: { $0.name == s.language }) {
                langs[i].data.append((session, s.id))
            } else {
                langs.append(Language(name: s.language, displayName: s.localizedLanguage, data: [(session, s.id)]))
            }
        }
    }

    /// The language preselected for the system locale: the last match, as Fido loops over all of them
    public static func defaultLanguage(_ langs: [Language], sysLocale: String, locale: String) -> Int {
        var sel = 0
        for (i, l) in langs.enumerated() where selectLanguage(l.name, sysLocale: sysLocale, locale: locale) { sel = i }
        return sel
    }

    /// One architecture of Get-Windows-Download-Links
    public struct Link: Sendable, Equatable {
        public let arch: String
        public let url: String
        public init(arch: String, url: String) { self.arch = arch; self.url = url }
    }

    /// The architecture preselected for the platform ($PlatformArch): the last match
    public static func defaultLink(_ links: [Link], platformArch: String) -> Int {
        var sel = 0
        for (i, l) in links.enumerated() where l.arch == platformArch { sel = i }
        return sel
    }

    /// Get-Code-715-123130-Message: the `msg-01` text of the download page, when it mentions 715-123130
    public static func parse715Message(_ html: String) -> String? {
        let flat = html.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        guard let re = try? NSRegularExpression(pattern: "<input id=\"msg-01\" type=\"hidden\" value=\"(.*?)\"/>"),
              let m = re.firstMatch(in: flat, range: NSRange(flat.startIndex..., in: flat)), let r = Range(m.range(at: 1), in: flat) else { return nil }
        var msg = String(flat[r]).replacingOccurrences(of: "&lt;", with: "<")
        msg = msg.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        msg = msg.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return msg.contains("715-123130") ? msg : nil
    }

    /// The fallback of Get-Code-715-123130-Message; the session ID and "." follow it
    public static let banMessage = "Your IP address has been banned by Microsoft for issuing too many ISO download requests or for "
        + "belonging to a region of the world where sanctions currently apply. Please try again later.\r\n"
        + "If you believe this ban to be in error, you can try contacting Microsoft by referring to "
        + "message code 715-123130 and session ID "

    // MARK: UEFI Shell (Get-Windows-Download-Links)

    /// The ISO and Version.xml URLs of a UEFI Shell release (`edition` 0 = Release, 1 = Debug)
    public static func uefiShell(_ v: WindowsVersion, release: Int, edition: Int) -> (iso: String, versionXML: String) {
        let tag = String(v.releases[release].name.split(separator: " ")[0])
        let shellVersion = v.pageType.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let url = "https://github.com/pbatard/UEFI-Shell/releases/download/" + tag
        let link = url + "/UEFI-Shell-" + shellVersion + "-" + tag + (edition == 0 ? "-RELEASE.iso" : "-DEBUG.iso")
        return (link, url + "/Version.xml")
    }

    /// `release.supported_archs.arch` of Version.xml, joined with ", " (nil if it does not parse)
    public static func parseSupportedArchs(_ xml: Data) -> String? {
        guard let doc = try? XMLDocument(data: xml, options: [.nodeLoadExternalEntitiesNever]), let nodes = try? doc.nodes(forXPath: "/release/supported_archs/arch") else { return nil }
        return nodes.compactMap(\.stringValue).joined(separator: ", ")
    }
}
