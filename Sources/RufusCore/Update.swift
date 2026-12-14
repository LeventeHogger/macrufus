import Foundation
import Security

// The parts of Rufus' update machinery that need neither the network nor the GUI: parser.c parse_update(), the
// version file lookup, version comparison and update interval of net.c CheckForUpdatesThread(), the DBX update
// helpers of net.c CheckForDBXUpdates() / UseLocalDbx(), and the MacRufus update signing key (pki.c).

/// RUFUS_UPDATE (rufus.h `update`): the content of a version file.
public struct RufusUpdate: Sendable, Equatable {
    public var version: [UInt16] = [0, 0, 0]
    public var platformMin: [UInt32] = [0, 0]
    public var downloadURL: String?
    public var releaseNotes: String?
    public init() {}
}

public enum RufusUpdateCheck {
    /// RUFUS_URL "/" for the update check. MacRufus' update server is its GitHub repository.
    public static let serverURL = "https://raw.githubusercontent.com/LeventeHogger/macrufus/main/update/"
    /// RUFUS_URL for the IDC_WEBSITE link of the new version dialog
    public static let websiteURL = "https://github.com/LeventeHogger/macrufus"
    /// The release, beta and test channels of CheckForUpdatesThread()
    public static let channels = ["release", "beta", "test"]
    /// DEFAULT_UPDATE_INTERVAL (net.c): one day
    public static let defaultInterval: Int64 = 24 * 3600
    /// RSA_SIGNATURE_SIZE
    public static let signatureSize = RufusSignature.signatureSize

    /// The version files CheckForUpdatesThread() requests for channel `k`, in order.
    ///
    /// Rufus starts from `<appname>[_<channel>]_win_<arch>_<major>.<minor>.ver` (e.g. `rufus_win_x64_10.0.ver`) and
    /// removes the last `.`/`_` component after each 404. MacRufus maps it to
    /// `macrufus[_<channel>]_mac_<flavour>_<macOS major>.<macOS minor>.ver`, with the macOS version in place of the
    /// Windows one. MacRufus deviation: `arch` is the flavour of the build (MacRufusFlavour: `universal`, `arm64`,
    /// `x64`), not the platform's architecture, so that each build updates to the same build:
    ///
    ///     macrufus_mac_universal_26.2.ver → macrufus_mac_universal_26.ver → macrufus_mac_universal.ver → macrufus_mac.ver
    ///
    /// As in Rufus, the loop records four cut positions and tries four names: the last cut (`macrufus.ver`) is
    /// computed but never requested.
    public static func versionFileNames(channel k: Int, arch: String, osMajor: Int, osMinor: Int) -> [String] {
        let base = "macrufus" + (k == 0 ? "" : "_" + channels[k]) + "_mac_\(arch.lowercased())_\(osMajor).\(osMinor).ver"
        var urlpath = Array(base.utf8)
        var verpos: [Int] = []
        var j = urlpath.count - 5
        while j > 0 && verpos.count < 4 {
            if urlpath[j] == UInt8(ascii: ".") || urlpath[j] == UInt8(ascii: "_") { verpos.append(j) }
            j -= 1
        }
        var names: [String] = []
        for p in verpos {
            names.append(String(decoding: urlpath, as: UTF8.self))
            urlpath = Array(urlpath[..<p]) + Array(".ver".utf8)
        }
        return names
    }

    /// The signature of a download (DownloadSignedFile() fetches `<url>.sig`). MacRufus deviation: the signatures of
    /// the release DMGs live next to the version files, as `<server>/<file name of the download>.sig`, which keeps the
    /// release page to the three downloads. nil when the URL has no file name.
    public static func downloadSignatureURL(_ url: String, server: String) -> String? {
        guard let u = URL(string: url), u.scheme != nil else { return nil }
        let name = u.lastPathComponent
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        guard !name.isEmpty, name != "/", name != ".", name != "..",
              let enc = name.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return (server.hasSuffix("/") ? server : server + "/") + enc + ".sig"
    }

    /// to_uint64_t() (net.c)
    public static func toUInt64(_ x: [UInt16]) -> UInt64 {
        x.prefix(3).reduce(UInt64(0)) { ($0 << 16) + UInt64($1) }
    }

