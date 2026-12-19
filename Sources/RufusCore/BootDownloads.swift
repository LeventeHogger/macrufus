import Foundation

// Files Rufus downloads before formatting (rufus.c BootCheckThread: Syslinux ldlinux.sys/.bss, GRUB2 core.img,
// Grub4DOS grldr, the Syslinux v6 ldlinux.c32, the v4 menu.c32/vesamenu.c32 replacements, MS-DOS diskcopy.dll),
// with the prompts it shows.
//
// Layout under FormatJob.downloadDir mirrors Rufus' "%APPDATA%\Rufus" FILES_DIR ("Rufus"):
//   syslinux-<ver><ext>/ldlinux.sys|.bss (+ .sig)    grub-<grub2_version>/core.img (+ .sig)
//   syslinux-6.04/ldlinux.c32 (+ .sig)               syslinux-4.07/menu.c32|vesamenu.c32 (+ .sig)
//   grub4dos-0.4.6a/grldr (+ .sig)                   diskcopy.dll (no signature: size + SHA-256 checked)
// The helper reads them from there (BootFiles), checking the signatures again (read_signed_file).
//
// Two entry points:
// - `check(job:downloadDir:ui:)` runs the BootCheckThread download section exactly (prompts, buttons, fallbacks,
//   404 retries, "use embedded instead"). The GUI should call this one.
// - `required(for:downloadDir:)` only lists what is missing (no I/O besides reading the download dir).

public struct BootDownload: Codable, Sendable, Hashable {
    public var url: String              // e.g. https://rufus.ie/files/syslinux-6.04/pre1/ldlinux.sys
    public var fileName: String         // name under FormatJob.downloadDir (same relative layout Rufus uses in its app data dir)
    public var promptTitleID: String    // MSG id of the confirmation title
    public var promptTextID: String     // MSG id of the confirmation text
    public var promptArgs: [String]
    public var optional: Bool           // Rufus continues without it if declined (e.g. old .c32 replacements)
    /// The prompt's title arguments (MSG_083 and MSG_103 take the file name).
    public var promptTitleArgs: [String] = []
    /// Notification() buttons: "yesNo" or "yesNoCancel".
    public var buttons: String = "yesNoCancel"
    /// URLs tried in order until one answers (GRUB2: the version cut at '.'/'-'; Syslinux: without the extra version).
    public var candidateURLs: [String] = []
    /// The detached signature (url + ".sig") must validate (DownloadSignedFile); false for diskcopy.dll.
    public var signed: Bool = true
    /// PrintInfo() id shown before the prompt (MSG_204 / MSG_206), with fileName's base name as argument.
    public var infoID: String?
    /// Prompts shared by several files (ldlinux.sys + .bss are asked once).
    public var promptGroup: String?

    public init(url: String, fileName: String, promptTitleID: String, promptTextID: String, promptArgs: [String], optional: Bool) {
        self.url = url; self.fileName = fileName; self.promptTitleID = promptTitleID
        self.promptTextID = promptTextID; self.promptArgs = promptArgs; self.optional = optional
        self.candidateURLs = [url]
    }
}

/// What the GUI provides to `BootDownloads.check`: Notification(), PrintInfo(), uprintf() and the download itself.
public protocol BootCheckUI: AnyObject {
    /// Notification(MB_YESNO[CANCEL] | MB_ICONWARNING/ERROR, title, text): returns "yes", "no", "cancel" or "ok".
    /// `buttons`: "ok", "yesNo", "yesNoCancel"; `icon`: "warning", "error". An empty `textID` means the text is
    /// `textArgs[0]` verbatim (Rufus' WindowsErrorString() cases).
    func notification(buttons: String, icon: String, titleID: String, titleArgs: [String], textID: String, textArgs: [String]) -> String
    /// PrintInfo(0, msg_id, args…)
    func printInfo(_ id: String, _ args: [String])
    /// uprintf()
    func log(_ s: String)
    /// DownloadToFileOrBuffer(): HTTP GET with the download progress dialog when `progress` is true.
    /// Returns the HTTP status (0 on network failure) and the body for 200.
    func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?)
}

public enum BootCheckResult: Sendable, Equatable { case proceed, cancel, downloadError, error }

