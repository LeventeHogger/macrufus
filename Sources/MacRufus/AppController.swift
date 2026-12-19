import AppKit
import UniformTypeIdentifiers
import RufusCore

/// The rufus.c main dialog procedure: state, handlers, devices, image scanning, cheat keys, status bar and log.
@MainActor
final class AppController: NSObject, NSTextFieldDelegate {
    static var shared: AppController?
    /// The command line (rufus.c getopt_long), parsed once at launch (main.swift)
    static var commandLine = RufusCommandLine()

    let settings = AppController.appSettings()

    /// The settings: the defaults domain, or the rufus.ini of a portable MacRufus (rufus.c:3648-3669)
    nonisolated static func appSettings() -> RufusSettings {
        #if DEBUG
        let debugHooks = true
        #else
        let debugHooks = false
        #endif
        let test = RufusSettings.forApp(debugHooks: debugHooks).isVolatile
        let main = Bundle.main
        let app = main.bundleURL.pathExtension == "app" ? main.bundleURL : (main.executableURL ?? main.bundleURL)
        let s = RufusSettings.forApp(debugHooks: debugHooks, iniFile: RufusSettings.portableIniFile(appURL: app, create: !test))
        s.log = { m in Task { @MainActor in AppController.shared?.uprintf(m) } }
        return s
    }

    /// app_data_dir\FILES_DIR: "~/Library/Application Support/MacRufus", or in portable mode a "MacRufus" folder
    /// next to the app and its rufus.ini (rufus.c:3666-3667)
    var appDataDir: URL {
        if let ini = settings.iniFile { return URL(fileURLWithPath: ini).deletingLastPathComponent().appendingPathComponent("MacRufus") }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MacRufus")
    }
    let file: LocFile
    var loc: Localization
    /// SetFidoCheck()'s "deactivated" notice was logged (from the startup buffer or later)
    var fidoNoticeLogged = false
    var ui: RufusUI
    var win: MainWindow!
    var logWin: LogWindow!
    var devices: [RufusDrive] = []
    var devOpts = DeviceListOptions()
    var scanOpts = ScanOptions()
    #if DEBUG
    /// MACRUFUS_ALLOW_VIRTUAL=1 (debug builds): a disk image target is written by the helper without root
    let virtualWithoutRoot = ProcessInfo.processInfo.environment["MACRUFUS_ALLOW_VIRTUAL"] == "1"
    #else
    let virtualWithoutRoot = false
    #endif
    var monitor: DeviceMonitor?
    var keyMonitor: Any?

    // Cheat modes (rufus.c globals)
    var detectFakes = true, useRufusMBR = true, preserveTimestamps = false, enableNTFSCompression = false
    var userDeletedRufusDir = false              // user_deleted_rufus_dir
    var enableFileIndexing = false, expertMode = false, extraHashes = false, sizeCheck = true, persistentLog = false
    var usbDebug = false, lockDrive = true, enableVMDK = false, threadPriority: Int32 = RufusSettings.threadPriorityAboveNormal
    var zeroDrive = false, fastZeroing = false
    var previousEnableHDDs = false              // previous_enable_HDDs (rufus.c:3363), for Ctrl-Alt-F
    var dontDisplayImageName = false            // dont_display_image_name: Alt-I's rescan of the same image

    // Busy state
    enum Busy { case none, scan, precheck, format, save, hash, download, toggle }
    var busy: Busy = .none { didSet { updatePowerActivity() } }
    /// ProcessInfo activity while a format, save or hash runs (PowerActivity.swift)
    var powerActivity: NSObjectProtocol?
    var cancelRequested = false
    /// What macOS' privacy protection refused during the helper's job (the first refusal): the error dialog says what
    /// to allow (PrivacyAccess)
    var privacyDenial: (area: PrivacyArea, path: String)?
    /// ErrorStatus == RUFUS_ERROR(ERROR_CANCELLED) for the running image scan, which polls it
    var scanCancel: Flag?
    var queuedHotplugEvent = false              // queued_hotplug_event (rufus.c:2290)
    var archivePath: String?
    var unattendFlags = 0
    var wueMask: UInt32 = RufusSettings.unattendDefaultSelectionMask

    // Status bar (PrintStatus / PrintStatusTimeout)
    var normalStatus = ""
    var statusRevert: Timer?
    // Timer part
    var clock: Timer?
    var clockSeconds = 0

    // Progress
    var slots = ProgressSlots()
    var pinfo = ProgressInfo()
    var textMode: ProgressTextMode = .percent
    var lastInfoID: String?
    var lastInfoMsg: String?
    /// The message of the running UpdateProgressWithInfo() accounting: a new one restarts it
    var lastInfoKey = ""
    /// The ISOHybrid prompt already offered ISO → ESP (BootCheckThread)
    var runner: HelperRunner?
    var cancelPrompt: NotificationDialog?
    var altAlone = false
    var appearanceObserver: NSKeyValueObservation?
    // PrintInfo(duration > 0): the persistent info text and the timer that restores it
    var normalInfo = ""
    var infoRevert: Timer?
    /// A PrintInfo(0) arrived while the timer was armed
    var infoQueued = false

    // net.c / rufus.c globals of the update check, process wide like Rufus' (a language change rebuilds the controller)
    /// update_check_thread != NULL
    static var updateCheckRunning = false
    /// force_update_check: "Check Now", or set while a scheduled check is still waiting
    static var forceUpdateCheck = false
    /// force_update: Alt-Y (1) / Ctrl-Alt-Y (2) make any version on the server count as newer
    static var forceUpdate = 0
    /// DownloadStatus (net.c): the HTTP status of the last download, 404 by default
    static var downloadStatus = 404
    /// ErrorStatus of the downloads (net.c), for the abort/bad signature paths
    static var downloadErrorStatus: UInt32 = 0
    /// ErrorStatus = RUFUS_ERROR(ERROR_CANCELLED) as the download loop sees it (polled off the main thread)
    nonisolated(unsafe) static var downloadCancel = false
    /// The update found by the last check (rufus.h `update`)
    static var update = RufusUpdate()
    /// fido_url: set by CheckForFidoThread() when the ISO download is available
    static var fidoURL: String?
    /// fido_script (net.c): the data of the Fido script downloaded for this session (FidoScriptData)
    static var fidoScript: FidoScriptData?
    /// select_index (rufus.c): 0 = SELECT, 1 = DOWNLOAD (the IDC_SELECT split button)
    var selectIndex = 0

