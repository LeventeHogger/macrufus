import AppKit
import UniformTypeIdentifiers
import RufusCore

/// IDC_WEBSITE: a centred, underlined static in COLOR_HOTLIGHT (SetHyperLinkFont, WM_CTLCOLORSTATIC) with a hand
/// cursor (update_subclass_callback); SS_NOTIFY makes a click a command.
final class WinHyperlink: NSView {
    var text = ""
    var onClick: (() -> Void)?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let f = Win.dialogFont
        let m = WinFontMetrics.of(f)
        let color = Win.rgb(Theme.dark ? 0x3399FF : 0x0066CC)
        let w = min(WinText.renderedWidth(text, f, available: bounds.width), bounds.width)
        let x = floor((bounds.width - w) / 2)
        WinText.drawLine(text, f, in: bounds, align: .center, color: color, noPrefix: true)
        color.setFill()
        NSRect(x: x, y: CGFloat(m.ascent) + 1, width: w, height: 1).fill()
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func mouseUp(with e: NSEvent) {
        if bounds.contains(convert(e.locationInWindow, from: nil)) { onClick?() }
    }
}

extension AppController {
    /// FileDialog(TRUE, app_dir, &ext, …) of a download: a save panel named after the URL. MacRufus deviation: it
    /// opens in Downloads, as the folder of an app bundle is no place for downloads on macOS. Debug builds:
    /// MACRUFUS_DEBUG_SAVEDIR=<dir> saves there without asking.
    static func savePath(_ name: String, message: String?) -> String? {
        #if DEBUG
        if let d = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_SAVEDIR"], !d.isEmpty { return (d as NSString).appendingPathComponent(name) }
        #endif
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        if let message { p.message = message }
        p.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) { p.allowedContentTypes = [type] }
        guard p.runModal() == .OK, let u = p.url else { return nil }
        return u.path
    }
}

/// IDD_NEW_VERSION (stdlg.c:1916-2065): the new version notification, its release notes and the download, which
/// doubles as abort and launch.
@MainActor
final class NewVersionDialog: RufusDialog {
    let update: RufusUpdate
    unowned let c: AppController
    let progress = RufusProgressBar()
    let download: WinButton
    let close: WinButton
    /// download_status: 0 = download, 1 = downloading (abort), 2 = downloaded (launch)
    var downloadStatus = 0
    var filepath: String?
    /// The exit code of the download thread: the size of the verified download, and its signature
    var downloaded: UInt64?
    var signature = Data()