public enum BootDownloads {
    public static let filesURL = "https://rufus.ie/files"                  // FILES_URL
    // MS-DOS (rufus.h)
    public static let diskcopyURL = "https://msdl.microsoft.com/download/symbols/diskcopy.dll/54505118173000/diskcopy.dll"
    public static let diskcopyHash = "95fc0786f5bc0a6db5c0604b31ac18fbed0502a2c6858e5fb02a647983ae03c7"
    public static let diskcopySize = 0x16ee00
    public static let symbolServerUserAgent = "Microsoft-Symbol-Server/10.0.22621.755"
    public static let oldC32Names = ["menu.c32", "vesamenu.c32"]          // OLD_C32_NAMES

    // MARK: - Where the helper finds each file (relative to downloadDir)

    public static func grub2CorePath(_ grub2Version: String) -> String { "grub-\(grub2Version)/core.img" }
    public static func ldlinuxPath(_ r: ImgReport, ext: String) -> String { "syslinux-\(r.slVersionStr)\(r.slVersionExt)/ldlinux.\(ext)" }
    public static var ldlinuxC32Path: String { "syslinux-\(EmbeddedBootVersions.syslinuxStr[1])/ldlinux.c32" }
    public static func oldC32Path(_ i: Int) -> String { "syslinux-\(EmbeddedBootVersions.syslinuxStr[0])/\(oldC32Names[i])" }
    public static var grldrPath: String { "grub4dos-\(EmbeddedBootVersions.grub4dos)/grldr" }
    public static let diskcopyPath = "diskcopy.dll"

    /// The GRUB2 core.img URLs BootCheckThread tries: grub2_version cut at each '.' or '-' from the end
    /// (starting with the full string), until the server has one.
    public static func grub2CandidateURLs(_ version: String) -> [String] {
        var urls: [String] = []
        let chars = Array(version.utf8)
        var i = chars.count
        while i > 0 {
            let c: UInt8 = i < chars.count ? chars[i] : 0
            if c == 0 || c == UInt8(ascii: ".") || c == UInt8(ascii: "-") {
                urls.append("\(filesURL)/grub-\(String(decoding: chars[0..<i], as: UTF8.self))/core.img")
            }
            i -= 1
        }
        return urls
    }

    // MARK: - The list of what is missing