    /// GetUserDefaultUILanguage() and its name (rufus.c:2186)
    static let systemUI = Localization.systemUILanguage()
    /// ubuffer (rufus.h ubprintf): lines logged after "System locale ID" (ubflush, rufus.c:2187)
    static var ubuffer: [String] = []

    /// `locale` is the language picked in the menu (or kept by Ctrl-Alt-D) on a relaunch; `languageChanged` is
    /// false for Ctrl-Alt-D, which does not call get_language_id().
    init(locale code: String? = nil, languageChanged: Bool = true) {
        file = Localization.loadFile()
        let saved = settings.string(RufusSettings.Key.locale)
        let cl = Self.commandLine
        let chosen = code ?? Localization.initialLocale(file: file, saved: saved, commandLineName: cl.localeName,
                                                        commandLineLCID: cl.lcid)
        loc = Localization(file: file, code: chosen)
        ui = RufusUI(loc: loc)
        super.init()
        if code == nil {
            // rufus.c:3571-3640, before the log window exists: debug output only
            if cl.listParams {
                uprintf("Command line arguments:")
                for a in cl.arguments { uprintf(a) }
            }
            devOpts.enableHDDs = cl.extraDevices                     // -x
            ui.preselectedFS = cl.preselectedFS                      // -f: preselected_fs, selected_fs
            ui.selectedFS = cl.preselectedFS
        }
        // rufus.c:3669-3676, before the log window exists: debug output only. MacRufus deviation: "user defaults"
        // where Rufus says "registry".
        if code == nil { uprintf("Will use settings from \(settings.iniFile != nil ? "INI file" : "user defaults")") }
        if code == nil && !saved.isEmpty { uprintf("found locale '\(saved)'") }
        // selected_langid = get_language_id(selected_locale) (rufus.c:2330, 3762)
        if languageChanged, let s = loc.languageIDLog(systemLCID: Self.systemUI.lcid) { Self.ubuffer.append(s) }
        // relaunch: (rufus.c:3854-3864): Rufus writes the locale on every launch and every language change
        Self.ubuffer.append("Localization set to '\(loc.locale.code)'")
        settings.set(RufusSettings.Key.locale, loc.locale.code)
        loadSettings()
    }

    /// The process globals of rufus.c that a relaunch keeps (cheat modes, options, the image and the main dialog
    /// globals); the settings-backed ones are the same as loadSettings() read, the others would be lost.
    func carryGlobals(from o: AppController) {
        ui = o.ui.relaunched(loc: loc)
        detectFakes = o.detectFakes; useRufusMBR = o.useRufusMBR; preserveTimestamps = o.preserveTimestamps
        enableNTFSCompression = o.enableNTFSCompression; enableFileIndexing = o.enableFileIndexing
        expertMode = o.expertMode; extraHashes = o.extraHashes; sizeCheck = o.sizeCheck; persistentLog = o.persistentLog
        usbDebug = o.usbDebug; lockDrive = o.lockDrive; enableVMDK = o.enableVMDK; threadPriority = o.threadPriority
        zeroDrive = o.zeroDrive; fastZeroing = o.fastZeroing; previousEnableHDDs = o.previousEnableHDDs
        devOpts = o.devOpts
        scanOpts = o.scanOpts
        archivePath = o.archivePath
        unattendFlags = o.unattendFlags
        wueMask = o.wueMask
        textMode = o.textMode
        // select_index = 0 (rufus.c:3860): the new controller's default
    }

    func loadSettings() {
        let s = settings, K = RufusSettings.Key.self
        ui.advancedModeDevice = s.bool(K.advancedModeDevice)
        ui.advancedModeFormat = s.bool(K.advancedModeFormat)
        // use_vds = ReadSettingBool(SETTING_USE_VDS) && is_vds_available (rufus.c:3685)
        ui.useVDS = s.bool(K.useVDS)
        ui.allowDualUEFIBIOS = s.bool(K.enableWinDualEFIBIOS)
        ui.forceLargeFAT32 = s.bool(K.forceLargeFAT32)
        ui.validateMD5sum = s.bool(K.enableRuntimeValidation)
        detectFakes = !s.bool(K.disableFakeDrivesCheck)
        useRufusMBR = !s.bool(K.disableRufusMBR)
        preserveTimestamps = s.bool(K.preserveTimestamps)
        enableFileIndexing = s.bool(K.enableFileIndexing)
        expertMode = s.bool(K.expertMode)
        extraHashes = s.bool(K.enableExtraHashes)
        persistentLog = s.bool(K.persistentLog)
        usbDebug = s.bool(K.enableUsbDebug)
        enableVMDK = s.bool(K.enableVmdkDetection)
        threadPriority = s.defaultThreadPriority()
        scanOpts.ignoreBootMarker = s.bool(K.ignoreBootMarker)
        devOpts.useFakeUnits = !s.bool(K.useProperSizeUnits)
        devOpts.enableVHDs = !s.bool(K.disableVHDs)
        devOpts.excludedDisks = RufusDevices.excludedDisks()
        devOpts.ignoreVidPid = (1...8).map { UInt32(bitPattern: s.int32(String(format: "IgnoreUsb%02d", $0))) }
        wueMask = s.restoredWUEMask()
    }

    // MARK: Start-up (WM_INITDIALOG / InitDialog)