    /// found_new_version (CheckForUpdatesThread): newer than this version (or forced by Alt-Y), and the OS is at
    /// least platform_min.
    public static func isNewVersion(_ u: RufusUpdate, current: [UInt16], forceUpdate: Int, osMajor: Int, osMinor: Int) -> Bool {
        (toUInt64(u.version) > toUInt64(current) || forceUpdate != 0)
            && (UInt32(osMajor) > u.platformMin[0] || (UInt32(osMajor) == u.platformMin[0] && UInt32(osMinor) >= u.platformMin[1]))
    }

    // MARK: Update interval

    public enum Schedule: Equatable, Sendable {
        /// "Check for updates disabled, as per settings."
        case disabled
        /// "Next update check in %lld seconds."
        case wait(Int64)
        case check
    }

    /// The non-forced checks of CheckForUpdatesThread(): `interval` is UpdateCheckInterval (0 is replaced by the
    /// default, and Rufus writes it back), `lastUpdate` LastUpdateCheck and `now` the local time, both in
    /// FILETIME seconds (fileTimeSeconds).
    public static func schedule(interval: Int32, lastUpdate: Int64, now: Int64) -> Schedule {
        if interval == -1 { return .disabled }
        let i = interval == 0 ? defaultInterval : Int64(interval)
        if now < lastUpdate + i { return .wait(lastUpdate + i - now) }
        return .check
    }

    /// GetSystemTime() → SystemTimeToFileTime() / 10000000: seconds since 1601-01-01 UTC, the unit Rufus stores
    /// in LastUpdateCheck.
    public static func fileTimeSeconds(_ d: Date) -> Int64 { Int64(floor(d.timeIntervalSince1970)) + 11_644_473_600 }

    // MARK: parser.c parse_update()

    static let allowedRTF = Set("abcdefghijklmnopqrstuvwxyz|~-_:*'".utf8)
    static let allowedStd = Set("\r\n ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!\"$%^&+=<>(){}[].,;#@/?".utf8)

    /// parse_update(buf, len): `buf` is the downloaded version file (the NUL terminator is added here). `u` is left
    /// untouched when the buffer is rejected, as Rufus leaves its global. `arch` is GetArchName() of the platform in
    /// Rufus, the flavour of the build in MacRufus (`download_url_<arch>` is preferred over `download_url`).
    public static func parseUpdate(_ file: Data, into u: inout RufusUpdate, arch: String) {
        var buf = [UInt8](file) + [0]
        var len = buf.count
        // strchr includes the NUL terminator in the search, so take care of backslash before NUL
        guard len >= 2, len <= 64 * 1024, buf[len - 1] == 0, buf[len - 2] != UInt8(ascii: "\\") else { return }
        // Sanitize the data - Not a silver bullet, but it helps
        len = (buf.firstIndex(of: 0) ?? len - 1) + 1   // Someone may be inserting NULs
        for i in 0..<(len - 1) {
            if buf[i] == UInt8(ascii: "\\") {
                // strchr() also finds the NUL terminator
                if buf[i + 1] != 0 && !allowedRTF.contains(buf[i + 1]) { buf[i] = UInt8(ascii: " ") }
            } else if !allowedRTF.contains(buf[i]) && !allowedStd.contains(buf[i]) {
                buf[i] = UInt8(ascii: " ")
            }
        }
        let data = Data(buf[0..<len])
        u.version = [0, 0, 0]
        u.platformMin = [5, 2]   // XP or later
        u.downloadURL = nil
        u.releaseNotes = nil
        if let v = sanitizedTokenData("version", data) {
            for (i, t) in strtok(v, ".").prefix(3).enumerated() { u.version[i] = UInt16(truncatingIfNeeded: atoi(t)) }
        }
        if let v = sanitizedTokenData("platform_min", data) {
            for (i, t) in strtok(v, ".").prefix(2).enumerated() { u.platformMin[i] = UInt32(truncatingIfNeeded: atoi(t)) }
        }
        u.downloadURL = sanitizedTokenData("download_url_" + arch.lowercased(), data) ?? sanitizedTokenData("download_url", data)
        u.releaseNotes = sanitizedTokenData("release_notes", data)
    }