    public static func required(for job: FormatJob, downloadDir: String) -> [BootDownload] {
        var list: [BootDownload] = []
        let have = { (rel: String) in RufusSignature.readSignedFile(downloadDir + "/" + rel) != nil }
        if job.zeroDrive || job.bootType == .nonBootable { return [] }
        switch job.bootType {
        case .image:
            guard let r = job.imgReport, job.targetType == .bios else { return [] }
            if job.partitionStyle == .mbr && r.hasGrub2 != 0 && !r.grub2Version.isEmpty && r.grub2Version != EmbeddedBootVersions.grub2
                && !have(grub2CorePath(r.grub2Version)) {
                var d = BootDownload(url: grub2CandidateURLs(r.grub2Version)[0], fileName: grub2CorePath(r.grub2Version),
                                     promptTitleID: "MSG_115", promptTextID: "MSG_116",
                                     promptArgs: [r.grub2Version, EmbeddedBootVersions.grub2], optional: true)
                d.candidateURLs = grub2CandidateURLs(r.grub2Version)
                list.append(d)
            }
            if job.partitionStyle == .mbr && r.hasSyslinux {
                if r.slVersion >> 8 < 5 {
                    for i in 0..<oldC32Names.count where r.hasOldC32.count > i && r.hasOldC32[i] && !have(oldC32Path(i)) {
                        var d = BootDownload(url: "\(filesURL)/\(oldC32Path(i))", fileName: oldC32Path(i),
                                             promptTitleID: "MSG_083", promptTextID: "MSG_084",
                                             promptArgs: [oldC32Names[i], oldC32Names[i]], optional: true)
                        d.promptTitleArgs = [oldC32Names[i]]; d.buttons = "yesNo"; d.infoID = "MSG_204"
                        list.append(d)
                    }
                } else if r.slVersion != EmbeddedBootVersions.syslinux[1] || r.slVersionExt != EmbeddedBootVersions.syslinuxExt[1] {
                    if !(have(ldlinuxPath(r, ext: "sys")) && have(ldlinuxPath(r, ext: "bss"))) {
                        for ext in ["sys", "bss"] {
                            var d = BootDownload(url: "\(filesURL)/\(ldlinuxPath(r, ext: ext))", fileName: ldlinuxPath(r, ext: ext),
                                                 promptTitleID: "MSG_115", promptTextID: "MSG_114",
                                                 promptArgs: [r.slVersionStr, r.slVersionExt,
                                                              EmbeddedBootVersions.syslinuxStr[1], EmbeddedBootVersions.syslinuxExt[1]],
                                                 optional: r.slVersion == EmbeddedBootVersions.syslinux[1])
                            d.buttons = "yesNo"; d.promptGroup = "ldlinux"
                            if !r.slVersionExt.isEmpty {
                                d.candidateURLs.append("\(filesURL)/syslinux-\(r.slVersionStr)/ldlinux.\(ext)")
                            }
                            list.append(d)
                        }
                    }
                }
            }
        case .syslinuxV6:
            if !have(ldlinuxC32Path) {
                var d = BootDownload(url: "\(filesURL)/\(ldlinuxC32Path)", fileName: ldlinuxC32Path,
                                     promptTitleID: "MSG_103", promptTextID: "MSG_104",
                                     promptArgs: ["Syslinux v5.0", "ldlinux.c32", "Syslinux v5+", "ldlinux.c32"], optional: true)
                d.promptTitleArgs = ["ldlinux.c32"]; d.infoID = "MSG_206"
                list.append(d)
            }
        case .msdos:
            if !FileManager.default.fileExists(atPath: downloadDir + "/" + diskcopyPath) {
                var d = BootDownload(url: diskcopyURL, fileName: diskcopyPath, promptTitleID: "MSG_115", promptTextID: "MSG_337",
                                     promptArgs: ["diskcopy.dll"], optional: false)
                d.buttons = "yesNo"; d.signed = false
                list.append(d)
            }
        case .grub4dos:
            if !have(grldrPath) {
                var d = BootDownload(url: "\(filesURL)/\(grldrPath)", fileName: grldrPath,
                                     promptTitleID: "MSG_103", promptTextID: "MSG_104",
                                     promptArgs: ["Grub4DOS 0.4", "grldr", "Grub4DOS", "grldr"], optional: true)
                d.promptTitleArgs = ["grldr"]; d.infoID = "MSG_206"
                list.append(d)
            }
        default:
            break
        }
        return list
    }

    // MARK: - BootCheckThread, download section

    /// The BootCheckThread() branches that download boot files (from "If the selected target doesn't include BIOS,
    /// skip file downloads" to the Grub4DOS branch), plus the MS-DOS 64 KB cluster check that sits in the same branch.
    /// The image checks before it (size, revoked bootloaders, WUE, ISO→ESP) are the GUI's (AppStart.swift bootCheck).
    public static func check(job: FormatJob, downloadDir: String, sizeCheck: Bool = true, ui: BootCheckUI) -> BootCheckResult {
        let fm = FileManager.default
        let log = { (s: String) in ui.log(s) }
        func signed(_ rel: String) -> Data? { RufusSignature.readSignedFile(downloadDir + "/" + rel, log: log) }

        /// DownloadSignedFile(url, file, hMainDialog, bPromptOnError, bSaveSig = TRUE): the file length, 0 on error.
        func downloadSigned(_ url: String, to rel: String, promptOnError: Bool) -> (len: Int, status: Int) {
            var status = 404
            var ok = false
            defer {
                if promptOnError && !ok {
                    ui.printInfo("MSG_242", [])
                    // StrError(APPERR(ERROR_BAD_SIGNATURE)) = MSG_172; otherwise Rufus shows WindowsErrorString()
                    if status == 403 {
                        _ = ui.notification(buttons: "ok", icon: "error", titleID: "MSG_044", titleArgs: [], textID: "MSG_172", textArgs: [])
                    } else {
                        _ = ui.notification(buttons: "ok", icon: "error", titleID: "MSG_044", titleArgs: [], textID: "",
                                            textArgs: [status == 0 ? "\(url): no connection" : "\(url): HTTP \(status)"])
                    }
                }
            }
            let (st, body) = ui.download(url, userAgent: nil, progress: true)
            status = st
            guard st == 200, let data = body, !data.isEmpty else { return (0, st) }
            let (sst, sig) = ui.download(url + ".sig", userAgent: nil, progress: false)
            guard sst == 200, let s = sig, s.count == RufusSignature.signatureSize, RufusSignature.isValid(data, signature: s) else {
                log("FATAL: Download signature is invalid ✗")
                status = 403
                return (0, 403)
            }
            log("Download signature is valid ✓")
            let dest = URL(fileURLWithPath: downloadDir).appendingPathComponent(rel)
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try s.write(to: URL(fileURLWithPath: dest.path + ".sig"))
                status = 206
                try data.write(to: dest)
            } catch {
                log("Unable to create file '\(dest.lastPathComponent)': \(error)")
                return (0, status)
            }
            status = 200
            ok = true
            return (data.count, 200)
        }

