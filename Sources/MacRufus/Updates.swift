import AppKit
import RufusCore

// net.c CheckForUpdatesThread() / CheckForUpdates() / CheckForDBXUpdates() / DownloadToFileOrBufferEx() /
// DownloadSignedFile(), and stdlg.c SetUpdateCheck() / SetFidoCheck() / CheckForFidoThread() / DownloadNewVersion().
// Rufus runs the check in a thread that sleeps and blocks; here it is a main actor task that awaits instead.

extension AppController {
    /// RUFUS_URL "/" of the update check. Debug builds: MACRUFUS_DEBUG_UPDATE_URL=<base URL> (a test server).
    static var updateServerURL: String {
        #if DEBUG
        if let u = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_UPDATE_URL"], !u.isEmpty { return u.hasSuffix("/") ? u : u + "/" }
        #endif
        return RufusUpdateCheck.serverURL
    }

    /// The DBX URLs of dbx_info.h. Debug builds: MACRUFUS_DEBUG_DBX_URL=<base URL> replaces https://api.github.com/.
    static func dbxURL(_ url: String) -> String {
        #if DEBUG
        if let u = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_DBX_URL"], !u.isEmpty {
            return url.replacingOccurrences(of: "https://api.github.com/", with: u.hasSuffix("/") ? u : u + "/")
        }
        #endif
        return url
    }

    /// GetArchName(): the architecture the app runs as, as Rufus names it, for Fido's default.
    /// MacRufus deviation: Rufus gives Fido the native machine (IsWow64Process2), ARM64 for its x64 build emulated on
    /// ARM64; MacRufus gives the slice that runs, so x64 under Rosetta as on an Intel Mac.
    nonisolated static var platformArch: String {
        #if arch(arm64)
        return "ARM64"
        #else
        return "x64"
        #endif
    }

    /// is_x86_64: Rufus only offers betas to its main (x64) build. MacRufus deviation: the universal build plays that
    /// role.
    static var isMainBuild: Bool { MacRufusFlavour.running == .universal }

    /// A modal dialog of the update code, shown from the run loop as Rufus posts it to the main window (UM_NO_UPDATE,
    /// UM_NEW_VERSION…): a task on the main actor must not run a modal loop itself, as the main queue (and with it
    /// every main actor continuation, such as the download's progress) is not serviced inside it.
    /// Not in the event tracking mode: like a posted message, it waits for an open popup menu or WPF drop-down
    /// (TrackPopupMenu's loop) to end instead of opening inside it; the modal panel mode lets it open over another
    /// modal dialog (the new version dialog's download, Check Now of the update policy). An open combo box list is
    /// closed first, as a dialog that takes the activation closes it on Windows.
    func modal<T>(_ body: @escaping @MainActor () -> T) async -> T {
        await withCheckedContinuation { (k: CheckedContinuation<T, Never>) in
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated {
                    WinDropList.closeCurrent()
                    k.resume(returning: body())
                }
            }
        }
    }

    /// dialog_showing > 0
    var dialogShowing: Bool { NSApp.modalWindow != nil }

    /// lmprintf() of the en-US table (default_msg_table), for the log
    func englishMsg(_ id: Int, _ args: CArg...) -> String {
        CFormat.format(loc.english.messages[id] ?? loc.format(id) ?? "", args)
    }

    /// PrintInfoDebug(duration, msg): the info text for `duration` ms, and its English text in the log
    func printInfoDebug(_ ms: Int, _ id: Int) {
        printInfo(loc.msg(id), timeoutMs: ms)
        uprintf(englishMsg(id))
    }

    // MARK: SetUpdateCheck (stdlg.c:1793-1837)

    /// Initial update check setup: first-run update policy prompt, then SetFidoCheck().
    @discardableResult
    func setUpdateCheck() -> Bool {
        let K = RufusSettings.Key.self
        // Test if we can read and write settings. If not, forget it.
        let commcheck = Int64(AppController.tickCount64())
        settings.set(K.commCheck, commcheck)
        if settings.int64(K.commCheck) != commcheck { return false }
        // If the update interval is not set, this is the first time we run so prompt the user
        if settings.int32(K.updateInterval) == 0 {
            // MacRufus deviation: Rufus skips the prompt when its executable is named exactly "rufus.exe"; the app
            // bundle has a fixed name, so the prompt is always shown.
            var enableUpdates = false
            #if DEBUG
            if let a = DebugState.autoAnswer([.yesNo, .iconQuestion], loc.msg(4), loc.msg(5), self) { enableUpdates = a == WinID.yes.rawValue }
            else { enableUpdates = updatePrompt() }
            #else
            enableUpdates = updatePrompt()
            #endif
            if !enableUpdates {
                settings.set(K.updateInterval, Int32(-1))
                return false
            }
            // If the user hasn't set the interval in the dialog, set to default
            let i = settings.int32(K.updateInterval)
            if i == 0 || i == -1 { settings.set(K.updateInterval, Int32(86400)) }
        }
        setFidoCheck()
        return true
    }

    /// NotificationEx(MB_ICONQUESTION | MB_YESNO, …, more_info = IDD_UPDATE_POLICY, MSG_004, MSG_005)
    private func updatePrompt() -> Bool {
        let d = NotificationDialog(type: [.yesNo, .iconQuestion], title: loc.msg(4), text: loc.msg(5), loc: loc) { [weak self] in
            guard let self else { return }
            UpdatePolicyDialog(loc: self.loc, settings: self.settings, controller: self).runModal(parent: nil)
        }
        return d.runModal(parent: win.window) == WinID.yes.rawValue
    }

    // MARK: SetFidoCheck / CheckForFidoThread (stdlg.c:1690-1791)

    /// Detects if the ISO download (Fido) can be offered.
    ///
    /// Rufus requires PowerShell (Fido.ps1 is a PowerShell script), the update check to be enabled (or the AppStore
    /// version), and a reachable script URL from its server's `Fido.ver`. MacRufus deviation: Fido is ported natively
    /// (FidoDownload.swift), so there is no PowerShell to look for; the other two conditions are Rufus'.
    func setFidoCheck() {
        if settings.int32(RufusSettings.Key.updateInterval) <= 0 {
            if !fidoNoticeLogged { uprintf(Self.fidoDisabledNotice) }
            fidoNoticeLogged = true
            return
        }
        Task { @MainActor in await self.checkForFido() }
    }

    private static var fidoCheckActive = false
    static let fidoDisabledNotice =
        "Notice: The ISO download feature has been deactivated because 'Check for updates' is disabled in your settings."

    /// CheckForFidoThread(): the UEFI revocation lists from rufus.ie, then `z1` (FIDO_VERSION) of
    /// `<server>/Fido.ver` names the Fido release; when it is one of pbatard/Fido's and can be downloaded, SELECT
    /// becomes a split button with DOWNLOAD. The script itself is downloaded by the first ISO download of the session
    /// (fidoScriptData(), net.c DownloadISOThread()).
    func checkForFido() async {
        // Because a user may switch language before this thread has completed, we need to detect concurrency.
        if Self.fidoCheckActive { return }
        Self.fidoCheckActive = true
        defer { Self.fidoCheckActive = false }
        Self.fidoURL = nil
        SecureBootInfo.clearRemoteSbat()

        // Get the latest sbat_level.txt data while we're poking the network for Fido. The lists are Rufus' own
        // (RUFUS_URL), read without a signature as Rufus reads them.
        let base = SecureBootInfo.remoteListsURL + "/"
        let maxList = Int64(SecureBootInfo.remoteListMaxSize)
        var (n, d) = await downloadToFileOrBuffer(base + "sbat_level.txt", file: nil, progress: nil, maxBuffer: maxList)
        if n != 0 && n <= UInt64(maxList) {
            let i = SecureBootInfo.setRemoteSbatLevel(d)
            if i > 0 { uprintf("Found \(i) additional UEFI revocation filters from remote SBAT") }
        }
        // Get the active Secure Boot certificate thumbprints
        (n, d) = await downloadToFileOrBuffer(base + "sb_active.txt", file: nil, progress: nil, maxBuffer: maxList)
        if n != 0 && n <= UInt64(maxList) {
            let i = SecureBootInfo.setRemoteThumbprints(d, revoked: false)
            if i > 0 { uprintf("Found \(i) active Secure Boot certificate entries from remote") }
        }
        // Get the revoked Secure Boot certificate thumbprints
        (n, d) = await downloadToFileOrBuffer(base + "sb_revoked.txt", file: nil, progress: nil, maxBuffer: maxList)
        if n != 0 && n <= UInt64(maxList) {
            let i = SecureBootInfo.setRemoteThumbprints(d, revoked: true)
            if i > 0 { uprintf("Found \(i) revoked Secure Boot certificate entries from remote") }
        }

        let (len, loc) = await downloadToFileOrBuffer(Self.updateServerURL + "Fido.ver", file: nil, progress: nil, maxBuffer: 4 * 1024 - 1)
        if len == 0 || len >= 4 * 1024 { return }
        let url = RufusParser.getTokenDataBuffer(RufusFido.versionToken, 1, loc + Data([0]))
        guard let url, url.hasPrefix("https://github.com/pbatard/Fido") else {
            uprintf("WARNING: Download script URL \(url ?? "(null)") is invalid ✗")
            return
        }
        Self.fidoURL = url
        if await isDownloadable(url) {
            let c = AppController.shared ?? self
            // BS_SPLITBUTTON on IDC_SELECT
            c.win.selectButton.split = true
        }
    }

    /// IsDownloadable(): a 200 with a non-zero Content-Length (headers only).
    func isDownloadable(_ url: String) async -> Bool {
        guard let u = URL(string: url), await Net.isConnectedToInternet() else { return false }
        let r = await Net.request(u, headersOnly: true)
        if r.downgraded { uprintf("Refusing to follow a redirect from HTTPS to a non HTTPS URL"); return false }
        return r.status == 200 && r.expected > 0
    }

    // MARK: CheckForUpdates (net.c:830-845)

    /// Initiate a check for updates. If force is true, ignore the wait period.
    @discardableResult
    func checkForUpdates(force: Bool) -> Bool {
        Self.forceUpdateCheck = force
        if Self.updateCheckRunning { return false }
        Self.updateCheckRunning = true
        Task { @MainActor in await AppController.checkForUpdatesThread() }
        return true
    }

    /// CheckForUpdatesThread() (net.c:583-828). The controller is looked up at every step, as a language change
    /// replaces it while the check sleeps.
    static func checkForUpdatesThread() async {
        guard var c = AppController.shared else { updateCheckRunning = false; return }
        let K = RufusSettings.Key.self
        let channel = RufusUpdateCheck.channels
        let serverURL = updateServerURL
        let verbose = c.settings.int32(K.verboseUpdates)
        func refresh() { if let s = AppController.shared { c = s } }
        func vuprintf(_ s: String) { if verbose > 0 { c.uprintf(s) } }
        func vvuprintf(_ s: String) { if verbose > 1 { c.uprintf(s) } }
        var foundNewVersion = false
        var status = 0
        var localTime: Int64 = 0

        // Everything up to `goto out`
        func check() async {
            // Unless the update was forced, wait a while before performing the update check
            if !forceUpdateCheck {
                repeat {
                    var i = 0
                    while i < 30 && !forceUpdateCheck { try? await Task.sleep(nanoseconds: 500_000_000); i += 1 }
                    refresh()
                } while !forceUpdateCheck && (c.opInProgress || c.dialogShowing)
                if !forceUpdateCheck {
                    let interval = c.settings.int32(K.updateInterval)
                    let regTime = c.settings.int64(K.lastUpdate)
                    if interval == 0 { c.settings.set(K.updateInterval, Int32(RufusUpdateCheck.defaultInterval)) }
                    localTime = RufusUpdateCheck.fileTimeSeconds(Date())
                    switch RufusUpdateCheck.schedule(interval: interval, lastUpdate: regTime, now: localTime) {
                    case .disabled:
                        vuprintf("Check for updates disabled, as per settings.")
                        return
                    case .wait(let s):
                        vvuprintf("Local time: \(localTime)")
                        vuprintf("Next update check in \(s) seconds.")
                        return
                    case .check:
                        vvuprintf("Local time: \(localTime)")
                    }
                }
            }

            // Perform the DBX Update check
            c.printInfoDebug(3000, 352)
            await c.checkForDBXUpdates(verbose: verbose)
            refresh()

            c.printInfoDebug(3000, 243)
            status += 1    // 1

            // GetInternetSession(NULL, FALSE): fails when the system is offline
            guard await Net.isConnectedToInternet() else { return }
            status += 1    // 2
            var releasesOnly = true
            // BETAs are only made available when the application arch is x86_64
            if isMainBuild { releasesOnly = !c.settings.bool(K.includeBetas) }
            let maxChannel = releasesOnly ? 1 : channel.count - 1
            vuprintf("Using \(serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL) for the update check")
            let os = ProcessInfo.processInfo.operatingSystemVersion
            var k = 0
            while k < maxChannel && !foundNewVersion {
                defer { k += 1 }
                refresh()
                c.uprintf("Checking \(channel[k]) channel...")
                let names = RufusUpdateCheck.versionFileNames(channel: k, arch: MacRufusFlavour.running.rawValue, osMajor: os.majorVersion, osMinor: os.minorVersion)
                vuprintf("Base update check: \(names[0])")
                var dwStatus = 404
                var resp = Net.Response()
                var urlpath = names[0]
                for name in names {
                    vvuprintf("Trying \(name)")
                    guard let u = URL(string: serverURL + name) else { return }
                    let r = await Net.request(u, maxBuffer: 1024 * 1024 - 1, requireLength: true)
                    if r.downgraded { c.uprintf("Refusing to follow a redirect from HTTPS to a non HTTPS URL"); return }
                    dwStatus = r.status == 0 ? 404 : r.status
                    if dwStatus == 200 { resp = r; urlpath = name; break }
                }
                refresh()
                if dwStatus != 200 {
                    vuprintf("Could not find a \(channel[k]) version file on server \(serverURL)")
                    if releasesOnly || k + 1 >= channel.count { return }
                    continue
                }
                vuprintf("Found match for \(urlpath) on server \(serverURL)")

                // We also get a date from the web server, which we'll use to avoid out of sync check,
                // in case some set their clock way into the future and back.
                // If we can't get a date we can trust, don't bother...
                guard let serverTime = Net.serverTime(resp) else { return }
                vvuprintf("Server time: \(serverTime)")
                // Always store the server response time - the only clock we trust!
                c.settings.set(K.lastUpdate, serverTime)
                if !forceUpdateCheck && (localTime > serverTime + 600 || localTime < serverTime - 600) {
                    c.uprintf("IMPORTANT: Your local clock is more than 10 minutes in the \(localTime > serverTime + 600 ? "future" : "past"). "
                              + "Unless you fix this, Rufus may not be able to check for updates...")
                }
                // Version files are small, and must have a length
                guard resp.expected >= 0, resp.expected < 1024 * 1024, !resp.tooLarge,
                      resp.error == nil, Int64(resp.data.count) == resp.expected else { return }
                let buf = resp.data
                vuprintf("Successfully downloaded version file (\(buf.count) bytes)")

                // Now download the signature file. MacRufus deviation: Rufus builds "%s/%s.sig" from a server URL that
                // ends with '/', which gives "//"; GitHub's raw server does not accept that, so there is a single '/'.
                let (sigLen, sig) = await c.downloadToFileOrBuffer(serverURL + urlpath + ".sig", file: nil, progress: nil,
                                                                   maxBuffer: Int64(RufusUpdateCheck.signatureSize))
                refresh()
                if sigLen != UInt64(RufusUpdateCheck.signatureSize) || !RufusUpdateCheck.isValidSignature(buf, signature: sig) {
                    c.uprintf("FATAL: Version signature is invalid ✗")
                    return
                }
                vuprintf("Version signature is valid ✓")

                status += 1
                RufusUpdateCheck.parseUpdate(buf, into: &update, arch: MacRufusFlavour.running.rawValue)

                let u = update
                vuprintf("UPDATE DATA:")
                vuprintf("  version: \(MacRufusVersion.display(u.version)) (\(channel[k]))")
                vuprintf("  platform_min: \(u.platformMin[0]).\(u.platformMin[1])")
                vuprintf("  url: \(u.downloadURL ?? "(null)")")

                foundNewVersion = RufusUpdateCheck.isNewVersion(u, current: MacRufusVersion.parts.map { UInt16(truncatingIfNeeded: $0) },
                                                                forceUpdate: forceUpdate, osMajor: os.majorVersion, osMinor: os.minorVersion)
                c.uprintf("N\(foundNewVersion ? "" : "o n")ew \(channel[k]) version found\(foundNewVersion ? "!" : ".")")
            }
        }
        await check()

        // out:
        refresh()
        switch status {
        case 1: c.printInfoDebug(3000, 244)
        case 2: c.printInfoDebug(3000, 245)
        case 3, 4: c.printInfo(c.loc.msg(foundNewVersion ? 246 : 247), timeoutMs: 3000)
        default: break
        }
        // Start the new download after cleanup
        if foundNewVersion {
            // User may have started an operation while we were checking
            while !forceUpdateCheck && (c.opInProgress || c.dialogShowing) {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                refresh()
            }
            let n = c
            await c.modal { n.downloadNewVersion() }
        } else if forceUpdateCheck {
            // UM_NO_UPDATE
            let n = c
            _ = await c.modal { n.notify([.close, .iconInfo], n.loc.msg(243), n.loc.msg(247)) }
            // "Need to manually set focus back to "Check Now" for tabbing to work" (rufus.c:3089)
            DialogKeys.all.first { $0.has("IDC_CHECK_NOW") }?.focus("IDC_CHECK_NOW")
        }
        forceUpdateCheck = false
        updateCheckRunning = false
    }

    // MARK: CheckForDBXUpdates (net.c:507-580)

    func checkForDBXUpdates(verbose: Int32) async {
        var alreadyPrompted = false
        for (i, entry) in RufusDBX.info.enumerated() {
            // Get the epoch of the last commit
            guard let timestampURL = RufusDBX.timestampURL(Self.dbxURL(entry.url)) else { continue }
            if verbose > 0 { uprintf("Querying \(timestampURL) for DBX update timestamp") }
            let (size, buf) = await downloadToFileOrBuffer(timestampURL, file: nil, progress: nil, maxBuffer: 1024 * 1024)
            if size == 0 { continue }
            guard let timestamp = RufusDBX.commitTimestamp(buf) else { continue }
            if verbose > 0 { uprintf("DBX update timestamp is \(timestamp)") }
            let regName = RufusDBX.settingName(arch: i + 1)
            // Check if we have an external DBX that is newer than embedded/last downloaded
            if timestamp <= entry.timestamp { continue }
            let path = downloadDir + "/" + RufusDBX.fileName(arch: i + 1)
            if FileManager.default.fileExists(atPath: path) && timestamp <= UInt64(bitPattern: settings.int64(regName)) { continue }
            if !alreadyPrompted {
                let r = await modal { self.notify([.yesNo, .iconWarning], self.loc.msg(353), self.loc.msg(354)) }
                alreadyPrompted = true
                if r != WinID.yes.rawValue { break }
                try? FileManager.default.createDirectory(atPath: downloadDir, withIntermediateDirectories: true)
            }
            if await downloadToFileOrBuffer(Self.dbxURL(entry.url), file: path, progress: nil).size != 0 {
                settings.set(regName, Int64(bitPattern: timestamp))
                uprintf("Saved \(Self.dbxURL(entry.url)) as '\(RufusDBX.fileName(arch: i + 1))'")
            } else {
                uprintf("WARNING: Failed to download \(Self.dbxURL(entry.url))")
            }
        }
    }

    /// UseLocalDbx() for the image scan: the downloaded dbx_<arch>.bin when it is newer than the embedded DBX.
    func installLocalDbxHook() {
        let s = settings, dir = downloadDir
        SecureBootInfo.localDbx = { arch in
            guard RufusDBX.useLocal(arch: arch, storedTimestamp: s.int64(RufusDBX.settingName(arch: arch))) else { return nil }
            return dir + "/" + RufusDBX.fileName(arch: arch)
        }
    }

    // MARK: DownloadToFileOrBufferEx (net.c:186-380)

    /// The hProgressDialog of a download: the main dialog, or a dialog with its own IDC_PROGRESS.
    enum ProgressTarget: Sendable { case main, dialog(NewVersionDialog) }

    /// Download a file or fill a buffer from an URL. Returns the size, 0 on error (the reason is in DownloadStatus
    /// and the log). With a progress target, the progress, the info/status texts and the log lines of Rufus.
    /// MacRufus deviation: a buffer larger than `maxBuffer` (what the caller accepts; Rufus checks the size after
    /// the download) is refused from its Content-Length, before the body is read.
    func downloadToFileOrBuffer(_ url: String, file: String?, progress target: ProgressTarget?,
                                maxBuffer: Int64 = Int64.max) async -> (size: UInt64, data: Data) {
        let shortName = ((file ?? url) as NSString).lastPathComponent
        downloadBegin(url, shortName: shortName, target: target)
        let fm = FileManager.default
        // If an old file with the same name exists, rename it so we can restore it in case of failure
        var bak: String?
        if let f = file, fm.fileExists(atPath: f) {
            bak = f + ".bak"
            try? fm.removeItem(atPath: bak!)
            try? fm.moveItem(atPath: f, toPath: bak!)
        }
        var ok = false
        var handle: FileHandle?
        defer {
            try? handle?.synchronize()
            try? handle?.close()
            if !ok {
                if let f = file { try? fm.removeItem(atPath: f) }
                if let b = bak, let f = file { try? fm.moveItem(atPath: b, toPath: f) }
            } else if let b = bak {
                try? fm.removeItem(atPath: b)
            }
        }
        guard let u = URL(string: url), u.host != nil else {
            uprintf("Unable to decode URL: \(url)")
            return (0, Data())
        }
        guard await Net.isConnectedToInternet() else {
            uprintf("Could not open Internet session: The Internet connection has been lost.")
            return (0, Data())
        }
        if let f = file {
            guard fm.createFile(atPath: f, contents: nil), let h = FileHandle(forWritingAtPath: f) else {
                uprintf("Unable to create file '\(shortName)': \(String(cString: strerror(errno)))")
                return (0, Data())
            }
            handle = h
        }
        let announced = Flag()
        var onResponse: (@Sendable (Int, Int64) -> Void)?
        var onProgress: (@Sendable (UInt64, Int64) -> Void)?
        if let t = target {
            onResponse = { status, length in
                guard status == 200, length >= 0, announced.take() else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { AppController.shared?.announceDownloadLength(url, length) } }
            }
            onProgress = { received, total in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { AppController.shared?.downloadProgress(t, received: received, total: total) }
                }
            }
        }
        let cancelled: @Sendable () -> Bool = { AppController.downloadCancel }
        let r = await Net.request(u, headers: Self.downloadHeaders(url), file: handle, maxBuffer: maxBuffer, requireLength: true,
                                  onResponse: onResponse, progress: onProgress, cancelled: cancelled)
        guard downloadComplete(r, url: url, shortName: shortName, toFile: file != nil) else { return (0, Data()) }
        ok = true
        downloadEnd(r, shortName: shortName, target: target)
        return (r.received, r.data)
    }

    /// The start of DownloadToFileOrBufferEx(): DownloadStatus/ErrorStatus reset, progress init, MSG_085.
    func downloadBegin(_ url: String, shortName: String, target: ProgressTarget?) {
        Self.downloadErrorStatus = 0
        Self.downloadStatus = 404
        Self.downloadCancel = false
        if let t = target { progressInit(t) }
        if target != nil {
            printInfo(loc.msg(85, .s(shortName)), timeoutMs: 5000)
            uprintf("Downloading \(url)")
        }
    }

    /// If we are querying the GitHub API, we need to enable raw content
    static func downloadHeaders(_ url: String) -> [String: String] {
        url.contains("api.github.com") ? ["Accept": "application/vnd.github.v3.raw"] : [:]
    }

    /// HTTP_QUERY_CONTENT_LENGTH known: "File length" and MSG_085 with the size.
    func announceDownloadLength(_ url: String, _ length: Int64) {
        let short = Net.shortName(url)
        let size = ui.sizeToHumanReadable(UInt64(length), fakeUnits: false)
        uprintf("File length: \(size)")
        printStatus(loc.msg(85, .s(loc.rtl ? "(\(size)) \(short)" : "\(short) (\(size))")), timeoutMs: 5000)
    }

    /// The checks of DownloadToFileOrBufferEx() on a finished request: logs the failure and sets DownloadStatus and
    /// ErrorStatus. True when the whole body was received.
    func downloadComplete(_ r: Net.Response, url: String, shortName: String, toFile: Bool) -> Bool {
        if r.downgraded {
            uprintf("Refusing to follow a redirect from HTTPS to a non HTTPS URL")
            return false
        }
        if r.status != 200 {
            Self.downloadStatus = r.status == 0 ? 404 : r.status
            if r.status == 0 {
                uprintf("Could not open URL \(url): \(r.error ?? "unknown error")")
            } else {
                uprintf("\(r.status == 404 ? "File not found" : "Unable to access file") '\(url)': \(r.status)")
            }
            return false
        }
        Self.downloadStatus = r.status
        if r.expected < 0 {
            uprintf("Unable to retrieve file length: The requested header was not found.")
            return false
        }
        if r.cancelled {
            Self.downloadErrorStatus = RufusError.rufus(RufusError.cancelled)
            return false
        }
        // Larger than the caller accepts: Rufus' callers drop such a buffer without a message
        if r.overLimit { return false }
        if r.tooLarge {
            uprintf("Received more data than the expected \(r.expected) bytes - Aborting")
            return false
        }
        if let e = r.error, r.received != UInt64(r.expected) {
            if toFile { uprintf("Error writing file '\(shortName)': \(e)") }
        }
        if r.received != UInt64(r.expected) {
            uprintf("Could not download complete file - read: \(r.received) bytes, expected: \(r.expected) bytes")
            Self.downloadErrorStatus = RufusError.rufus(RufusError.writeFault)
            return false
        }
        Self.downloadStatus = 200
        return true
    }

    /// The end of a successful DownloadToFileOrBufferEx(): the full bar and the log line.
    func downloadEnd(_ r: Net.Response, shortName: String, target: ProgressTarget?) {
        guard let t = target else { return }
        downloadProgress(t, received: r.received, total: r.expected, force: true)
        uprintf("Successfully downloaded '\(shortName)'")
    }

    /// UpdateProgressWithInfoInit(hProgressDialog, FALSE)
    private func progressInit(_ t: ProgressTarget) {
        pinfo.initialize(now: Self.tickCount64(), total: 0, noAltMode: false)
        lastInfoKey = "MSG_241"
        switch t {
        case .main:
            win.progress.state = .normal
            win.progress.setMarquee(false)
            win.progress.value = 0
        case .dialog(let d):
            d.progress.state = .normal
            d.progress.value = 0
            d.progressInit()
        }
    }

    /// UpdateProgressWithInfo(OP_NOOP, MSG_241, size, total): the bar of the progress dialog, the info text of the
    /// main dialog.
    func downloadProgress(_ t: ProgressTarget, received: UInt64, total: Int64, force: Bool = false) {
        let now = Self.tickCount64()
        lastInfoID = "MSG_241"; lastInfoMsg = nil
        let o = pinfo.update(now: now, processed: received, total: UInt64(max(total, 0)), mode: textMode, hasMessage: true, force: force,
                             sizeString: { [loc] in loc.sizeToHumanReadable($0, copyToLog: false, fakeUnits: false) })
        if o.refreshBar {
            switch t {
            case .main: win.progress.value = o.percent * Double(maxProgress) / 100; updateDock()
            case .dialog(let d): d.progress.value = o.percent * Double(maxProgress) / 100
            }
        }
        if let text = o.text { win.progress.text = progressText(text) }
    }

    /// DownloadSignedFile(url, file, hProgressDialog, bPromptOnError, bSaveSig = FALSE): downloads `url` and its
    /// signature, checks the signature with MacRufus' key and only then writes `file`. Returns the size (0 on
    /// error) and the signature. MacRufus deviation: the signature is the update server's `<file name>.sig`
    /// (RufusUpdateCheck.downloadSignatureURL), not `url.sig`, which keeps the release page to the three downloads.
    func downloadSignedFile(_ url: String, to file: String, dialog: NewVersionDialog?, promptOnError: Bool) async -> (size: UInt64, sig: Data) {
        var ret: UInt64 = 0
        var sigData = Data()
        func out() async -> (UInt64, Data) {
            dialog?.progressExit(ret != 0)
            if promptOnError && Self.downloadStatus != 200 {
                printInfo(loc.msg(242))
                let text = RufusError.isError(Self.downloadErrorStatus) ? loc.strError(Self.downloadErrorStatus)
                    : "\(Net.shortName(url)): HTTP \(Self.downloadStatus)"
                _ = await modal { self.notify([.ok, .iconError], self.loc.msg(44), text) }
            }
            return (ret, sigData)
        }
        let (bufLen, buf) = await downloadToFileOrBuffer(url, file: nil, progress: dialog.map { .dialog($0) })
        if bufLen == 0 { return await out() }
        var (sigLen, sig) = (UInt64(0), Data())
        if let sigURL = RufusUpdateCheck.downloadSignatureURL(url, server: Self.updateServerURL) {
            (sigLen, sig) = await downloadToFileOrBuffer(sigURL, file: nil, progress: nil, maxBuffer: Int64(RufusUpdateCheck.signatureSize))
        }
        if sigLen != UInt64(RufusUpdateCheck.signatureSize) || !RufusUpdateCheck.isValidSignature(buf, signature: sig) {
            uprintf("FATAL: Download signature is invalid ✗")
            Self.downloadStatus = 403    // Forbidden
            Self.downloadErrorStatus = RufusError.app(RufusError.badSignature)
            dialog?.progress.state = .error
            return await out()
        }
        uprintf("Download signature is valid ✓")
        sigData = sig
        Self.downloadStatus = 206    // Partial content
        do {
            try buf.write(to: URL(fileURLWithPath: file))
        } catch {
            uprintf("Unable to create file '\((file as NSString).lastPathComponent)': \(error.localizedDescription)")
            return await out()
        }
        ret = UInt64(buf.count)
        Self.downloadStatus = 200    // Full content
        return await out()
    }

    // MARK: DownloadNewVersion (stdlg.c:2067-2070)

    func downloadNewVersion() {
        NewVersionDialog(update: Self.update, controller: self).runModal(parent: win.window)
    }
}