    public static func parseUpdate(_ file: Data, arch: String) -> RufusUpdate {
        var u = RufusUpdate()
        parseUpdate(file, into: &u, arch: arch)
        return u
    }

    /// get_sanitized_token_data_buffer(): a literal `\n` becomes CR LF.
    static func sanitizedTokenData(_ token: String, _ data: Data) -> String? {
        guard let s = RufusParser.getTokenDataBuffer(token, 1, data) else { return nil }
        return s.replacingOccurrences(of: "\\n", with: "\r\n")
    }

    /// strtok(): the non-empty tokens between delimiters
    static func strtok(_ s: String, _ delim: Character) -> [String] { s.split(separator: delim).map(String.init) }

    /// atoi(): optional blanks and sign, then digits
    static func atoi(_ s: String) -> Int64 {
        var it = s.drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{0B}" || $0 == "\u{0C}" }[...]
        var neg = false
        if let c = it.first, c == "-" || c == "+" { neg = c == "-"; it = it.dropFirst() }
        var v: Int64 = 0
        for c in it {
            guard let d = c.wholeNumberValue, c.isASCII else { break }
            v = v &* 10 &+ Int64(d)
        }
        return Int64(Int32(truncatingIfNeeded: neg ? -v : v))
    }

    // MARK: Signatures (pki.c ValidateOpensslSignature)

    /// The public key of the private key that signs MacRufus' version files and releases (RSA-2048, e = 65537),
    /// in OpenSSL order without the leading 0x00 sign byte. The private key never enters the repository; see
    /// scripts/sign-update.sh.
    static let modulus: [UInt8] = [
        0xdb, 0xea, 0x0b, 0xed, 0x72, 0x06, 0x3e, 0x43, 0x26, 0x9d, 0x06, 0xf2, 0xfa, 0x3c,
        0x0b, 0x7a, 0xa0, 0x7e, 0xa7, 0x80, 0x03, 0x8f, 0x30, 0x44, 0x5e, 0x9c, 0xbc, 0xed,
        0x53, 0xd6, 0x76, 0x05, 0xe6, 0x76, 0x33, 0xa8, 0x9f, 0x89, 0xe6, 0x03, 0x4d, 0x7c,
        0x16, 0xd3, 0xed, 0x63, 0x63, 0x96, 0x27, 0x3f, 0xaf, 0xaf, 0x41, 0x8b, 0x81, 0x27,
        0x7e, 0x6b, 0x03, 0x6c, 0x5f, 0x9d, 0xe5, 0x5a, 0xcc, 0xa2, 0x6c, 0xc9, 0xe1, 0x3a,
        0xe1, 0x42, 0x20, 0x4d, 0x0a, 0x43, 0x94, 0x15, 0x66, 0x79, 0xe2, 0xb8, 0x12, 0xe8,
        0x4b, 0xb0, 0x58, 0x34, 0xda, 0x45, 0xdc, 0x4e, 0x17, 0x21, 0xbe, 0x93, 0x6e, 0x37,
        0xed, 0x04, 0x6a, 0x5a, 0x32, 0x1b, 0xf7, 0xee, 0x6a, 0xa9, 0x48, 0xfe, 0x55, 0xea,
        0x3b, 0x21, 0xd1, 0x65, 0x87, 0x82, 0x8a, 0xba, 0xe5, 0x5c, 0x6b, 0xc8, 0x95, 0x51,
        0x3a, 0x1b, 0x85, 0x84, 0x96, 0x17, 0x31, 0x30, 0xd0, 0xd8, 0x5d, 0x81, 0xe2, 0x97,
        0x8f, 0xb2, 0x4d, 0x80, 0xda, 0x48, 0x65, 0x36, 0xbd, 0x1e, 0x07, 0xb7, 0x06, 0x4a,
        0x5a, 0xcc, 0x98, 0xba, 0x33, 0x91, 0x00, 0x15, 0x42, 0xaf, 0xd9, 0x04, 0x0a, 0xba,
        0x55, 0x03, 0xb0, 0xb6, 0xe5, 0x96, 0xc3, 0x0d, 0x55, 0x08, 0x30, 0x40, 0x26, 0x2d,
        0xdc, 0x96, 0xfd, 0xd5, 0xac, 0x41, 0xf5, 0x6f, 0xca, 0x77, 0xe5, 0x2a, 0x57, 0x50,
        0x8a, 0x96, 0xb2, 0xaa, 0x42, 0x2b, 0x12, 0xfe, 0x53, 0xde, 0xfc, 0x31, 0xe6, 0x4c,
        0xe6, 0xfe, 0x1d, 0x79, 0x75, 0x29, 0x5b, 0x6f, 0x81, 0xfb, 0x46, 0xa2, 0xb7, 0x96,
        0xa2, 0xe0, 0x9a, 0x87, 0xb4, 0xd8, 0x71, 0xfc, 0x09, 0x40, 0x8d, 0x2b, 0xf6, 0x4d,
        0x21, 0x86, 0xcc, 0xaf, 0x37, 0x5e, 0x8f, 0x47, 0xf4, 0x5e, 0x8b, 0x8f, 0x63, 0x8a,
        0x9d, 0x71, 0x01, 0x95,
    ]
    nonisolated(unsafe) static let publicKey: SecKey? = {
        #if DEBUG
        // MACRUFUS_DEBUG_UPDATE_KEY=<modulus in hex> (`openssl rsa -pubin -noout -modulus`): a test key for a local server
        if let hex = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_UPDATE_KEY"], !hex.isEmpty {
            let h = Array((hex.hasPrefix("Modulus=") ? String(hex.dropFirst(8)) : hex).utf8)
            var m = stride(from: 0, to: h.count - 1, by: 2).compactMap { UInt8(String(decoding: h[$0...$0 + 1], as: UTF8.self), radix: 16) }
            while m.first == 0 { m.removeFirst() }
            return RufusSignature.rsaPublicKey(modulus: m)
        }
        #endif
        return RufusSignature.rsaPublicKey(modulus: modulus)
    }()

    /// ValidateOpensslSignature() with MacRufus' key: `signature` is `openssl dgst -sha256 -sign` of `data`.
    public static func isValidSignature(_ data: Data, signature: Data) -> Bool {
        RufusSignature.isValid(data, signature: signature, key: publicKey)
    }
}