        try? fm.createDirectory(atPath: downloadDir, withIntermediateDirectories: true)
        if job.zeroDrive || job.bootType == .nonBootable { return .proceed }

        switch job.bootType {
        case .image:
            guard let r = job.imgReport else { return .error }
            // If the selected target doesn't include BIOS, skip file downloads for GRUB/Syslinux
            if job.targetType != .bios { return .proceed }

            if job.partitionStyle == .mbr && r.hasGrub2 != 0 && !r.grub2Version.isEmpty && r.grub2Version != EmbeddedBootVersions.grub2 {
                // We may have to download a different Grub2 version if we can find one
                let rel = grub2CorePath(r.grub2Version)
                if signed(rel) != nil {
                    log("Will reuse 'core.img' from '\(downloadDir)/grub-\(r.grub2Version)/' for Grub 2.x installation")
                } else {
                    let a = ui.notification(buttons: "yesNoCancel", icon: "warning", titleID: "MSG_115", titleArgs: [],
                                            textID: "MSG_116", textArgs: [r.grub2Version, EmbeddedBootVersions.grub2])
                    if a == "cancel" { return .cancel }
                    if a == "yes" {
                        // Loop through the grub2 version (which may have the ISO label appended), breaking it
                        // according to '.' or '-' until a match is found on the server
                        var len = 0
                        var last = ""
                        for url in grub2CandidateURLs(r.grub2Version) where len == 0 {
                            last = url
                            len = downloadSigned(url, to: rel, promptOnError: false).len
                        }
                        if len == 0 {
                            ui.printInfo("MSG_195", ["Grub2"])
                            log("\(last) was not found - will use embedded version")
                        } else {
                            ui.printInfo("MSG_193", [last])
                            if signed(rel) == nil { log("Failed to read 'core.img' data - will use embedded version") }
                        }
                    }
                }
            }

            if job.partitionStyle == .mbr && r.hasSyslinux {
                if r.slVersion >> 8 < 5 {
                    for i in 0..<oldC32Names.count where r.hasOldC32.count > i && r.hasOldC32[i] {
                        let rel = oldC32Path(i)
                        if signed(rel) != nil {
                            log("Will replace obsolete '\(oldC32Names[i])' from ISO with the one found in '\(downloadDir)/\(rel)'")
                        } else {
                            ui.printInfo("MSG_204", [oldC32Names[i]])
                            if ui.notification(buttons: "yesNo", icon: "warning", titleID: "MSG_083", titleArgs: [oldC32Names[i]],
                                               textID: "MSG_084", textArgs: [oldC32Names[i], oldC32Names[i]]) == "yes" {
                                if downloadSigned("\(filesURL)/\(rel)", to: rel, promptOnError: true).len == 0 {
                                    log("Could not download file - cancelling")
                                    return .downloadError
                                }
                            }
                        }
                    }
                } else if r.slVersion != EmbeddedBootVersions.syslinux[1] || r.slVersionExt != EmbeddedBootVersions.syslinuxExt[1] {
                    // Unlike what was the case for v4 and earlier, Syslinux v5+ versions are INCOMPATIBLE with one another!
                    let rels = ["sys", "bss"].map { ldlinuxPath(r, ext: $0) }
                    if signed(rels[0]) != nil && signed(rels[1]) != nil {
                        log("Will reuse 'ldlinux.sys' and 'ldlinux.bss' from '\(downloadDir)/syslinux-\(r.slVersionStr)\(r.slVersionExt)/' for Syslinux installation")
                    } else {
                        let a = ui.notification(buttons: "yesNo", icon: "warning", titleID: "MSG_115", titleArgs: [], textID: "MSG_114",
                                                textArgs: [r.slVersionStr, r.slVersionExt,
                                                           EmbeddedBootVersions.syslinuxStr[1], EmbeddedBootVersions.syslinuxExt[1]])
                        if a != "yes" { return .cancel }
                        for (k, ext) in ["sys", "bss"].enumerated() {
                            let hasExt = !r.slVersionExt.isEmpty
                            var (len, status) = downloadSigned("\(filesURL)/\(rels[k])", to: rels[k], promptOnError: !hasExt)
                            // DownloadStatus stays 404 when no request was answered at all (net.c:202)
                            if len == 0 && (status == 404 || status == 0) && hasExt {
                                // Couldn't locate the file on the server => try to download without the version extra
                                log("Extended version was not found, trying main version...")
                                let main = "syslinux-\(r.slVersionStr)/ldlinux.\(ext)"
                                (len, status) = downloadSigned("\(filesURL)/\(main)", to: main, promptOnError: false)
                                if len != 0 {
                                    // Duplicate the file (and signature) so that the user won't be prompted to download again
                                    for suffix in ["", ".sig"] {
                                        let dst = downloadDir + "/" + rels[k] + suffix
                                        try? fm.createDirectory(atPath: (dst as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                                        try? fm.removeItem(atPath: dst)
                                        try? fm.copyItem(atPath: downloadDir + "/" + main + suffix, toPath: dst)
                                    }
                                }
                            }
                            if len == 0 {
                                // If the version matches our embedded one, try to use that as a last ditch effort
                                if r.slVersion == EmbeddedBootVersions.syslinux[1] {
                                    log("Could not download the file - will try to use embedded \(r.slVersionStr) version instead")
                                } else {
                                    log("Could not download the file - cancelling")
                                    return .downloadError
                                }
                            }
                        }
                    }
                }
            }
        case .syslinuxV6:
            let rel = ldlinuxC32Path
            if signed(rel) != nil {
                log("Will reuse '\(downloadDir)/\(rel)' for Syslinux installation")
            } else {
                ui.printInfo("MSG_206", ["ldlinux.c32"])
                // MSG_104: "Syslinux v5.0 or later requires a '%s' file to be installed"
                let a = ui.notification(buttons: "yesNoCancel", icon: "warning", titleID: "MSG_103", titleArgs: ["ldlinux.c32"],
                                        textID: "MSG_104", textArgs: ["Syslinux v5.0", "ldlinux.c32", "Syslinux v5+", "ldlinux.c32"])
                if a == "cancel" { return .cancel }
                if a == "yes" && downloadSigned("\(filesURL)/\(rel)", to: rel, promptOnError: true).len == 0 { return .downloadError }
            }
        case .msdos:
            if sizeCheck && job.clusterSize >= 65536 {      // rufus.c:1991
                // MS-DOS cannot boot from a drive using a 64 kilobytes Cluster size
                _ = ui.notification(buttons: "ok", icon: "error", titleID: "MSG_111", titleArgs: [], textID: "MSG_110", textArgs: [])
                return .cancel
            }
            let path = downloadDir + "/" + diskcopyPath
            if fm.fileExists(atPath: path) {
                log("Will reuse '\(path)' for MS-DOS installation")
            } else {
                if ui.notification(buttons: "yesNo", icon: "warning", titleID: "MSG_115", titleArgs: [], textID: "MSG_337",
                                   textArgs: ["diskcopy.dll"]) != "yes" { return .cancel }
                let (st, body) = ui.download(diskcopyURL, userAgent: symbolServerUserAgent, progress: true)
                guard st == 200, let d = body, d.count == diskcopySize else { return .downloadError }
                do { try d.write(to: URL(fileURLWithPath: path)) } catch { return .downloadError }
            }
        case .grub4dos:
            let rel = grldrPath
            if signed(rel) != nil {
                log("Will reuse '\(downloadDir)/\(rel)' for Grub4DOS installation")
            } else {
                ui.printInfo("MSG_206", ["grldr"])
                let a = ui.notification(buttons: "yesNoCancel", icon: "warning", titleID: "MSG_103", titleArgs: ["grldr"],
                                        textID: "MSG_104", textArgs: ["Grub4DOS 0.4", "grldr", "Grub4DOS", "grldr"])
                if a == "cancel" { return .cancel }
                if a == "yes" && downloadSigned("\(filesURL)/\(rel)", to: rel, promptOnError: true).len == 0 { return .downloadError }
            }
        default:
            break
        }
        return .proceed
    }
}
