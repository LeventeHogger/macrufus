#if DEBUG
import AppKit
import RufusCore

/// Debug-only screenshot and end-to-end driver (docs/TESTING.md). MACRUFUS_DEBUG_STATE selects a state or dialog:
/// image, advanced, running, done, error, cancelled, wue, about, license, policy, firstrun, log, lang, hash,
/// isohybrid, badblocks, start, cancelprompt, list, notify, checknow, fido, select, selectmenu, editmenu, tooltip; MACRUFUS_DEBUG_IMAGE=<path> scans an image first and
/// MACRUFUS_DEBUG_DEVICE=<diskN> selects a device. Never compiled into release builds.
@MainActor
enum DebugState {
    /// MACRUFUS_DEBUG_AUTOCONFIRM=1: prompts are logged and answered with OK / Yes (Abort/Retry/Ignore → Abort).
    static var autoconfirm: Bool { ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_AUTOCONFIRM"] == "1" }
    /// The launch state was applied (by the first controller)
    static var applied = false

    static func autoAnswer(_ type: MB, _ title: String, _ text: String, _ c: AppController) -> Int? {
        let env = ProcessInfo.processInfo.environment
        guard autoconfirm else { return nil }
        // MACRUFUS_DEBUG_KEEPCLOSE=1: the MB_CLOSE completion notifications stay up (screenshots)
        if env["MACRUFUS_DEBUG_KEEPCLOSE"] == "1" && type.buttons == MB.close.rawValue { return nil }
        c.uprintf("[debug] prompt '\(title)': \(text.replacingOccurrences(of: "\n", with: " "))")
        print("[prompt] \(title): \(text.replacingOccurrences(of: "\n", with: " "))")
        switch type.buttons {
        case MB.okCancel.rawValue, MB.ok.rawValue: return WinID.ok.rawValue
        case MB.yesNo.rawValue, MB.yesNoCancel.rawValue: return WinID.yes.rawValue
        case MB.abortRetryIgnore.rawValue: return WinID.abort.rawValue
        default: return WinID.no.rawValue
        }
    }

    /// MACRUFUS_DEBUG_AUTOCONFIRM=1: the Windows User Experience dialog is not shown. It is answered with its
    /// preselected options, or with the UNATTEND_* bits of MACRUFUS_DEBUG_WUE=<flags> (decimal or 0x hex) that it
    /// displays. MACRUFUS_DEBUG_USERNAME=<name> replaces the prefilled local account name, also in a shown dialog
    /// (screenshots without the user's name). Returns the dialog's result (a bit per row), nil to run the dialog.
    static func wueAnswer(rows: [Int], dialog d: SelectionDialog, _ c: AppController) -> Int? {
        let env = ProcessInfo.processInfo.environment
        if let u = env["MACRUFUS_DEBUG_USERNAME"] { d.usernameField?.stringValue = u }
        guard autoconfirm else { return nil }
        guard let s = env["MACRUFUS_DEBUG_WUE"] else {
            c.uprintf("[debug] accepted the preselected options of '\(c.loc.msg(327))'")
            return d.opts.mask
        }
        let flags = s.hasPrefix("0x") ? Int(s.dropFirst(2), radix: 16) ?? 0 : Int(s) ?? 0
        var r = 0
        for (i, bit) in rows.enumerated() where flags & bit != 0 { r |= 1 << i }
        c.uprintf(String(format: "[debug] answered '%@' with 0x%04X", c.loc.msg(327), flags))
        return r
    }

    static func apply(_ c: AppController) -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let state = env["MACRUFUS_DEBUG_STATE"] else { return false }
        // A launch state: a relaunch (language change, Ctrl-Alt-D) keeps what the first window has
        if applied { return true }
        applied = true
        openDropDown(c, env)
        playKeys(c, env)
        // MACRUFUS_DEBUG_THEMEFLIP=<s>: switch between light and dark that many seconds after launch, as a change
        // of the macOS appearance does live (also while a dialog is up: a timer, as the dialogs of the debug states
        // run their modal loop inside a main queue block)
        if let t = env["MACRUFUS_DEBUG_THEMEFLIP"].flatMap(Double.init) {
            RunLoop.main.add(Timer(timeInterval: t, repeats: false) { _ in
                MainActor.assumeIsolated {
                    Theme.apply(dark: !Theme.dark, follow: false)
                    c.logWin?.themeChanged()
                    print("[debug] theme switched to \(Theme.dark ? "dark" : "light")"); fflush(stdout)
                }
            }, forMode: .common)
        }
        let image = env["MACRUFUS_DEBUG_IMAGE"]
        // MACRUFUS_DEBUG_LANG=<code>: with `image`, pick that language in the menu once the image is scanned
        func lang() {
            guard let code = env["MACRUFUS_DEBUG_LANG"], code != c.loc.locale.code else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                c.uprintf("[debug] language menu: \(code)")
                c.relaunch(locale: code)
            }
        }
        if let dev = env["MACRUFUS_DEBUG_DEVICE"] { c.getDevices(keep: dev); c.render() }
        func withImage(_ then: @escaping () -> Void) {
            guard let p = image else { then(); return }
            c.scanImage(p)
            // MACRUFUS_DEBUG_CANCELAFTER=<s> with `image`: a quit request, then CLOSE, while the scan runs
            if state == "image", let t = env["MACRUFUS_DEBUG_CANCELAFTER"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    guard c.busy == .scan else { c.uprintf("[debug] the scan ended before CLOSE"); return }
                    let reply = NSApp.delegate?.applicationShouldTerminate?(NSApp)
                    c.uprintf("[debug] quit during the scan: \(reply == .terminateCancel ? "refused" : "allowed")")
                    c.uprintf("[debug] CLOSE pressed during the scan")
                    c.closeClicked(nil)
                    c.uprintf("[debug] info: '\(c.win.progress.text)', CANCEL enabled: \(c.win.closeButton.isEnabled)")
                }
            }
            func wait() {
                if c.busy == .scan { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { wait() } } else { then() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { wait() }
        }
        // MACRUFUS_DEBUG_PERSIST_UNITS=<index>, MACRUFUS_DEBUG_PERSIST=<slider position>: the user's persistence choice
        func persistence() {
            if let u = env["MACRUFUS_DEBUG_PERSIST_UNITS"].flatMap(Int.init) { c.ui.persistenceUnitsChanged(index: u) }
            if let p = env["MACRUFUS_DEBUG_PERSIST"].flatMap(Int64.init) { c.ui.persistenceSliderMoved(p) }
            c.render()
        }
        switch state {
        case "image":
            withImage { persistence(); lang() }
        case "advanced":
            withImage {
                if !c.ui.advancedModeDevice { c.advancedDeviceClicked(nil) }
                if !c.ui.advancedModeFormat { c.advancedFormatClicked(nil) }
            }
        case "running":
            withImage {
                c.busy = .format
                c.ui.opInProgress = true
                c.ui.enableControls(false, remove: false)
                c.ui.closeIsCancel = true
                c.render()
                c.startClock()
                c.clockSeconds = 83
                c.win.statusBar.timer = "00:01:23"
                c.printStatus(c.loc.msg(261, .s("42.7%")).components(separatedBy: ":").first ?? "")
                c.lastInfoID = "MSG_261"
                c.win.progress.value = Double(maxProgress) * 0.427
                c.win.progress.text = c.loc.render(id: "MSG_261", args: ["42.7%"])
                // MACRUFUS_DEBUG_CANCELAFTER=<s>: CANCEL pressed (the prompt is answered by AUTOCONFIRM or stays up)
                if let t = env["MACRUFUS_DEBUG_CANCELAFTER"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + t) { c.cancelOperation() }
                }
                // MACRUFUS_DEBUG_DONEAFTER=<s>[,error|cancelled]: the operation ends (UM_FORMAT_COMPLETED), also while
                // a prompt is up. The next 3 s log the modal window and close the completion notification.
                if let v = env["MACRUFUS_DEBUG_DONEAFTER"], let t = Double(v.split(separator: ",").first ?? "") {
                    let status = v.hasSuffix(",error") ? RufusError.rufus(RufusError.writeFault)
                        : v.hasSuffix(",cancelled") ? RufusError.rufus(RufusError.cancelled) : 0
                    func after(_ s: Double, _ f: @escaping @MainActor () -> Void) {
                        RunLoop.main.add(Timer(timeInterval: s, repeats: false) { _ in MainActor.assumeIsolated { f() } }, forMode: .common)
                    }
                    after(t) {
                        guard c.busy == .format else { return }
                        for i in 1...3 {
                            after(Double(i)) {
                                let w = NSApp.modalWindow
                                c.uprintf("[debug] modal window: \(w.map { "'\($0.title)'" } ?? "none"), run loop mode: "
                                          + "\(RunLoop.current.currentMode?.rawValue ?? "?"), CANCEL enabled: \(c.win.closeButton.isEnabled)")
                                (w?.delegate as? NotificationDialog)?.finish(WinID.no.rawValue)
                            }
                        }
                        c.completed(status, message: nil)
                    }
                }
            }
        case "done":
            withImage {
                c.busy = .format
                c.startClock(); c.clockSeconds = 312
                c.completed(0, message: nil)
                c.stopClock(); c.win.statusBar.timer = "00:05:12"
            }
        case "error", "cancelled":
            withImage {
                c.busy = .format
                c.startClock(); c.clockSeconds = 17
                c.win.progress.value = Double(maxProgress) * 0.35
                DispatchQueue.main.async {
                    c.stopClock(); c.win.statusBar.timer = "00:00:17"
                    c.completed(state == "error" ? RufusError.rufus(RufusError.writeFault) : RufusError.rufus(RufusError.cancelled), message: nil)
                }
            }
        case "wue":
            withImage {
                var img = c.ui.img
                img.hasBootmgrEFI = true
                img.winVersion = WinVersion(major: 11, minor: 0, build: 26200)
                var j = FormatJob(device: DeviceIdentity(bsdName: "", size: 0, mediaName: ""))
                DispatchQueue.main.async { _ = c.wue(img: img, job: &j) }
            }
        case "about":
            DispatchQueue.main.async { c.aboutClicked(nil) }
        case "select":
            DispatchQueue.main.async { c.selectClicked(nil) }
        case "license":
            DispatchQueue.main.async { let a = AboutDialog(loc: c.loc); a.license(nil) }
        case "policy":
            DispatchQueue.main.async { c.settingsClicked(nil) }
        case "fido":
            // DOWNLOAD of the SELECT split button: the Fido dialog (MACRUFUS_DEBUG_FIDO walks its stages)
            c.downloadISO()
            if let t = env["MACRUFUS_DEBUG_CANCELAFTER"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + t) { c.cancelOperation() }
            }
        case "checknow":
            // "Check Now" of IDD_UPDATE_POLICY: CheckForUpdates(TRUE)
            c.checkForUpdates(force: true)
        case "firstrun":
            c.settings.set(RufusSettings.Key.updateInterval, Int32(0))
            DispatchQueue.main.async { c.setUpdateCheck() }
        case "log":
            c.uprintf("Found USB device 'Generic Flash Disk USB Device' (058F:6387)")
            DispatchQueue.main.async { c.logClicked(nil) }
        case "lang":
            DispatchQueue.main.async { c.languageClicked(nil) }
        case "selectmenu":
            RunLoop.main.perform { MainActor.assumeIsolated { c.selectDropdown() } }
        case "editmenu":
            // The context menu of the log, with its first word selected (MACRUFUS_DEBUG_EDITMENU=label: of the label
            // edit, which needs a device)
            c.logClicked(nil)
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let label = env["MACRUFUS_DEBUG_EDITMENU"] == "label"
                    let v: NSView = label ? c.win.labelEdit : c.logWin.text
                    if !label { c.logWin.text.setSelectedRange(NSRange(location: 0, length: 8)) }
                    let r = v.window!.convertToScreen(v.convert(v.bounds, to: nil))
                    EditContextMenu.show(for: v, at: NSPoint(x: r.minX + 60, y: r.maxY - 40))
                }
            }
        case "tooltip":
            // MACRUFUS_DEBUG_TOOLTIP=<control>: show that control's tip (device, boot, select, target, start, lang,
            // label, advanced, csm, status)
            let w = c.win!
            let views: [String: NSView] = ["device": w.deviceCombo, "boot": w.bootCombo, "select": w.selectButton, "target": w.targetCombo,
                                           "start": w.startButton, "lang": w.langButton, "label": w.labelEdit, "advanced": w.advDeviceToggle,
                                           "csm": w.csmHelp, "status": w.statusBar]
            let v = views[env["MACRUFUS_DEBUG_TOOLTIP"] ?? "target"] ?? w.targetCombo
            withImage { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { WinToolTip.show(for: v) } }
        case "hash":
            withImage {
                DispatchQueue.main.async {
                    HashDialog(fileName: "win11test.iso", md5: "0123456789abcdef0123456789abcdef", sha1: "0123456789abcdef0123456789abcdef01234567",
                               sha256: String(repeating: "0123456789abcdef", count: 4), sha512: nil, loc: c.loc).runModal(parent: c.win.window)
                }
            }
        case "isohybrid":
            DispatchQueue.main.async {
                let iso = c.loc.msg(36), dd = c.loc.msg(95)
                _ = c.selection(title: c.loc.msg(274, "ISOHybrid"), text: c.loc.msg(275, .s(iso), .s(dd), .s(iso), .s(dd)),
                                choices: [c.loc.msg(276, .s(iso)), c.loc.msg(277, .s(dd))])
            }
        case "badblocks":
            DispatchQueue.main.async { _ = c.notify([.abortRetryIgnore, .iconWarning], c.loc.msg(10), c.loc.msg(12, "disk11", "E:")) }
        case "start":
            // End-to-end run: MACRUFUS_DEBUG_AUTOCONFIRM=1 answers every prompt with its positive button
            withImage {
                if env["MACRUFUS_DEBUG_NONBOOTABLE"] == "1" { c.ui.bootSelectionChanged(index: 0, driveFSName: nil); c.render(relayout: true) }
                // MACRUFUS_DEBUG_DUAL=1: Alt-E (allow_dual_uefi_bios), as the cheat key applies it
                if env["MACRUFUS_DEBUG_DUAL"] == "1" && !c.ui.allowDualUEFIBIOS {
                    c.ui.allowDualUEFIBIOS = true
                    c.ui.setPartitionSchemeAndTargetSystem(onlyTarget: false)
                    c.ui.setFileSystemAndClusterSize(nil)
                    c.render()
                }
                // MACRUFUS_DEBUG_PARTITION=<start of a "Partition scheme" entry>, e.g. MBR;
                // MACRUFUS_DEBUG_IMAGEOPTION=<start of an "Image option" entry>, e.g. Windows To Go
                if let p = env["MACRUFUS_DEBUG_PARTITION"], let i = c.ui.partitionCombo.items.firstIndex(where: { $0.text.hasPrefix(p) }) {
                    c.ui.partitionChanged(index: i); c.render()
                }
                if let o = env["MACRUFUS_DEBUG_IMAGEOPTION"], let i = c.ui.imageOptionCombo.items.firstIndex(where: { $0.text.hasPrefix(o) }) {
                    c.ui.imageOptionChanged(index: i); c.render()
                }
                // MACRUFUS_DEBUG_BOOT=<start of a "Boot selection" entry>, e.g. FreeDOS
                if let b = env["MACRUFUS_DEBUG_BOOT"], let i = c.ui.bootCombo.items.firstIndex(where: { $0.text.hasPrefix(b) }) {
                    c.ui.bootSelectionChanged(index: i, driveFSName: nil); c.render(relayout: true)
                }
                if let fs = env["MACRUFUS_DEBUG_FS"], let i = c.ui.fsCombo.items.firstIndex(where: { $0.text.hasPrefix(fs) }) {
                    c.ui.selectFileSystem(index: i); c.render()
                }
                persistence()
                c.uprintf("[debug] start with: '\(c.ui.bootCombo.curText)', '\(c.ui.partitionCombo.curText)', "
                          + "'\(c.ui.targetCombo.curText)', '\(c.ui.fsCombo.curText)' (of \(c.ui.fsCombo.items.map(\.text)))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { c.startClicked(nil) }
                // MACRUFUS_DEBUG_CANCELAFTER=<seconds>: the user's cancellation, confirmed, while the helper runs
                if let t = env["MACRUFUS_DEBUG_CANCELAFTER"].flatMap(Double.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + t) { c.cancelOperation() }
                }
            }
        case "cancelprompt":
            DispatchQueue.main.async {
                _ = NotificationDialog(type: [.yesNo, .iconWarning], title: c.loc.msg(49), text: c.loc.msg(105), loc: c.loc).runModal(parent: c.win.window)
            }
        case "list":
            DispatchQueue.main.async {
                ListDialog(title: c.loc.msg(130), message: c.loc.msg(132),
                           items: ["/Volumes/WinBox/sources/install.wim", "/Volumes/WinBox/boot/bcd"], loc: c.loc).runModal(parent: c.win.window)
            }
        case "notify":
            DispatchQueue.main.async {
                _ = c.notify([.okCancel, .iconWarning], "Rufus", c.loc.msg(3, .s(c.currentDrive?.displayName ?? "NO_LABEL (Disk 9) [4GB]")))
            }
        default:
            break
        }
        return true
    }

    /// MACRUFUS_DEBUG_DROPDOWN=<combo>[:<item>]: once the state is set up (no scan running), opens that main window
    /// drop-down (device, boot, imageoption, units, partition, target, fs, cluster, passes), optionally with another
    /// item highlighted; MACRUFUS_DEBUG_DROPDOWN_MAX=<n> shows at most n items (to see the scroll bar).
    static func mainCombos(_ c: AppController) -> [String: WinCombo] {
        let w = c.win!
        return ["device": w.deviceCombo, "boot": w.bootCombo, "imageoption": w.imageOptionCombo, "units": w.persistenceUnits,
                "partition": w.partitionCombo, "target": w.targetCombo, "fs": w.fsCombo, "cluster": w.clusterCombo,
                "passes": w.passesCombo]
    }

    static func openDropDown(_ c: AppController, _ env: [String: String]) {
        WinDropList.debugMinVisible = env["MACRUFUS_DEBUG_DROPDOWN_MAX"].flatMap(Int.init)
        guard let spec = env["MACRUFUS_DEBUG_DROPDOWN"] else { return }
        let parts = spec.split(separator: ":").map(String.init)
        let w = c.win!
        let combos = mainCombos(c)
        guard let combo = combos[parts[0]] else { print("[debug] unknown drop-down '\(parts[0])'"); return }
        var tries = 0
        func attempt() {
            tries += 1
            guard c.busy == .none, w.window.isVisible, NSApp.modalWindow == nil else {
                if tries < 150 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { attempt() } }
                return
            }
            w.window.makeFirstResponder(combo)
            combo.openDropList()
            if parts.count > 1, let i = Int(parts[1]) { combo.dropList?.list.setHot(i, scroll: true) }
            if let d = combo.dropList { print("[debug] drop-down \(parts[0]) open, window \(d.panel.windowNumber)"); fflush(stdout) } else { print("[debug] drop-down \(parts[0]) did not open"); fflush(stdout) }
            // Report when it closes, and which modal window is up then (a dialog posted meanwhile closes it)
            var polls = 0
            func watch() {
                polls += 1
                if combo.dropList?.isOpen == true {
                    if polls < 600 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { watch() } }
                    return
                }
                print("[debug] drop-down \(parts[0]) closed, modal window: \(NSApp.modalWindow.map { "'\($0.title)'" } ?? "none")")
                fflush(stdout)
            }
            watch()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { attempt() }
    }

    /// MACRUFUS_DEBUG_KEYS=<key>,<key>,...: once the state is set up (no operation running), sends these keys to
    /// the main window's key handler one after the other, each when no operation runs, and prints the status bar
    /// text and the "List USB Hard Drives" box after each. A key is `[ctrl-][alt-]<character>` (e.g. `ctrl-alt-f`,
    /// `alt-+`), `hdd` (a click on "List USB Hard Drives") or `drop=<path>` (an image dropped on the window).
    static func playKeys(_ c: AppController, _ env: [String: String]) {
        guard let spec = env["MACRUFUS_DEBUG_KEYS"] else { return }
        var keys = spec.split(separator: ",").map(String.init)
        var tries = 0
        func next() {
            guard !keys.isEmpty else { print("[debug] keys done"); fflush(stdout); return }
            tries += 1
            guard c.busy == .none, c.win.window.isVisible, NSApp.modalWindow == nil else {
                if tries < 300 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { next() } }
                return
            }
            let k = keys.removeFirst()
            if k == "hdd" {
                c.win.listUSBHDD.state = c.win.listUSBHDD.state == .on ? .off : .on
                c.controlChanged(c.win.listUSBHDD)
            } else if k.hasPrefix("drop=") {
                _ = c.dropped(String(k.dropFirst(5)))
            } else if k.hasPrefix("wheel="), let n = Int32(k.split(separator: ":").last ?? ""),
                      let v = mainCombos(c)[String(k.dropFirst(6).split(separator: ":")[0])] {
                // wheel=<combo>:<lines>: a mouse wheel turned over a combo (positive: away from the user)
                for _ in 0..<abs(n) {
                    if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: n > 0 ? 1 : -1, wheel2: 0, wheel3: 0),
                       let e = NSEvent(cgEvent: cg) { v.scrollWheel(with: e) }
                }
                print("[debug] \(k): '\(v.titleOfSelectedItem ?? "")', focus \(String(describing: type(of: c.win.window.firstResponder as Any)))")
            } else {
                var flags: NSEvent.ModifierFlags = []
                var ch = Substring(k)
                if ch.hasPrefix("ctrl-") { flags.insert(.control); ch = ch.dropFirst(5) }
                if ch.hasPrefix("alt-") { flags.insert(.option); ch = ch.dropFirst(4) }
                if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.win.window.windowNumber,
                                            context: nil, characters: String(ch), charactersIgnoringModifiers: String(ch),
                                            isARepeat: false, keyCode: 0) {
                    _ = c.handleKey(e)
                }
            }
            print("[debug] key \(k): status '\(c.win.statusBar.text)', List USB Hard Drives: \(c.ui.listUSBHDD.checked ? "on" : "off")")
            fflush(stdout)
            tries = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { next() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { next() }
    }
}
#endif