// MARK: - DBX updates (net.c CheckForDBXUpdates, UseLocalDbx; res/dbx/dbx_info.h)

public enum RufusDBX {
    /// dbx_info.h: the GitHub API URL of each DBX and the commit epoch of the embedded copy, for arch i + 1.
    public static let info: [(url: String, timestamp: UInt64)] = [
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_ia32.efiauth2", 1788300339),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_x64.efiauth2", 1788300339),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_arm.efiauth2", 1788300339),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_aarch64.efiauth2", 1788300339),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_ia64.efiauth2", 0),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_riscv64.efiauth2", 0),
        ("https://api.github.com/repos/microsoft/secureboot_objects/contents/PostSignedObjects/SignedByKEK2023/dbx_loongarch64.efiauth2", 0),
    ]
    /// iso.c efi_archname[]
    public static let efiArchName = ["", "ia32", "x64", "arm", "aa64", "ia64", "riscv64", "loongarch64", "ebc"]

    static let settingPrefix = "DBXTimestamp_"
    /// "DBXTimestamp_%s"
    public static func settingName(arch: Int) -> String { settingPrefix + efiArchName[arch] }
    /// "dbx_%s.bin", in app_data_dir\FILES_DIR
    public static func fileName(arch: Int) -> String { "dbx_" + efiArchName[arch] + ".bin" }

    /// UseLocalDbx(arch): the downloaded DBX is newer than the embedded one.
    public static func useLocal(arch: Int, storedTimestamp: Int64) -> Bool {
        guard arch >= 1 && arch <= info.count else { return false }
        return UInt64(bitPattern: storedTimestamp) > info[arch - 1].timestamp
    }

    /// The commits query of CheckForDBXUpdates(): `…/contents/<path>` → `…/commits?path=<path, / as %2F>&page=1&per_page=1`.
    public static func timestampURL(_ url: String) -> String? {
        guard let r = url.range(of: "contents/") else { return nil }
        let path = url[r.upperBound...].replacingOccurrences(of: "/", with: "%2F")
        return String(url[..<r.lowerBound]) + "commits?path=" + path + "&page=1&per_page=1"
    }

    /// The epoch of the first `"date":[ ]*"YYYY-MM-DDTHH:MM:SSZ"` of a GitHub commits reply (sscanf + _mkgmtime64).
    public static func commitTimestamp(_ json: Data) -> UInt64? {
        let s = String(decoding: json.prefix { $0 != 0 }, as: UTF8.self)
        guard let r = s.range(of: "\"date\":") else { return nil }
        var c = s[r.upperBound...]
        while let f = c.first, f == " " || f == "\"" { c = c.dropFirst() }
        let value = c.prefix { $0 != "\"" }
        // "%d-%d-%dT%d:%d:%dZ": six numbers separated by these literals
        // (sscanf's int fields; a value that does not fit one gives no timestamp)
        var fields: [Int32] = []
        var rest = Substring(value)
        for sep in ["-", "-", "T", ":", ":", ""] {
            rest = rest.drop { $0 == " " }
            var num = ""
            if let f = rest.first, f == "-" || f == "+" { num.append(f); rest = rest.dropFirst() }
            while let f = rest.first, f.isASCII, f.isNumber { num.append(f); rest = rest.dropFirst() }
            guard let n = Int32(num) else { break }
            fields.append(n)
            if sep.isEmpty { break }
            guard rest.first.map(String.init) == sep else { break }
            rest = rest.dropFirst()
        }
        guard fields.count == 6 else { return nil }
        let (year, yearOverflow) = fields[0].subtractingReportingOverflow(1900)
        let (month, monthOverflow) = fields[1].subtractingReportingOverflow(1)
        guard !yearOverflow && !monthOverflow else { return nil }
        var t = tm()
        t.tm_year = year; t.tm_mon = month; t.tm_mday = fields[2]
        t.tm_hour = fields[3]; t.tm_min = fields[4]; t.tm_sec = fields[5]
        let e = timegm(&t)
        return e < 0 ? nil : UInt64(e)
    }
}