    init(update: RufusUpdate, controller: AppController) {
        self.update = update
        c = controller
        let loc = controller.loc
        let t = { (id: String) in loc.control("IDD_NEW_VERSION", id) ?? id }
        download = WinButton(t("IDC_DOWNLOAD"), target: nil, action: nil)
        close = WinButton(t("IDCANCEL"), target: nil, action: nil)
        super.init(title: t("IDD_NEW_VERSION").replacingOccurrences(of: "Rufus", with: "MacRufus"), layout: RufusDialogLayout.newVersion(),
                   closable: true, rtl: loc.rtl)
        // MacRufus versions are major.minor.patch, not Rufus' major.minor (Build n)
        place(label(loc.versionMsg(18, version: MacRufusVersion.string), rtl: rtl), "IDC_YOUR_VERSION")
        place(label(loc.versionMsg(19, version: update.version.map(String.init).joined(separator: ".")), rtl: rtl),
              "IDC_LATEST_VERSION")
        place(label(t("IDS_NEW_VERSION_AVAIL_TXT"), rtl: rtl), "IDS_NEW_VERSION_AVAIL_TXT")
        let link = WinHyperlink()
        link.text = t("IDC_WEBSITE")
        link.onClick = { if let u = URL(string: RufusUpdateCheck.websiteURL) { NSWorkspace.shared.open(u) } }
        place(link, "IDC_WEBSITE")
        let g1 = WinGroupBox(); g1.title = t("IDS_NEW_VERSION_NOTES_GRP"); g1.rtl = rtl
        place(g1, "IDS_NEW_VERSION_NOTES_GRP")
        // EM_SETTEXTEX of the release notes RTF, with EM_AUTOURLDETECT
        let notes = NSMutableAttributedString()
        if let n = update.releaseNotes, let a = NSAttributedString(rtf: Data(n.utf8), documentAttributes: nil) {
            notes.append(Self.windowsScale(a))
        } else if let n = update.releaseNotes {
            notes.append(NSAttributedString(string: n, attributes: [.font: WinText.base(Win.dialogFont)]))
        }
        AboutDialog.autoURLDetect(notes)
        let original = NSAttributedString(attributedString: notes)
        if Theme.dark { notes.addAttribute(.foregroundColor, value: Win.text, range: NSRange(location: 0, length: notes.length)) }
        let (sv, _) = textBox(notes, background: { Theme.dark ? Theme.color(.control) : .white }, text: .richText(original: original),
                              edge: .staticEdge, rtl: rtl)
        place(sv, "IDC_RELEASE_NOTES")
        let g2 = WinGroupBox(); g2.title = t("IDS_NEW_VERSION_DOWNLOAD_GRP"); g2.rtl = rtl
        place(g2, "IDS_NEW_VERSION_DOWNLOAD_GRP")
        let url = WinEdit(update.downloadURL ?? "")
        url.readOnly = true; url.isEditable = false; url.isSelectable = true
        place(url, "IDC_DOWNLOAD_URL")
        place(progress, "IDC_PROGRESS")
        download.target = self; download.action = #selector(downloadPressed(_:))
        download.isDefault = true
        download.isEnabled = update.downloadURL != nil
        place(download, "IDC_DOWNLOAD")
        close.target = self; close.action = #selector(closePressed(_:))
        place(close, "IDCANCEL")
        // WM_INITDIALOG returns FALSE: activation focuses the first tab stop, Close
        installKeys(DialogTemplates.newVersion, defaultID: "IDC_DOWNLOAD", cancel: { [unowned self] in self.closePressed(nil) })
            .focusFirst(select: false)
        #if DEBUG
        // MACRUFUS_DEBUG_AUTOCONFIRM=1: press Download, then Launch once the download is verified, each after
        // MACRUFUS_DEBUG_UPDATE_STEP seconds (1); MACRUFUS_DEBUG_CANCELAFTER=<s>: press Abort that long into the download
        if DebugState.autoconfirm {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.debugStep) { [weak self] in
                guard let self else { return }
                self.downloadPressed(nil)
                if let t = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_CANCELAFTER"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                        guard let self, self.downloadStatus == 1 else { return }
                        self.c.uprintf("[debug] Abort pressed during the download")
                        self.downloadPressed(nil)
                    }
                }
            }
        }
        #endif
    }

    #if DEBUG
    static var debugStep: Double { ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_UPDATE_STEP"].flatMap(Double.init) ?? 1 }
    #endif

    /// RichEdit measures the RTF in points at 96 DPI, where MacRufus' dialogs draw one Windows pixel per point:
    /// font sizes, indents, tabs and spacing grow by 96/72, and Segoe UI is used when it is installed.
    static func windowsScale(_ a: NSAttributedString) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: a)
        let k: CGFloat = 96.0 / 72.0
        let all = NSRange(location: 0, length: m.length)
        m.enumerateAttribute(.font, in: all) { v, r, _ in
            guard let f = v as? NSFont else { return }
            let bold = f.fontDescriptor.symbolicTraits.contains(.bold)
            let size = f.pointSize * k
            let face = NSFont(name: bold ? "SegoeUI-Bold" : "SegoeUI", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
            m.addAttribute(.font, value: face, range: r)
        }
        m.enumerateAttribute(.paragraphStyle, in: all) { v, r, _ in
            guard let p = (v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
            p.firstLineHeadIndent *= k; p.headIndent *= k
            p.paragraphSpacing *= k; p.paragraphSpacingBefore *= k
            p.tabStops = p.tabStops.map { NSTextTab(textAlignment: $0.alignment, location: $0.location * k, options: $0.options) }
            p.defaultTabInterval *= k
            m.addAttribute(.paragraphStyle, value: p, range: r)
        }
        return m
    }

    // MARK: WM_COMMAND

    @objc func closePressed(_ s: Any?) {
        guard downloadStatus != 1 else { return }
        filepath = nil
        finish(WinID.cancel.rawValue)
    }
    override func windowShouldClose(_ sender: NSWindow) -> Bool { closePressed(nil); return false }

    @objc func downloadPressed(_ s: Any?) {
        switch downloadStatus {
        case 1:    // Abort
            AppController.downloadErrorStatus = RufusError.rufus(RufusError.cancelled)
            AppController.downloadCancel = true
            downloadStatus = 0
        case 2:    // Launch newer version and close this one
            launch()
        default:   // Download
            guard let url = update.downloadURL else { c.uprintf("Could not get download URL"); return }
            let name = Net.shortName(url)
            guard let path = AppController.savePath(name, message: nil) else { c.uprintf("Could not get save path"); return }
            filepath = path
            DialogKeys.of(panel)?.focus("IDC_DOWNLOAD")
            Task { @MainActor in
                let (size, sig) = await c.downloadSignedFile(url, to: path, dialog: self, promptOnError: true)
                downloaded = size
                signature = sig
                #if DEBUG
                if DebugState.autoconfirm && size != 0 {
                    try? await Task.sleep(nanoseconds: UInt64(Self.debugStep * 1e9))
                    downloadPressed(nil)
                }
                #endif
            }
        }
    }

    /// Launch: the countdown, the signature check, then the new version starts and this one closes.
    ///
    /// MacRufus deviation: Rufus checks the Authenticode signature of the new executable (ValidateSignature) and runs
    /// it with `-w 150`. The DMG has no such signature, so its download signature (checked before it was written) is
    /// checked again on the file; the app in it then replaces this one in place (MacRufusSelfUpdate.install) and is
    /// started as a new instance (MacRufus has no single-instance mutex to wait for, hence no `-w`). Where the app
    /// cannot be replaced (no write permission, App Translocation, a read-only volume such as the DMG itself), the
    /// DMG is opened in Finder for the user to copy the new version, as the log and the status bar say.
    func launch() {
        guard let size = downloaded, size != 0, let path = filepath else {
            downloaded = nil
            download.isEnabled = false
            return
        }
        downloaded = nil
        download.isEnabled = false
        // Add a 1.5 sec delay, with countdown, on account of antivirus scanners
        Task { @MainActor in
            for n in ["3", "2", "1"] {
                download.title = n; download.needsDisplay = true
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            download.title = c.loc.msg(142); download.needsDisplay = true
            guard let data = FileManager.default.contents(atPath: path), RufusUpdateCheck.isValidSignature(data, signature: signature) else {
                c.uprintf("FATAL: Signature of '\(path)' is invalid ✗")
                // Unconditionally delete the download
                try? FileManager.default.removeItem(atPath: path)
                return
            }
            c.uprintf("Signature of '\(path)' is valid ✓")
            // The app where it is now (it may have been moved since it started); one that was replaced or deleted
            // meanwhile is left alone: the files there are not this app's
            if case .failure(let problem) = AppLocation.resolve(HelperRunner.helperName) {
                c.printInfo(c.loc.msg(214))
                c.uprintf("Failed to launch new application: \(problem)")
                return
            }
            let bundle = Self.currentBundle
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            let current = MacRufusVersion.parts.map { UInt16(truncatingIfNeeded: $0) }
            let force = AppController.forceUpdate
            let log: @Sendable (String) -> Void = { s in
                DispatchQueue.main.async { MainActor.assumeIsolated { AppController.shared?.uprintf(s) } }
            }
            // hdiutil, codesign and the copy block: off the main thread. The verified bytes are what gets attached.
            // Rufus' dialog does not respond until it has launched the new version: no Close meanwhile.
            downloadStatus = 1
            close.isEnabled = false
            let result = await Task.detached { () -> MacRufusSelfUpdate.Failure? in
                do throws(MacRufusSelfUpdate.Failure) {
                    try MacRufusSelfUpdate.install(dmg: data, name: (path as NSString).lastPathComponent, bundle: bundle,
                                                   bundleID: bundleID, current: current, forceUpdate: force, log: log)
                    return nil
                } catch {
                    return error
                }
            }.value
            // After the log lines of the install
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { k.resume() } }
            downloadStatus = 2
            close.isEnabled = true
            switch result {
            case .cannotReplace(let why)?:
                openInFinder(path, why)
            case .invalid(let why)?:
                c.printInfo(c.loc.msg(214))
                c.uprintf("Failed to launch new application: \(why)")
            case nil:
                start(bundle)
            }
        }
    }

    /// CreateProcessU(filepath, "rufus -w 150") on the installed bundle, then IDCLOSE and WM_CLOSE of the main dialog
    private func start(_ bundle: URL) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = ["-w", "150"]                 // waits for this instance to quit (InstanceLock)
        #if DEBUG
        // Test runs: the new instance gets the same debug hooks and scratch home (docs/TESTING.md)
        cfg.environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("MACRUFUS_") || $0.key == "CFFIXED_USER_HOME" }
        #endif
        NSWorkspace.shared.openApplication(at: bundle, configuration: cfg) { app, error in
            let pid = app?.processIdentifier
            let message = error?.localizedDescription ?? "unknown error"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let pid {
                        self.c.printInfo(self.c.loc.msg(213))
                        self.c.uprintf("Started '\(bundle.path)' (pid \(pid))")
                        self.closePressed(nil)
                        self.c.quit()
                    } else {
                        self.c.printInfo(self.c.loc.msg(214))
                        self.c.uprintf("Failed to launch new application: \(message)")
                    }
                }
            }
        }
    }

    /// The running app's bundle where it is now (Bundle.main keeps the path of the launch)
    static var currentBundle: URL { AppLocation.bundleURL ?? Bundle.main.bundleURL }

    /// The fallback: the DMG in Finder, for the user to copy the new version once this one has quit
    private func openInFinder(_ path: String, _ why: String) {
        c.uprintf("Cannot replace '\(Self.currentBundle.path)' in place: \(why)")
        if NSWorkspace.shared.open(URL(fileURLWithPath: path)) {
            c.uprintf("Opened '\(path)' in Finder: quit MacRufus, then copy the new version from it")
            // The info text too: the device refresh of the image being mounted replaces the status text
            c.printInfo(c.loc.extra("update_manual"))
            c.printStatus(c.loc.extra("update_manual"))
            closePressed(nil)
        } else {
            c.printInfo(c.loc.msg(214))
            c.uprintf("Failed to launch new application: could not open '\(path)'")
        }
    }

    // MARK: UM_PROGRESS_INIT / UM_PROGRESS_EXIT

    func progressInit() {
        close.isEnabled = false
        download.title = c.loc.msg(38); download.needsDisplay = true
        AppController.downloadErrorStatus = 0
        downloadStatus = 1
    }

    func progressExit(_ success: Bool) {
        close.isEnabled = true
        if success {
            download.title = c.loc.msg(39)
            downloadStatus = 2
        } else {
            download.title = c.loc.msg(40)
            // Disable the download button if we found an invalid signature
            download.isEnabled = AppController.downloadErrorStatus != RufusError.app(RufusError.badSignature)
            downloadStatus = 0
        }
        download.needsDisplay = true
    }
}