    /// `topLeft`: the window position kept by a relaunch (relaunch_rc)
    func start(topLeft: NSPoint? = nil) {
        AppController.shared = self
        Win.dialogFont = WinFontMetrics.dialogFont(locale: loc.locale.code)
        applyTheme()
        win = MainWindow(controller: self, loc: loc)
        ui.setBootOptions(shortImagePath: shortImagePath)
        ui.toggleImageOptions()
        ui.listUSBHDD.checked = devOpts.enableHDDs
        win.relayout(ui: ui)
        logWin = LogWindow(loc: loc, height: win.layout.clientSize.height)
        logWin.onHide = { [weak self] in self?.win.window.makeFirstResponder(self?.win.closeButton) }
        printInfo(loc.msg(210))
        installLocalDbxHook()
        installSleepWakeLog()
        // APPLICATION_ARCH: the flavour of this build
        uprintf("MacRufus \(MacRufusFlavour.running.rawValue) \(MacRufusVersion.display) (port of Rufus \(RufusBaseVersion.string) for macOS)")
        // Display a notice if running x86 emulation on ARM (rufus.c): the x86_64 slice under Rosetta
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1 {
            uprintf("Notice: Running emulated on ARM64 platform")
        }
        // The English form of operatingSystemVersionString, which follows the app's localization (Rufus' "Windows
        // version" line is always English)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var build = [CChar](repeating: 0, count: 32), buildSize = build.count
        let b = sysctlbyname("kern.osversion", &build, &buildSize, nil, 0) == 0 ? String(cString: build) : "?"
        uprintf("macOS version: Version \(os.majorVersion).\(os.minorVersion)\(os.patchVersion != 0 ? ".\(os.patchVersion)" : "") (Build \(b))")
        let sl = EmbeddedBootVersions.self
        uprintf("Syslinux versions: \(sl.syslinuxStr[0])\(sl.syslinuxExt[0]), \(sl.syslinuxStr[1])\(sl.syslinuxExt[1])")
        uprintf("Grub versions: \(sl.grub4dos), \(sl.grub2)")
        uprintf(String(format: "System locale ID: 0x%04X (%@)", Self.systemUI.lcid, Self.systemUI.name))
        // SetUpdateCheck() → SetFidoCheck() runs before InitDialog() in WM_INITDIALOG, so its notice is buffered and
        // flushed here; MacRufus runs it after the window is up (the first-run prompt is modal)
        if settings.int32(RufusSettings.Key.updateInterval) < 0 {
            Self.ubuffer.append(Self.fidoDisabledNotice)
            fidoNoticeLogged = true
        }
        for s in Self.ubuffer { uprintf(s) }
        Self.ubuffer.removeAll()
        if loc.locale.needsUpdate {
            uprintf("NOTE: The \(loc.locale.name) translation requires an update, but the current translator hasn't submitted "
                + "one. Because of this, some messages will only be displayed in English.")
            uprintf("If you think you can help update this translation, please e-mail the author of this application")
        }
        // WM_INITDIALOG: GetDevices(0) selects the first device, also on a relaunch
        getDevices(keep: nil)
        ui.enableControls(true, remove: false)
        ui.updateImage(shortImagePath: shortImagePath)
        render(relayout: true)
        if let topLeft { win.window.setFrameTopLeftPoint(topLeft) } else { win.window.center() }
        win.window.makeKeyAndOrderFront(nil)
        win.window.makeFirstResponder(ui.startEnabled ? win.startButton : win.selectButton)
        NSApp.activate(ignoringOtherApps: true)
        monitor = DeviceMonitor { [weak self] in MainActor.assumeIsolated { self?.deviceChangeNotified() } }
        installKeyMonitor()
        EditContextMenu.install()
        #if DEBUG
        BeepLog.install()
        if DebugState.apply(self) { return }
        #endif
        // From the run loop, not the main queue: the update policy prompt is modal, and the update tasks need the
        // main queue while it is up ("Check Now" of its "More information")
        RunLoop.main.perform { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.setUpdateCheck()
                // CheckForUpdates(FALSE) (rufus.c WM_INITDIALOG); a language change does not start a second check
                self.checkForUpdates(force: false)
            }
        }
    }

    /// GetDarkModeFromRegistry + InitDarkMode: the DarkMode setting picks dark, light or the system appearance;
    /// in the last case the theme follows the macOS appearance live.
    func applyTheme() {
        let setting = Int(settings.int32(RufusSettings.Key.darkMode))
        NSApp.appearance = nil
        Theme.apply(dark: Theme.resolve(setting: setting, systemDark: Theme.systemIsDark), follow: setting == 0)
        appearanceObserver = nil
        guard setting == 0 else { return }
        appearanceObserver = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, AppController.shared === self, Theme.systemIsDark != Theme.dark else { return }
                Theme.apply(dark: Theme.systemIsDark, follow: true)
                self.logWin?.themeChanged()
            }
        }
    }

    /// Language change (rufus.c:2323-2336) and Ctrl-Alt-D: IDCANCEL (the log is saved to rufus.log and the
    /// dialogs are destroyed), then `goto relaunch` (rufus.c:3854-3886): a new main dialog with the process globals,
    /// an empty log, the first device selected, at the old window position.
    func relaunch(locale code: String) {
        // Releasing this controller below must not end it while it still runs
        defer { withExtendedLifetime(self) {} }
        // Avoid the FS being reset on language change
        ui.selectedFS = ui.fsCombo.curData ?? RufusConst.fsUnknown
        let topLeft = NSPoint(x: win.window.frame.minX, y: win.window.frame.maxY)
        saveLogOnExit()
        win.window.orderOut(nil)
        logWin.panel.orderOut(nil)
        // This controller goes away: nothing of it may keep running (DestroyWindow(hDlg) on relaunch)
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        monitor = nil
        appearanceObserver = nil
        for t in [statusRevert, infoRevert, clock] { t?.invalidate() }
        let c = AppController(locale: code, languageChanged: code != loc.locale.code)
        c.carryGlobals(from: self)
        c.start(topLeft: topLeft)     // sets AppController.shared
        // The application delegate owns the current controller; the old one is released with its windows
        (NSApp.delegate as? AppDelegate)?.controller = c
    }

    // MARK: Rendering

    func render(relayout: Bool = false) {
        if !ui.pendingLog.isEmpty {
            let lines = ui.pendingLog
            ui.pendingLog = []
            lines.forEach { uprintf($0) }
        }
        if relayout { win.relayout(ui: ui); logWin?.layout(height: win.layout.clientSize.height) }
        win.render(ui, devices: devices)
    }

    var currentDrive: RufusDrive? { ui.deviceIndex >= 0 && ui.deviceIndex < devices.count ? devices[ui.deviceIndex] : nil }
    var shortImagePath: String? { ui.imagePath.map { ($0 as NSString).lastPathComponent } }
    /// op_in_progress: EnableControls(FALSE) sets it, the image scan included (rufus.c:863)
    var opInProgress: Bool { busy != .none }

    // MARK: Log (uprintf) and status (PrintStatus)

    func uprintf(_ s: String, newline: Bool = true) {
        logWin?.append(s, newline: newline)
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["MACRUFUS_DEBUG_AUTOCONFIRM"] == "1" || env["MACRUFUS_DEBUG_STDOUT"] == "1" { FileHandle.standardOutput.write(Data((s + (newline ? "\n" : "")).utf8)) }
        #endif
    }

    /// rufus.log on exit (append when the persistent log is on), from applicationWillTerminate: CLOSE, the
    /// window's close box and Quit (Cmd-Q) all end there.
    func saveLogOnExit() {
        // Not after Alt-D, which would create the folder again (rufus.c:2382)
        guard !userDeletedRufusDir, let text = logWin?.content, !text.isEmpty else { return }
        let dir = appDataDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("rufus.log")
        if persistentLog, let h = try? FileHandle(forWritingTo: u) {
            // write(contentsOf:) throws on a full volume where write(_:) raises an Objective-C exception
            _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(text.utf8)); try? h.close()
        } else {
            try? text.write(to: u, atomically: true, encoding: .utf8)
        }
    }

    func printStatus(_ text: String, timeoutMs: Int = 0, log: Bool = false) {
        if timeoutMs == 0 {
            normalStatus = text
            if statusRevert == nil { win.statusBar.text = text }
        } else {
            win.statusBar.text = text
            statusRevert?.invalidate()
            statusRevert = Timer.scheduledTimer(withTimeInterval: Double(timeoutMs) / 1000, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.statusRevert = nil
                    self.win.statusBar.text = self.normalStatus
                }
            }
            RunLoop.main.add(statusRevert!, forMode: .common)   // also during modal dialogs, like SetTimer
        }
    }

    /// PrintStatusTimeout(name, state): MSG_250 / MSG_251 for 3.5 s, status bar only (rufus.c:2278-2281).
    func statusToggle(_ name: String, _ on: Bool) {
        printStatus(loc.msg(on ? 250 : 251, .s(name)), timeoutMs: 3500)
    }

    /// PrintInfo(0, …): the persistent info text, shown unless a timed message is up (bStatusTimerArmed).
    func printInfo(_ text: String) {
        normalInfo = text
        if infoRevert == nil { win.progress.text = text } else { infoQueued = true }
    }

    /// PrintInfo(duration, …): shown for `timeoutMs`, then the persistent text comes back (PrintMessageTimeout).
    func printInfo(_ text: String, timeoutMs: Int) {
        if infoRevert == nil { normalInfo = win.progress.text; infoQueued = false }
        win.progress.text = text
        infoRevert?.invalidate()
        infoRevert = Timer.scheduledTimer(withTimeInterval: Double(timeoutMs) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.infoRevert = nil
                // Unless a progress update replaced it meanwhile; a PrintInfo(0) made while the timer was armed is
                // shown in any case, as PrintMessageTimeout() shows it
                if self.win.progress.text == text || self.infoQueued { self.win.progress.text = self.normalInfo }
                self.infoQueued = false
            }
        }
        RunLoop.main.add(infoRevert!, forMode: .common)
    }

    // MARK: Timer (UM_TIMER_START)

    func startClock() {
        clock?.invalidate()
        clockSeconds = 0
        win.statusBar.timer = "00:00:00"
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.clockSeconds += 1
                let s = self.clockSeconds
                self.win.statusBar.timer = String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            }
        }
        RunLoop.main.add(clock!, forMode: .common)   // also during modal dialogs, like SetTimer
    }

    func stopClock() { clock?.invalidate(); clock = nil }

    // MARK: Devices (GetDevices + CBN_SELCHANGE)

    func getDevices(keep bsd: String?) {
        devOpts.enableHDDs = ui.listUSBHDD.checked || devOpts.enableHDDs
        var raw = RufusDevices.probe()
        #if DEBUG
        // MACRUFUS_DEBUG_ONLY_DEVICE=diskN: list that disk image only (or nothing), so that a GUI test never sees a
        // real drive or another disk image
        if let only = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_ONLY_DEVICE"] {
            raw = raw.filter { $0.isVHD && $0.bsdName == only }
        }
        #endif
        devOpts.usbDebug = usbDebug
        devices = RufusDevices.build(raw, options: devOpts, loc: loc) { [weak self] in self?.uprintf($0) }
        var idx = devices.isEmpty ? -1 : 0
        if let b = bsd, let i = devices.firstIndex(where: { $0.bsdName == b }) { idx = i }
        deviceSelected(idx)
    }

    func deviceSelected(_ idx: Int) {
        // PrintStatusDebug() (rufus.c:2493): the English text goes to the log too
        printStatus(loc.msg(devices.count == 1 ? 208 : 209, .i(Int64(devices.count))))
        uprintf(englishMsg(devices.count == 1 ? 208 : 209, .i(Int64(devices.count))))
        if idx >= 0 { devices[idx].partitionDataLog(loc: loc).forEach { uprintf($0) } }
        ui.deviceChanged(deviceIndex: idx, drive: idx >= 0 ? devices[idx].selectedDriveInfo : nil)
        if idx < 0 { ui.csmHelpVisible = false }
        ui.enableControls(true, remove: false)
    }

    /// UM_MEDIA_CHANGE / WM_DEVICECHANGE (rufus.c:2794-2828)
    func deviceChangeNotified() {
        // format_thread != NULL: a format, save or hash ignores hot-plug events
        if formatThreadRunning { return }
        // op_in_progress (image scan, BootCheck, ISO download): queued
        guard !ui.opInProgress else { queuedHotplugEvent = true; return }
        queuedHotplugEvent = false
        getDevices(keep: currentDrive?.bsdName)
        ui.enableControls(true, remove: false)
        if ui.deviceIndex < 0 { ui.hotplugLeftNoDevice() }
        render()
    }

    // MARK: Controls (WM_COMMAND)

    @objc func controlChanged(_ sender: Any?) {
        guard let s = sender as? NSView else { return }
        let w = win!
        switch s {
        case w.deviceCombo:
            let i = w.deviceCombo.indexOfSelectedItem
            if i != ui.deviceIndex { deviceSelected(i) }
        case w.bootCombo:
            let shift = ui.bootSelectionChanged(index: w.bootCombo.indexOfSelectedItem, driveFSName: currentDrive?.selectedDriveInfo.fsName)
            render(relayout: shift != 0)
            return
        case w.imageOptionCombo: ui.imageOptionChanged(index: w.imageOptionCombo.indexOfSelectedItem)
        case w.persistenceUnits: ui.persistenceUnitsChanged(index: w.persistenceUnits.indexOfSelectedItem)
        case w.partitionCombo: ui.partitionChanged(index: w.partitionCombo.indexOfSelectedItem)
        case w.targetCombo: ui.targetChanged(index: w.targetCombo.indexOfSelectedItem)
        case w.fsCombo: ui.selectFileSystem(index: w.fsCombo.indexOfSelectedItem)
        case w.clusterCombo: ui.clusterCombo.setCurSel(w.clusterCombo.indexOfSelectedItem)
        case w.passesCombo: ui.passesCombo.setCurSel(w.passesCombo.indexOfSelectedItem)
        case w.listUSBHDD:
            ui.listUSBHDD.checked = w.listUSBHDD.state == .on
            devOpts.enableHDDs = ui.listUSBHDD.checked
            statusToggle(loc.msg(253), devOpts.enableHDDs)      // rufus.c:2677
            getDevices(keep: nil)
        case w.oldBIOSFixes: ui.oldBIOSFixes.checked = w.oldBIOSFixes.state == .on
        case w.uefiValidation:
            ui.uefiValidation.checked = w.uefiValidation.state == .on
            ui.validateMD5sum = ui.uefiValidation.checked
            settings.set(RufusSettings.Key.enableRuntimeValidation, ui.validateMD5sum)
        case w.quickFormat: ui.quickFormat.checked = w.quickFormat.state == .on
        case w.extendedLabel: ui.extendedLabel.checked = w.extendedLabel.state == .on
        case w.badBlocks: ui.badBlocks.checked = w.badBlocks.state == .on
        default: break
        }
        render()
    }

    func controlTextDidChange(_ n: Notification) {
        let f = n.object as? NSTextField
        if f === win.persistenceSize { return persistenceSizeChanged() }
        guard f === win.labelEdit else { return }
        ui.labelEditedByUser(win.labelEdit.stringValue)
    }

    func controlTextDidEndEditing(_ n: Notification) {
        // EN_KILLFOCUS
        guard (n.object as? NSTextField) === win.persistenceSize else { return }
        ui.persistenceSizeKillFocus()
        render()
    }

    /// IDC_PERSISTENCE_SIZE EN_CHANGE, typed by the user (ES_NUMBER, EM_LIMITTEXT 7).
    private func persistenceSizeChanged() {
        let f = win.persistenceSize
        let typed = f.stringValue
        let digits = String(typed.filter { $0.isASCII && $0.isNumber }.prefix(7))
        if digits != typed {
            if typed.count > digits.count { NSSound.beep() }
            f.stringValue = digits
        }
        if let t = ui.persistenceSizeEdited(digits) { f.stringValue = t }
        render()
    }

    /// WM_HSCROLL from the persistence slider.
    func persistenceSliderMoved(_ pos: Int64) {
        ui.persistenceSliderMoved(pos)
        render()
    }

    @objc func advancedDeviceClicked(_ s: Any?) {
        ui.advancedDeviceToggled(shortImagePath: shortImagePath)
        // ToggleAdvancedDeviceOptions: SetWindowPos(hAdvancedDeviceToolbar, hTargetSystem) (ui.c:620)
        DialogKeys.of(win.window)?.setWindowPos("IDC_ADVANCED_DEVICE_TOOLBAR", after: "IDC_TARGET_SYSTEM")
        settings.set(RufusSettings.Key.advancedModeDevice, ui.advancedModeDevice)
        render(relayout: true)
    }

    @objc func advancedFormatClicked(_ s: Any?) {
        ui.advancedFormatToggled()
        settings.set(RufusSettings.Key.advancedModeFormat, ui.advancedModeFormat)
        render(relayout: true)
    }

    /// IDC_LANG + ShowLanguageMenu (rufus.c:2708-2713, ui.c:1529-1560)
    @objc func languageClicked(_ s: Any?) {
        // After the toolbar button's own mouse tracking, as WM_COMMAND comes after the button is released
        RunLoop.main.perform { MainActor.assumeIsolated { self.showLanguageMenu() } }
    }

    func showLanguageMenu() {
        let codes = file.locales.map(\.code)
        let m = WinPopupMenu(file.locales.map { e in
            WinPopupMenu.Item(file.languageMenuTitle(e, rtlMode: loc.rtl), checked: e.code == loc.locale.code)
        })
        m.rtl = loc.rtl
        let nbItems = codes.count + 1
        // rcExclude: the About button, its left edge moved by cbw / 2, in screen coordinates
        let about = win.window.convertToScreen(win.content.convert(win.aboutButton.frame, to: nil))
        var ex = about
        ex.origin.x += win.layout.cbw / 2; ex.size.width -= win.layout.cbw / 2
        let size = m.size
        // Empirical adjust if we have a small enough number of languages to select
        let adjust: CGFloat = nbItems < 20 ? size.height / 2 : 0
        // TPM_LEFTALIGN | TPM_TOPALIGN at (left, bottom); in RTL, at the bottom-right of the rect, the menu
        // extending to the left. Without TPM_VERTICAL, a menu that does not fit below the rect keeps its horizontal
        // alignment and goes above it; one that fits neither way goes beside the rect.
        let vis = win.window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var x = loc.rtl ? ex.maxX : ex.minX
        var top = ex.minY + adjust
        if top - size.height < vis.minY {
            if ex.maxY + size.height <= vis.maxY {
                top = ex.maxY + size.height
            } else {
                x = loc.rtl ? ex.minX : ex.maxX
                top = min(vis.maxY, max(top, vis.minY + size.height))
            }
        }
        guard let i = m.track(at: NSPoint(x: x, y: top)), codes[i] != loc.locale.code else { return }
        relaunch(locale: codes[i])
    }

    @objc func aboutClicked(_ s: Any?) { AboutDialog(loc: loc).runModal(parent: win.window) }
    @objc func settingsClicked(_ s: Any?) { UpdatePolicyDialog(loc: loc, settings: settings, controller: self).runModal(parent: win.window) }
    @objc func logClicked(_ s: Any?) { logWin.toggle(main: win.window) }

    // MARK: SELECT / image scan

    /// uppercase_select[0..1]: SELECT and DOWNLOAD (MSG_040), upper case
    var uppercaseSelect: [String] {
        [Win.upper(Win.noAmp(loc.control("IDD_DIALOG", "IDC_SELECT") ?? "SELECT")), Win.upper(Win.noAmp(loc.msg(40)))]
    }

    /// BCN_DROPDOWN (rufus.c:2987-2996): the SELECT / DOWNLOAD menu under the split button; IDM_SELECT /
    /// IDM_DOWNLOAD set select_index and the button text.
    func selectDropdown() {
        let m = WinPopupMenu(uppercaseSelect.enumerated().map { WinPopupMenu.Item($0.element, checked: selectIndex == $0.offset) })
        // The owner dialog is mirrored in RTL: rcButton.left is the button's right edge on the screen
        m.rtl = loc.rtl
        let b = win.selectButton
        let r = b.window!.convertToScreen(b.convert(b.bounds, to: nil))
        guard let i = m.track(at: NSPoint(x: loc.rtl ? r.maxX : r.minX, y: r.minY)) else { return }
        selectIndex = i
        win.selectButton.title = uppercaseSelect[selectIndex]
        win.selectButton.needsDisplay = true
    }

    @objc func selectClicked(_ s: Any?) {
        if NSEvent.modifierFlags.contains(.control) {
            // Ctrl+click: an extra archive to extract after writing
            let p = NSOpenPanel()
            p.allowedContentTypes = [UTType(filenameExtension: "zip")!]
            p.message = loc.msg(309)
            if p.runModal() == .OK, let u = p.url {
                archivePath = u.path
                // rufus.c:2626-2627: _filenameU(), SizeToHumanReadable(_filesizeU(), FALSE, FALSE)
                let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? UInt64) ?? 0
                uprintf("Using archive: \(u.lastPathComponent) (\(ui.sizeToHumanReadable(size, fakeUnits: false)))")
            }
            return
        }
        if selectIndex == 1 {
            downloadISO()
            return
        }
        let p = NSOpenPanel()
        p.message = loc.msg(280)
        let exts = ["iso", "img", "vhd", "vhdx", "usb", "bz2", "bzip2", "gz", "lzma", "xz", "Z", "zip", "zst", "wic", "wim", "esd", "vtsi",
                    "ffu"]   // has_ffu_support: MacRufus reads and writes FFU itself
        // FileDialog() (stdlg.c:137-143): the image types, then MSG_107 "All files" (*.*)
        let filter = FileTypeFilter(panel: p, filters: [(loc.msg(280), exts), (loc.msg(107), [])])
        if let ip = ui.imagePath { p.directoryURL = URL(fileURLWithPath: ip).deletingLastPathComponent() }
        let ok = p.runModal() == .OK
        _ = filter
        guard ok, let u = p.url else {
            if ui.imagePath == nil {
                WinToolTip.set(win.selectButton, loc.msg(173))
                printStatus(loc.msg(86))
            }
            return
        }
        archivePath = nil
        scanImage(u.path)
    }

    var canAcceptDrop: Bool { busy == .none }

    /// WM_DROPFILES (rufus.c:3009-3029): IDC_SELECT with img_provided
    func dropped(_ path: String) -> Bool {
        guard busy == .none else { return false }
        scanProvidedImage(path)
        return true
    }

    /// IDC_SELECT with img_provided (rufus.c:2635-2637, 2661-2665): no file dialog, archive_path kept
    func scanProvidedImage(_ path: String) {
        uprintf("\nImage provided: '\(path)'")
        scanImage(path)
    }

    /// ImageScanThread (rufus.c:1299-1499)
    func scanImage(_ path: String) {
        busy = .scan
        printInfo(loc.msg(202))
        win.progress.setMarquee(true)
        ui.enableControls(false, remove: false)
        ui.imageOptionCombo.reset()
        ui.imopWinSel = 0
        render()
        uprintf("Scanning image...")
        var opts = scanOpts
        opts.sizeUnits = loc.sizeUnits
        opts.expertMode = expertMode
        opts.usbDebug = usbDebug
        // ErrorStatus = 0 before the scan thread starts (rufus.c:2661); CLOSE sets it (cancelOperation)
        let cancel = Flag()
        scanCancel = cancel
        // The scan's uprintf() lines ("ISO analysis:", ...) go to the log, in order, before imageScanDone
        RufusImageScan.log = { s in DispatchQueue.main.async { MainActor.assumeIsolated { AppController.shared?.uprintf(s) } } }
        Task.detached {
            let result: Result<ImgReport, Error>
            do { result = .success(try RufusImageScan.scan(path: path, options: opts, isCancelled: { cancel.isSet })) }
            catch { result = .failure(error) }
            await MainActor.run { self.imageScanDone(path: path, result: result) }
        }
    }

    func imageScanDone(path: String, result: Result<ImgReport, Error>) {
        win.progress.setMarquee(false)
        busy = .none
        scanCancel = nil
        let dontDisplay = dontDisplayImageName
        // out: dont_display_image_name = FALSE; PrintInfo(0, MSG_210)
        defer { dontDisplayImageName = false; printInfo(loc.msg(210)); render(relayout: true) }
        var r: ImgReport
        switch result {
        case .failure(let e as ImageScanCancelled):
            // ErrorStatus == RUFUS_ERROR(ERROR_CANCELLED) (rufus.c:1347)
            scanFailed(path: path, bootable: e.report.isBootableImg)
            return
        case .failure(let e):
            uprintf("Failed to scan image: \(e)")
            scanFailed(path: path, bootable: -1)
            return
        case .success(let rep): r = rep
        }
        if r.imageSize == 0 || (!r.isISO && !r.isDDBootable && !r.isWindowsImg) {
            scanFailed(path: path, bootable: r.isBootableImg)
            return
        }
        if r.isISO {
            if r.mismatchSize > 0 {
                NotificationDialog(type: [.ok, .iconWarning], title: loc.msg(297), text: loc.msg(298, .s(ui.sizeToHumanReadable(UInt64(r.mismatchSize), fakeUnits: false))), loc: loc)
                    .runModal(parent: win.window)
            }
            if r.isDDBootable && (r.disableISO || (!r.isBIOSBootable && !r.isEFIBootable)) {
                NotificationDialog(type: [.ok, .iconInfo], title: loc.msg(274, "ISOHybrid"), text: loc.msg(321), loc: loc).runModal(parent: win.window)
                uprintf("Note: DD image mode enforced since this ISOHybrid is not ISO mode compatible.")
                r.isISO = false
            }
        }
        ui.imageScanSetsSelectionDefault(r)
        if !r.isDDBootable && !r.isBIOSBootable && !r.isEFIBootable {
            // No boot method that we support (rufus.c:1458-1464): the image is forgotten, the dialog stays as it is
            printInfo(loc.msg(81))
            ui.imagePath = nil
            ui.img = r
            NotificationDialog(type: [.ok, .iconInfo], title: loc.msg(81), text: loc.msg(82), loc: loc).runModal(parent: win.window)
            printStatus(loc.msg(86))
            ui.enableControls(true, remove: false)
            return
        }
        ui.imagePath = path
        ui.img = r
        let short = (path as NSString).lastPathComponent
        if !dontDisplay {
            printStatus(loc.msg(205, .s(short)))
            uprintf("Using image: \(short) (\(ui.sizeToHumanReadable(r.imageSize, fakeUnits: false)))")
        }
        ui.imageScanned(shortImagePath: short, dontDisplayImageName: dontDisplay)
        WinToolTip.set(win.selectButton, loc.msg(165))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.win.window.makeFirstResponder(self.ui.startEnabled ? self.win.startButton : self.win.selectButton)
        }
    }

    /// "Failed to scan image" branch of ImageScanThread (rufus.c:1347-1364)
    private func scanFailed(path: String, bootable: Int8) {
        if bootable < 0, let a = PrivacyAccess.area(forDenied: path, error: Self.openError(path), home: NSHomeDirectory()) {
            // MacRufus: macOS' privacy protection refused the image, which Windows has no counterpart of
            uprintf("macOS' privacy protection denied access to '\(path)' (\(a.rawValue))")
            _ = notify([.ok, .iconError], loc.msg(42), PrivacyAccess.message(a, path: path, loc: loc))
        } else if bootable < 0 {
            _ = notify([.ok, .iconError], loc.msg(42), loc.msg(322, .s(path)))
        } else {
            _ = notify([.ok, .iconInfo], loc.msg(81), loc.msg(82))
        }
        ui.imageScanFailed(driveForRepopulate: currentDrive?.selectedDriveInfo)
        // PrintInfoDebug(0, MSG_203)
        printInfo(loc.msg(203))
        uprintf(englishMsg(203))
        printStatus(loc.msg(203))
    }

    // MARK: Close / cancel

    @objc func closeClicked(_ s: Any?) {
        if busy == .none { quit(); return }
        cancelOperation()
    }

    func windowShouldClose() -> Bool {
        if opInProgress { return false }
        quit()
        return false
    }

    func quit() { NSApp.terminate(nil) }

    // MARK: Keyboard (message loop cheat codes, rufus.c:3903-4280)

    func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            guard let self else { return e }
            // (the monitor runs on the main thread; only the verdict leaves the main actor, NSEvent is not Sendable)
            let pass = MainActor.assumeIsolated { self.handleKey(e) != nil }
            return pass ? e : nil
        }
    }

    func handleKey(_ e: NSEvent) -> NSEvent? {
        let mods = e.modifierFlags.intersection([.control, .option, .command, .shift])
        if e.type == .flagsChanged {
            // Lone Alt press: cycle the progress text mode
            if mods == .option { altAlone = true }
            else if mods.isEmpty && altAlone {
                altAlone = false
                textMode = textMode.next
                if lastInfoID != nil || lastInfoMsg != nil { refreshProgressText() }
            } else { altAlone = false }
            return e
        }
        altAlone = false
        guard e.window === win.window || e.window === logWin.panel else { return e }
        let k = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .control {
            switch k {
            case "a" where logWin.panel.isVisible: logWin.text.selectAll(nil); return nil
            case "l": logWin.toggle(main: win.window); return nil
            case "p":
                persistentLog.toggle(); settings.set(RufusSettings.Key.persistentLog, persistentLog)
                statusToggle(loc.msg(336), persistentLog); return nil
            default: return e
            }
        }
        if mods == .option && (k == "+" || k == "=" || k == "-") {
            // Alt +/- (rufus.c:3965-3976). MacRufus deviation: the helper runs as its own process at the default
            // priority, so the value is only kept and shown, like Rufus' setting
            threadPriority = settings.stepThreadPriority(threadPriority, up: k != "-")
            printStatus(loc.msg(318, .i(Int64(threadPriority))), timeoutMs: 3500)
            return nil
        }
        // The cheat modes are not enacted while an operation runs (rufus.c:3979): IsDialogMessage gets the Alt key, finds
        // no mnemonic and beeps, as AppKit does for a key that no responder takes (Ctrl-Alt is a plain WM_KEYDOWN with
        // no character: silent)
        guard busy == .none else { return mods == [.control, .option] ? nil : e }
        if mods == [.control, .option] {
            switch k {
            case "v":
                // MacRufus: hidden verify-after-write toggle
                settings.verifyAfterWrite.toggle()
                statusToggle(loc.extra("verify"), settings.verifyAfterWrite)
            case "z": fastZeroing = true; zeroDrive = true; startClicked(nil)
            case "e":
                expertMode.toggle(); settings.set(RufusSettings.Key.expertMode, expertMode); statusToggle(loc.msg(347), expertMode)
            case "f":
                // Ctrl-Alt-F (rufus.c:4238-4256)
                devOpts.listNonUSBRemovable.toggle()
                let on = devOpts.listNonUSBRemovable
                if on { previousEnableHDDs = devOpts.enableHDDs; devOpts.enableHDDs = true }
                else { devOpts.enableHDDs = previousEnableHDDs }
                ui.listUSBHDD.checked = devOpts.enableHDDs
                statusToggle(loc.msg(287), on)
                uprintf("\(on ? "CAUTION: " : "")Listing of non-USB removable drives \(on ? "enabled" : "disabled")")
                if on { uprintf("By using this unofficial cheat mode you forfeit ANY RIGHT to complain if you lose valuable data!") }
                getDevices(keep: nil)
            case "d":
                // Ctrl-Alt-D: force the opposite mode (1 = dark, 2 = light) and restart, keeping the file system
                settings.set(RufusSettings.Key.darkMode, Int32(Theme.dark ? 2 : 1))
                relaunch(locale: loc.locale.code)
                return nil
            case "y":
                // Ctrl-Alt-Y: force the update check to be successful and ignore timestamp errors
                Self.forceUpdate = Self.forceUpdate > 0 ? 0 : 2
                printStatus(loc.msg(Self.forceUpdate != 0 ? 250 : 251, .s(loc.msg(259))), timeoutMs: 3500)
            default: return e
            }
            render(); return nil
        }
        guard mods == .option else { return e }
        let s = settings, K = RufusSettings.Key.self
        switch k {
        case ".": usbDebug.toggle(); s.set(K.enableUsbDebug, usbDebug); statusToggle(loc.msg(270), usbDebug); getDevices(keep: nil)
        case ",": lockDrive.toggle(); statusToggle(loc.msg(282), lockDrive)
        case "a": useRufusMBR.toggle(); s.set(K.disableRufusMBR, !useRufusMBR); statusToggle(loc.msg(349), useRufusMBR)
        case "b": detectFakes.toggle(); s.set(K.disableFakeDrivesCheck, !detectFakes); statusToggle(loc.msg(256), detectFakes)
        case "d":
            let dir = downloadDir
            try? FileManager.default.removeItem(atPath: dir)
            userDeletedRufusDir = true
            // PrintStatusDebug(): the English text goes to the log too
            printStatus(loc.msg(264, .s(dir)), timeoutMs: 3500)
            uprintf(englishMsg(264, .s(dir)))
        case "e":
            ui.allowDualUEFIBIOS.toggle(); s.set(K.enableWinDualEFIBIOS, ui.allowDualUEFIBIOS)
            statusToggle(loc.msg(266), ui.allowDualUEFIBIOS)
            ui.setPartitionSchemeAndTargetSystem(onlyTarget: false)
            ui.setFileSystemAndClusterSize(nil)
        case "f":
            devOpts.enableHDDs.toggle(); ui.listUSBHDD.checked = devOpts.enableHDDs
            statusToggle(loc.msg(253), devOpts.enableHDDs); getDevices(keep: nil)
        case "g": devOpts.enableVHDs.toggle(); s.set(K.disableVHDs, !devOpts.enableVHDs); statusToggle(loc.msg(308), devOpts.enableVHDs); getDevices(keep: nil)
        case "h": extraHashes.toggle(); s.set(K.enableExtraHashes, extraHashes); statusToggle(loc.msg(312), extraHashes)
        case "i":
            scanOpts.enableISO.toggle(); statusToggle(loc.msg(262), scanOpts.enableISO)
            if let p = ui.imagePath { dontDisplayImageName = true; scanProvidedImage(p) }   // rufus.c:4068-4076
        case "j": scanOpts.enableJoliet.toggle(); statusToggle(loc.msg(257), scanOpts.enableJoliet)
        case "k": scanOpts.enableRockRidge.toggle(); statusToggle(loc.msg(258), scanOpts.enableRockRidge)
        case "l":
            ui.forceLargeFAT32.toggle(); s.set(K.forceLargeFAT32, ui.forceLargeFAT32)
            statusToggle(loc.msg(254), ui.forceLargeFAT32); getDevices(keep: nil)
        case "m": scanOpts.ignoreBootMarker.toggle(); s.set(K.ignoreBootMarker, scanOpts.ignoreBootMarker); statusToggle(loc.msg(319), scanOpts.ignoreBootMarker)
        case "n": enableNTFSCompression.toggle(); statusToggle(loc.msg(260), enableNTFSCompression)
        case "q": enableFileIndexing.toggle(); s.set(K.enableFileIndexing, enableFileIndexing); statusToggle(loc.msg(290), enableFileIndexing)
        case "s": sizeCheck.toggle(); statusToggle(loc.msg(252), sizeCheck); getDevices(keep: nil)
        case "t": preserveTimestamps.toggle(); s.set(K.preserveTimestamps, preserveTimestamps); statusToggle(loc.msg(269), preserveTimestamps)
        case "u":
            devOpts.useFakeUnits.toggle(); s.set(K.useProperSizeUnits, !devOpts.useFakeUnits)
            statusToggle(loc.msg(263), !devOpts.useFakeUnits); getDevices(keep: nil)
        case "w": enableVMDK.toggle(); s.set(K.enableVmdkDetection, enableVMDK); statusToggle(loc.msg(265), enableVMDK); getDevices(keep: nil)
        case "x": printStatus(loc.msg(255), timeoutMs: 2000)
        case "y":
            // Alt-Y: force the update check to be successful (the server's version always counts as newer)
            Self.forceUpdate = Self.forceUpdate > 0 ? 0 : 1
            printStatus(loc.msg(Self.forceUpdate != 0 ? 250 : 251, .s(loc.msg(259))), timeoutMs: 3500)
        case "r":
            // Alt-R: Rufus deletes its registry key. The settings MacRufus keeps there are its user defaults.
            printStatus(loc.msg(s.removeUserDefaults() ? 248 : 249), timeoutMs: 3500)
        case "z": zeroDrive = true; fastZeroing = false; startClicked(nil)
        case "c": cyclePort()
        case "o": opticalDiscSaveImage()
        case "p": toggleEsp()
        case "v":
            // Alt-V (rufus.c:4167-4176). MacRufus deviation: is_vds_available is always TRUE; VDS changes how
            // the format is logged and offers ReFS, the volumes are the same
            ui.useVDS.toggle()
            ui.setFileSystemAndClusterSize(nil)
            settings.set(RufusSettings.Key.useVDS, ui.useVDS)
            statusToggle("VDS", ui.useVDS)
        default: return e
        }
        render()
        return nil
    }

    /// app_data_dir\FILES_DIR ("%APPDATA%\Rufus"): the downloaded boot files, in Rufus' layout (BootDownloads).
    var downloadDir: String { appDataDir.path }
}