// MARK: - Flavours

/// MacRufus ships three builds, each in its own DMG: universal (the main one), arm64 only and x86_64 only. An app
/// updates to the same flavour: it reads `macrufus_mac_<flavour>.ver` (as Rufus reads `rufus_win_<arch>.ver` for the
/// build that runs), and installs only an app of its own flavour.
public enum MacRufusFlavour: String, Sendable, CaseIterable {
    case universal, arm64, x64

    /// For log lines: "universal", "arm64 only", "x64 only"
    public var name: String { self == .universal ? "universal" : rawValue + " only" }

    /// The file name of this flavour's release DMG (scripts/make-dmg.sh), for a `version` as people read it
    /// ("4.16-1"): the universal build is the plain "MacRufus-4.16-1.dmg", the others add "_arm64" and "_x64". GitHub
    /// lists release assets by name, and '.' sorts before '_', so the main build comes first.
    public func dmgName(version: String) -> String {
        "MacRufus-\(version)\(self == .universal ? "" : "_" + rawValue).dmg"
    }

    /// The flavour of the running app: from its executables, or the slice that runs when they cannot be read
    public static let running: MacRufusFlavour = {
        let main = Bundle.main
        if main.bundleURL.pathExtension == "app", let f = MacRufusSelfUpdate.flavour(app: main.bundleURL) { return f }
        if let exe = main.executableURL, let f = MacRufusSelfUpdate.flavour([MacRufusSelfUpdate.machOCPUTypes(of: exe)]) {
            return f
        }
        #if arch(arm64)
        return .arm64
        #else
        return .x64
        #endif
    }()
}

// MARK: - Self-update (stdlg.c NewVersionCallback, IDC_DOWNLOAD case 2)

/// MacRufus deviation: Rufus launches the downloaded `rufus-x.y.exe` where the user saved it, and the old executable
/// stays behind. A Mac app is a bundle inside a disk image, so Launch installs it instead: the DMG is attached
/// read-only on a private mount point, the app in it is checked (same bundle identifier, newer version as Rufus
/// compares them, `codesign --verify --deep --strict`, the same flavour), copied next to the running bundle on the same
/// volume, checked again, and swapped in with one atomic rename. The app is never half replaced: until the swap the running
/// bundle is untouched, and after it the whole new copy is in place.
///
/// Quarantine: MacRufus downloads the DMG itself (URLSession, written by the app, no LSFileQuarantineEnabled), so the
/// DMG, the attached volume and the copied app carry no `com.apple.quarantine`; Gatekeeper only assesses quarantined
/// apps, so the new version starts without a prompt, as the approved old one does. Extended attributes are copied
/// as they are (none are added or removed); macOS may add `com.apple.provenance` to the files the app creates, which
/// does not trigger an assessment.
public enum MacRufusSelfUpdate {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// The running bundle cannot be replaced in place: the DMG is opened in Finder instead
        case cannotReplace(String)
        /// The downloaded app is not one to install (MSG_214, "Failed to launch new application: …")
        case invalid(String)
        public var description: String {
            switch self { case .cannotReplace(let s), .invalid(let s): return s }
        }
    }

    /// Why the app bundle at `bundle` cannot be replaced in place, or nil. `isReadOnlyVolume` is the
    /// volumeIsReadOnly resource value of the bundle, and `writable(path)` access(path, W_OK).
    public static func replaceBlocker(bundle: String, isReadOnlyVolume: Bool, writable: (String) -> Bool) -> String? {
        guard bundle.hasSuffix(".app") else { return "not running from an application bundle" }
        if bundle.contains("/AppTranslocation/") { return "running from App Translocation" }
        if isReadOnlyVolume { return "running from a read-only volume" }
        let parent = (bundle as NSString).deletingLastPathComponent
        if !writable(parent) { return "no write permission on '\(parent)'" }
        // The old bundle is deleted after the swap
        for p in [bundle, bundle + "/Contents", bundle + "/Contents/MacOS", bundle + "/Contents/Resources"] where !writable(p) {
            return "no write permission on '\(p)'"
        }
        return nil
    }

    public static func replaceBlocker(bundle: URL) -> String? {
        let ro = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        return replaceBlocker(bundle: bundle.path, isReadOnlyVolume: ro == true) { access($0, W_OK) == 0 || errno == ENOENT }
    }

    /// CFBundleShortVersionString read as parse_update() reads a version: strtok(".") and atoi(), three parts
    public static func versionParts(_ s: String) -> [UInt16] {
        var v: [UInt16] = [0, 0, 0]
        for (i, t) in RufusUpdateCheck.strtok(s, ".").prefix(3).enumerated() { v[i] = UInt16(truncatingIfNeeded: RufusUpdateCheck.atoi(t)) }
        return v
    }

    /// found_new_version without platform_min: newer by to_uint64_t(), or any version with Alt-Y (force_update)
    public static func isNewer(_ candidate: [UInt16], than current: [UInt16], forceUpdate: Int) -> Bool {
        RufusUpdateCheck.toUInt64(candidate) > RufusUpdateCheck.toUInt64(current) || forceUpdate != 0
    }

    /// CPU_TYPE_ARM64 (arm64 and arm64e), CPU_TYPE_X86_64
    static let cpuTypeARM64: UInt32 = 0x0100_000c
    static let cpuTypeX86_64: UInt32 = 0x0100_0007

    /// The CPU types of a Mach-O file, thin or universal (fat), from its headers
    public static func machOCPUTypes(_ d: Data) -> [UInt32] {
        let b = [UInt8](d)
        func be32(_ o: Int) -> UInt32? { o + 4 <= b.count ? b[o..<o + 4].reduce(0) { $0 << 8 | UInt32($1) } : nil }
        guard let magic = be32(0) else { return [] }
        switch magic {
        case 0xcafe_babe, 0xcafe_babf:    // FAT_MAGIC, FAT_MAGIC_64 (big endian headers)
            guard let n = be32(4), n < 32 else { return [] }
            let size = magic == 0xcafe_babe ? 20 : 32
            return (0..<Int(n)).compactMap { be32(8 + $0 * size) }
        case 0xcffa_edfe, 0xcefa_edfe:    // MH_MAGIC_64, MH_MAGIC (little endian)
            return be32(4).map { [$0.byteSwapped] } ?? []
        default:
            return []
        }
    }

    public static func machOCPUTypes(of executable: URL) -> [UInt32] {
        guard let h = try? FileHandle(forReadingFrom: executable) else { return [] }
        defer { try? h.close() }
        return machOCPUTypes((try? h.read(upToCount: 4096)) ?? Data())
    }

    /// The flavour of a set of executables (the CPU types of each): universal if every one has both slices, arm64
    /// or x64 if every one has that slice only, nil for none or a mix
    public static func flavour(_ binaries: [[UInt32]]) -> MacRufusFlavour? {
        let kinds = Set(binaries.map { t -> MacRufusFlavour? in
            switch (t.contains(cpuTypeARM64), t.contains(cpuTypeX86_64)) {
            case (true, true): return .universal
            case (true, false): return .arm64
            case (false, true): return .x64
            case (false, false): return nil
            }
        })
        guard kinds.count == 1, let k = kinds.first else { return nil }
        return k
    }

    /// The flavour of the app bundle at `app`, from every executable in Contents/MacOS
    public static func flavour(app: URL) -> MacRufusFlavour? {
        let macos = app.appendingPathComponent("Contents/MacOS")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: macos.path)) ?? []
        return flavour(names.map { machOCPUTypes(of: macos.appendingPathComponent($0)) })
    }

    /// The checks of the app found in the DMG. `flavour` is the one of the running app: an update keeps it.
    public static func validate(app: URL, bundleID: String, current: [UInt16], forceUpdate: Int, flavour: MacRufusFlavour,
                                log: (String) -> Void) throws(Failure) {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] else {
            throw .invalid("'\(app.lastPathComponent)' has no Info.plist")
        }
        let id = info["CFBundleIdentifier"] as? String ?? ""
        guard id == bundleID else { throw .invalid("bundle identifier '\(id)' is not '\(bundleID)'") }
        let vs = info["CFBundleShortVersionString"] as? String ?? ""
        guard isNewer(versionParts(vs), than: current, forceUpdate: forceUpdate) else {
            throw .invalid("version \(MacRufusVersion.display(versionParts(vs))) is not newer than \(MacRufusVersion.display(current))")
        }
        do {
            try Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        } catch {
            throw .invalid("the code signature of '\(app.lastPathComponent)' is invalid: \(error)")
        }
        let macos = app.appendingPathComponent("Contents/MacOS")
        let exe = info["CFBundleExecutable"] as? String ?? ""
        let binaries = ((try? FileManager.default.contentsOfDirectory(atPath: macos.path)) ?? []).sorted()
        guard !exe.isEmpty, binaries.contains(exe) else { throw .invalid("'\(app.lastPathComponent)' has no executable") }
        guard let f = Self.flavour(binaries.map { machOCPUTypes(of: macos.appendingPathComponent($0)) }) else {
            throw .invalid("the executables of '\(app.lastPathComponent)' are not of one architecture")
        }
        guard f == flavour else { throw .invalid("'\(app.lastPathComponent)' is \(f.name), not \(flavour.name) as this one") }
        log("Found \(app.lastPathComponent) \(MacRufusVersion.display(versionParts(vs))) (\(id)): code signature and architecture are valid ✓")
    }

    /// Writes the verified bytes of the DMG to a new private (0700) directory, so that the file that is attached is
    /// the one whose signature was checked, and attaches it with hdiutil attach -nobrowse -readonly -noautoopen on
    /// a mount point in the same directory. Returns the directory and the mount point.
    public static func attach(_ dmg: Data, name: String) throws(Failure) -> (dir: URL, mountPoint: URL) {
        var tmpl = Array((NSTemporaryDirectory() as NSString).appendingPathComponent("macrufus-update.XXXXXX").utf8CString)
        guard let p = mkdtemp(&tmpl) else { throw .invalid("could not create a mount point: \(String(cString: strerror(errno)))") }
        let dir = URL(fileURLWithPath: String(cString: p))
        let file = dir.appendingPathComponent(name.isEmpty || name.contains("/") ? "update.dmg" : name)
        let mp = dir.appendingPathComponent("mnt")
        do {
            try dmg.write(to: file, options: .withoutOverwriting)
            try FileManager.default.createDirectory(at: mp, withIntermediateDirectories: false)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw .invalid("could not create '\(file.path)': \(error.localizedDescription)")
        }
        do {
            try Shell.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mp.path, file.path])
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw .invalid("could not attach '\(file.lastPathComponent)': \(error)")
        }
        return (dir, mp)
    }

    /// diskutil eject (hdiutil detach -force if that fails), then the private directory is deleted. hdiutil attach
    /// stays, as its replacement (diskutil image attach) does not exist on older macOS versions.
    public static func detach(_ dir: URL, _ mp: URL, log: (String) -> Void) {
        if (try? Shell.run("/usr/sbin/diskutil", ["eject", mp.path])) == nil {
            do { try Shell.run("/usr/bin/hdiutil", ["detach", "-force", mp.path]) } catch {
                log("WARNING: Could not detach \(mp.path): \(error)")
                return
            }
        }
        log("Detached \(mp.path)")
        try? FileManager.default.removeItem(at: dir)
    }

    /// The application at the root of the attached DMG (a directory, not a link)
    public static func findApp(in mp: URL) throws(Failure) -> URL {
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: mp.path)) ?? []).sorted() where name.hasSuffix(".app") {
            let u = mp.appendingPathComponent(name)
            var st = stat()
            if lstat(u.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR { return u }
        }
        throw .invalid("no application in the disk image")
    }

    /// Copies `app` next to `bundle` (same directory, so the same volume), checks the copy, and swaps the two in one
    /// rename (RENAME_SWAP); the old bundle, now at the temporary name, is deleted.
    public static func replace(_ bundle: URL, with app: URL, log: (String) -> Void) throws(Failure) {
        let fm = FileManager.default
        let tmp = bundle.deletingLastPathComponent().appendingPathComponent(".\(bundle.lastPathComponent).update-\(getpid())")
        // Permissions (also App Management) and read-only file systems: the Finder fallback. Anything else fails.
        func failure(_ what: String, _ e: Int32) -> Failure {
            [EACCES, EPERM, EROFS].contains(e) ? .cannotReplace("\(what): \(String(cString: strerror(e)))")
                : .invalid("\(what): \(String(cString: strerror(e)))")
        }
        try? fm.removeItem(at: tmp)
        do {
            try fm.copyItem(at: app, to: tmp)
        } catch {
            try? fm.removeItem(at: tmp)
            let ns = error as NSError
            let e = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) }
                ?? (ns.code == NSFileWriteNoPermissionError ? EACCES : ns.code == NSFileWriteVolumeReadOnlyError ? EROFS : EIO)
            throw failure("could not copy '\(app.lastPathComponent)' to '\(tmp.path)'", e)
        }
        do {
            try Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", tmp.path])
        } catch {
            try? fm.removeItem(at: tmp)
            throw .invalid("the copy of '\(app.lastPathComponent)' is invalid: \(error)")
        }
        if renamex_np(tmp.path, bundle.path, UInt32(RENAME_SWAP)) != 0 {
            let e = errno
            try? fm.removeItem(at: tmp)
            throw failure("could not replace '\(bundle.path)'", e)
        }
        log("Replaced '\(bundle.path)' with the new version")
        do { try fm.removeItem(at: tmp) } catch { log("WARNING: Could not delete the previous version at '\(tmp.path)': \(error.localizedDescription)") }
    }

    /// The whole install: attach, check, replace, detach. `dmg` holds the verified bytes of the download `name`,
    /// `bundle` is the running app (Bundle.main.bundleURL).
    public static func install(dmg: Data, name: String, bundle: URL, bundleID: String, current: [UInt16], forceUpdate: Int,
                               log: (String) -> Void) throws(Failure) {
        if let why = replaceBlocker(bundle: bundle) { throw .cannotReplace(why) }
        guard let running = flavour(app: bundle) else { throw .invalid("the architecture of '\(bundle.path)' is unknown") }
        let (dir, mp) = try attach(dmg, name: name)
        log("Attached '\(name)' on \(mp.path)")
        defer { detach(dir, mp, log: log) }
        let app = try findApp(in: mp)
        try validate(app: app, bundleID: bundleID, current: current, forceUpdate: forceUpdate, flavour: running, log: log)
        try replace(bundle, with: app, log: log)
    }
}
