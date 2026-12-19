import AppKit
import RufusCore

// IDC_START → BootCheckThread → UM_FORMAT_START → FormatThread (helper) → UM_FORMAT_COMPLETED,
// plus the Save (vhd.c) and Hash (hash.c) toolbar operations.

extension AppController {
    func notify(_ type: MB, _ title: String, _ text: String) -> Int {
        #if DEBUG
        if let r = DebugState.autoAnswer(type, title, text, self) { return r }
        #endif
        return NotificationDialog(type: type, title: title, text: text, loc: loc).runModal(parent: win.window)
    }

    // MARK: IDC_START

    @objc func startClicked(_ s: Any?) {
        guard busy == .none else { return }
        let zero = zeroDrive, fast = fastZeroing
        zeroDrive = false; fastZeroing = false
        guard zero || ui.startEnabled else { return }
        ui.rereadForStart()
        unattendFlags = 0
        ui.enableControls(false, remove: false)
        busy = .precheck
        cancelRequested = false
        win.progress.state = .normal
        win.progress.setMarquee(false)
        win.progress.value = 0
        ui.selectionDefault = ui.bootType
        render()
        var job: FormatJob?
        let result = bootCheck(zero: zero, fast: fast, job: &job)
        if result != .proceed || job == nil { abortedStart(result); return }
        formatStart(job!)
    }

    /// BOOTCHECK_PROCEED / _CANCEL / _DOWNLOAD_ERROR / _GENERAL_ERROR (rufus.c:61-66)
    enum BootCheck { case proceed, cancel, downloadError, error }

    /// BootCheckThread (rufus.c:1501-2042), the checks that exist on macOS.
    func bootCheck(zero: Bool, fast: Bool, job out: inout FormatJob?) -> BootCheck {
        guard let d = currentDrive else { return .cancel }
        var espAlreadyAsked = false     // rufus.c:1514
        var j = FormatJob(device: d.identity)
        j.allowVirtual = d.raw.isVHD   // a disk image the device list showed (Rufus lists VHDs)
        j.zeroDrive = zero; j.fastZeroing = fast
        j.bootType = ui.bootType
        j.partitionStyle = PartitionStyle(rawValue: ui.partitionType) ?? .mbr
        j.targetType = TargetType(rawValue: ui.targetType) ?? .bios
        j.fileSystem = FileSystemType(rawValue: ui.fsType) ?? .fat32
        j.clusterSize = ui.selectedClusterSize
        j.label = ui.label
        j.quickFormat = ui.quickFormat.checked
        j.badBlocksPassIndex = ui.badBlocks.checked ? ui.passesCombo.selected : nil
        j.badBlocksReportFormat = loc.format(11)
        // FormatThread reads the check state alone (format.c:1495, 1922; drive.c:2359): IDC_START has disabled the
        // controls by now. Media validation is the validate_md5sum global (iso.c:1334).
        j.oldBIOSFixes = ui.oldBIOSFixes.checked
        j.uefiMediaValidation = ui.validateMD5sum
        j.extendedLabel = ui.extendedLabel.checked
        // The combo's item data (IMOP_WIN_*), not its index: a .wim image only lists Windows To Go
        let isWinToGo = ui.imageOptions & RufusConst.imopWinToGoBit != 0
            && ui.imageOptionCombo.curData == ImageOption.winToGo.rawValue
        j.imageOption = isWinToGo ? .winToGo : .winStandard
        j.persistenceSize = ui.persistenceSize       // the global persistence_size; used only with HAS_PERSISTENCE
        j.allowDualUEFIBIOS = ui.allowDualUEFIBIOS
        j.forceLargeFAT32 = ui.forceLargeFAT32
        // ReadSetting32(SETTING_USE_EXT_VERSION) at format time (format.c:1778); the helper clamps it to 2…4
        j.extVersion = Int(settings.int32(RufusSettings.Key.useExtVersion))
        // ReadSetting32(SETTING_USE_UDF_VERSION) at format time (format.c:518-519)
        j.udfVersion = Int(settings.int32(RufusSettings.Key.useUdfVersion))
        j.usbDebug = usbDebug
        j.enableNTFSCompression = enableNTFSCompression
        j.preserveTimestamps = preserveTimestamps
        j.useRufusMBR = useRufusMBR
        j.detectFakes = detectFakes
        j.enableFileIndexing = enableFileIndexing
        j.useVDS = ui.useVDS
        j.enableJoliet = scanOpts.enableJoliet
        j.enableRockRidge = scanOpts.enableRockRidge
        j.verify = settings.verifyAfterWrite
        j.archivePath = archivePath   // archive_path: format.c:2031 copies it after any other step
        j.downloadDir = downloadDir
        j.ownerUID = getuid(); j.ownerGID = getgid()
        j.badBlocksLogDir = FileManager.default.homeDirectoryForCurrentUser.path
        // Short FAT names: the code pages of Windows' system locale for the user's region (the helper runs as root)
        let cp = FATNames.CodePages.current
        j.fatCodePages = [cp.oem, cp.ansi]
        // FormatNative() passes SelectedDrive.MediaType to FormatEx()
        j.fixedMedia = d.selectedDriveInfo.fixedMedia
        // SetDOSLocale() runs in the helper as root: the keyboard and code page are the user's, resolved here
        if j.bootType == .freedos || j.bootType == .msdos {
            let l = DOSLocale.forCurrentMac(log: { [weak self] in self?.uprintf($0) })
            j.dosKeyboardLayout = l.keyboard
            j.dosCodePage = l.codePage
        }
        #if DEBUG
        // MACRUFUS_DEBUG_FAILJOB=1: a target the helper cannot open, for the error path
        if ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FAILJOB"] == "1" { j.device.bsdName = "disk999" }
        #endif
        defer { out = j }
        if zero || ui.bootType == .nonBootable { return .proceed }
        if ui.bootType == .image {
            guard let path = ui.imagePath else { return .cancel }
            let img = ui.img
            j.imagePath = path; j.imgReport = img
            // Image located on the target drive
            if let b = RufusDevices.bsdName(ofVolumeAt: path), RufusDevices.physicalWholeDisk(ofBSD: b) == d.bsdName {
                _ = notify([.ok, .iconError], loc.msg(358), loc.msg(359)); return .cancel
            }
            if sizeCheck && img.projectedSize > d.size + 4096 {
                _ = notify([.ok, .iconError], loc.msg(88), loc.msg(89)); return .cancel
            }
            // Display an alert if any of the UEFI bootloaders have been revoked (rufus.c:1544-1557)
            if let alert = img.revokedBootloaderAlert {
                let msg = alert == .ssp ? loc.msg(341, "Error code: 0xc0000428") : loc.msg(340)
                if notify([.okCancel, .iconWarning], loc.msg(338), loc.msg(339, .s(msg))) == WinID.cancel.rawValue { return .cancel }
            }
            if img.isDDBootable {
                if !img.isISO {
                    j.writeAsImage = true
                } else if ui.persistenceSize == 0 {
                    let esp = img.projectedSize < RufusConst.maxISOToESPSize && img.hasRegularEFI && j.partitionStyle == .gpt && j.fileSystem.isFAT
                    let iso = loc.msg(36), dd = loc.msg(95)
                    var choices = [loc.msg(276, .s(iso))]
                    if esp { choices.append(loc.msg(277, "ISO → ESP")) }
                    choices.append(loc.msg(277, .s(dd)))
                    let r = selection(title: loc.msg(274, "ISOHybrid"), text: loc.msg(275, .s(iso), .s(dd), .s(iso), .s(dd)), choices: choices)
                    if r < 0 { return .cancel }
                    if esp { j.writeAsESP = r & 2 != 0; j.writeAsImage = r & 4 != 0; espAlreadyAsked = true }
                    else { j.writeAsImage = r & 2 != 0 }
                }
            }
            if j.writeAsImage { return .proceed }
            if isWinToGo {
                if j.fileSystem != .ntfs {
                    // Windows To Go only works for NTFS
                    _ = notify([.ok, .iconError], loc.msg(92), loc.msg(97, "Windows To Go")); return .cancel
                }
                // MSG_190/MSG_198 (removable GPT drive) only concerns Windows hosts older than 10 1703
                var wimg = img
                switch setWinToGoIndex(img: &wimg, job: &j, removable: d.raw.removable) {
                case -1:
                    _ = notify([.ok, .iconError], loc.msg(291), loc.msg(73)); return .cancel
                case -2:
                    return .cancel
                default: break
                }
                j.imgReport = wimg
                if wimg.hasBootmgrEFI && wimg.winVersion.major >= 10 {
                    guard wueWinToGo(img: wimg, job: &j) else { return .cancel }
                }
            } else if j.targetType == .uefi && !img.isEFIBootable {
                _ = notify([.ok, .iconError], loc.msg(90), loc.msg(91)); return .cancel
            }
            if j.targetType == .bios && !isWinToGo,
               let e = img.biosTargetError(fileSystem: j.fileSystem, allowDualUEFIBIOS: ui.allowDualUEFIBIOS) {
                // Incompatible FS and ISO (MSG_096), or KolibriOS on FAT16 (MSG_189)
                _ = notify([.ok, .iconError], loc.msg(e.title), loc.msg(e.text)); return .cancel
            }
            if j.fileSystem.isFAT && img.has4GBFile != 0 && img.has4GBFile != 0x11 {
                _ = notify([.ok, .iconError], loc.msg(99), loc.msg(100)); return .cancel
            }
            if img.hasBootmgrEFI && img.winVersion.major >= 10 && j.imageOption != .winToGo {
                if img.hasPantherUnattend {
                    uprintf("NOTICE: A '/sources/$OEM$/$$/Panther/unattend.xml' was detected on the ISO.")
                    uprintf("As a result, the 'Windows User Experience dialog' will not be displayed.")
                } else {
                    guard wue(img: img, job: &j) else { return .cancel }
                }
            }
            if !espAlreadyAsked && img.projectedSize < RufusConst.maxISOToESPSize && img.hasRegularEFI && j.partitionStyle == .gpt && j.fileSystem.isFAT {
                let r = selection(title: loc.msg(274, "ESP"), text: loc.msg(310), choices: [loc.msg(276, .s(loc.msg(36))), loc.msg(277, "ISO → ESP")])
                if r < 0 { return .cancel }
                j.writeAsESP = r & 2 != 0
            }
        }
        // Syslinux / GRUB / Grub4DOS / MS-DOS downloads (BootCheckThread's download section)
        switch BootDownloads.check(job: j, downloadDir: downloadDir, sizeCheck: sizeCheck, ui: BootCheckBridge(self)) {
        case .proceed: return .proceed
        case .cancel: return .cancel
        case .downloadError: return .downloadError
        case .error: return .error
        }
    }

    func selection(title: String, text: String, choices: [String], options: SelectionDialog.Options = .init()) -> Int {
        #if DEBUG
        if DebugState.autoconfirm {
            // MACRUFUS_DEBUG_CHOICE=<n|last>: that choice (1-based) instead of the first, e.g. DD in the ISOHybrid prompt
            let env = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_CHOICE"]
            let n = env == "last" ? choices.count : min(max(Int(env ?? "") ?? 1, 1), choices.count)
            uprintf("[debug] auto-selected choice \(n) of '\(title)': \(choices[n - 1])")
            return 1 << (n - 1)
        }
        #endif
        return SelectionDialog(title: title, message: text, choices: choices, options: options, loc: loc).runModal(parent: win.window)
    }

    /// The WUE dialog, normal install path (rufus.c:1703-1775).
    func wue(img: ImgReport, job j: inout FormatJob) -> Bool {
        let win11 = img.hasBootmgrEFI && img.winVersion.major >= 11
        var rows: [(msg: Int, tip: Int, bit: Int)] = []
        if win11 { rows.append((329, 360, 0x0001)) }
        if img.winVersion.build >= 22500 { rows.append((330, 361, 0x0004)) }
        rows.append((333, 364, 0x0040))
        rows.append((334, 365, 0x0020))
        rows.append((331, 362, 0x0008))
        if win11 { rows.append((355, 371, 0x0800)) }
        if win11 { rows.append((335, 366, 0x0080)) }
        if win11 { rows.append((324, 370, 0x1000)) }
        if win11 && img.winVersion.build >= 26200 { rows.append((350, 368, 0x0200)); rows.append((323, 369, 0x0400)) }
        if expertMode { rows.append((346, 367, 0x0100)) }
        var o = SelectionDialog.Options()
        o.checkboxes = true
        o.tooltips = rows.map { loc.msg($0.tip) }
        for (i, r) in rows.enumerated() where Int(wueMask) & r.bit != 0 { o.mask |= 1 << i }
        o.usernameIndex = (rows.firstIndex { $0.bit == 0x0040 } ?? -1) + 1
        o.username = NSUserName().isEmpty ? "User" : NSUserName()     // GetUserNameU(), else "User" (stdlg.c)
        var editions: [(String, Int)] = []
        if win11, let silent = rows.firstIndex(where: { $0.bit == 0x0800 }) {
            o.editionIndex = silent + 1
            editions = getEditions(img: img, job: &j)      // stdlg.c:954-955
            o.editions = editions
            o.editionSelected = 1                // quirk: unattend_edition_index starts at 1 (second row)
            o.silentRows = (o.usernameIndex, (rows.firstIndex { $0.bit == 0x0020 } ?? 0) + 1,
                            (rows.firstIndex { $0.bit == 0x0008 } ?? 0) + 1, silent + 1)
        }
        let d = SelectionDialog(title: loc.msg(327), message: loc.msg(328), choices: rows.map { loc.msg($0.msg) }, options: o, loc: loc)
        d.onOK = { [weak self] dlg in
            guard let self, let s = o.silentRows else { return true }
            let b = dlg.buttons[s.silent - 1]
            guard !b.isHidden && b.state == .on else { return true }
            var c = SelectionDialog.Options(); c.checkboxes = true; c.needsAllToProceed = true; c.warningIcon = true
            let r = SelectionDialog(title: "Rufus", message: self.loc.msg(356), choices: [self.loc.msg(372), self.loc.msg(373), self.loc.msg(374)],
                                    options: c, loc: self.loc).runModal(parent: dlg.panel)
            return r == 7
        }
        #if DEBUG
        let r = DebugState.wueAnswer(rows: rows.map(\.bit), dialog: d, self) ?? d.runModal(parent: win.window)
        #else
        let r = d.runModal(parent: win.window)
        #endif
        guard r >= 0 else { return false }
        var flags = 0
        var displayed = 0
        for (i, row) in rows.enumerated() {
            displayed |= row.bit
            if r & (1 << i) != 0 { flags |= row.bit }
        }
        wueMask = (wueMask & ~UInt32(displayed)) | UInt32(flags)
        settings.saveWUEMask(wueMask)
        unattendFlags = flags
        j.unattendFlags = flags
        j.appendSilent = flags & WUE.silentInstall.rawValue != 0   // append_silent (rufus.c:1768)
        let username = d.usernameField?.stringValue ?? ""
        // ComboBox_GetCurItemData() (stdlg.c:1136): CB_ERR (-1) when nothing is selected, as with a single edition
        if let p = d.editionCombo {
            let sel = p.indexOfSelectedItem
            j.wimIndex = sel >= 0 && sel < editions.count ? editions[sel].1 : -1
        }
        let imagePath = j.imagePath ?? ""
        j.unattendXML = Unattend.create(arch: Unattend.efiArch(img.hasEFI), flags: WUE(rawValue: flags), username: username,
                                        editionIndex: j.wimIndex,
                                        uiLanguage: { Unattend.uiLanguage(imagePath: imagePath, log: { [weak self] in self?.uprintf($0) }) },
                                        locale: LocaleDetector.current(), log: { [weak self] in self?.uprintf($0) })
        return true
    }

    /// wue.c GetEditions(): the editions of the install image, as (name, INDEX), after asking which install image to
    /// use when there are several. Empty on error or when the user cancelled.
    func getEditions(img: ImgReport, job j: inout FormatJob) -> [(String, Int)] {
        guard let path = j.imagePath else { return [] }
        func log2(_ v: Int) -> Int { v <= 0 ? -2 : Int.bitWidth - 1 - v.leadingZeroBitCount }
        // If we have multiple windows install images, ask the user the one to use
        var wininst = j.wininstSelection
        if img.wininstIndex > 1 {
            let choices = img.wininstPath.prefix(Int(img.wininstIndex)).map { String($0.dropFirst(2)) }
            wininst = log2(selection(title: loc.msg(130), text: loc.msg(131), choices: choices))
            if wininst < 0 { return [] }
            if wininst >= 4 { wininst = 0 }        // MAX_WININST
        }
        j.wininstSelection = wininst
        guard img.isWindowsImg || wininst < img.wininstPath.count else { return [] }
        let res = img.isWindowsImg ? WimReader.info(path: path)
            : WimReader.info(image: path, path: "/" + String(img.wininstPath[wininst].dropFirst(3)), mask: ISOExtension.all)
        let xml: WimXML
        switch res {
        case .failure(let e): uprintf("Could not open WIM: \(e.code)"); return []
        case .success(let w):
            guard let x = WimXML(w.xml) else { uprintf("Could not parse WIM XML"); return [] }
            xml = x
        }
        // MacRufus deviation: there is no host Windows edition to match (GetEditionName()), so the preselected
        // edition stays unattend_edition_index's initial value
        var nonStandard = false
        var out: [(String, Int)] = []
        for (n, i) in xml.images.enumerated() {
            // Some people are apparently creating *unofficial* Windows ISOs that don't have DISPLAYNAME elements.
            // If we are parsing such an ISO, try to fall back to using DESCRIPTION.
            if let s = i.displayName { out.append((s, i.index)); continue }
            if let s = i.description { out.append((s, i.index)) } else {
                uprintf("WARNING: Could not find a description for image index \(n + 1)")
                out.append(("Unknown Windows Version", i.index))
            }
            nonStandard = true
        }
        if nonStandard { uprintf("WARNING: Nonstandard Windows image (missing <DISPLAYNAME> entries)") }
        return out
    }

    /// wue.c SetWinToGoIndex(): which install image (several install.wim) and which edition to apply. Returns the
    /// WIM image index, -1 on error, -2 if the user cancelled. The edition's version replaces img.winVersion
    /// (PopulateWindowsVersionFromXml()).
    func setWinToGoIndex(img: inout ImgReport, job j: inout FormatJob, removable: Bool) -> Int {
        guard j.fileSystem == .ntfs, let path = j.imagePath else { return -1 }
        func log2(_ v: Int) -> Int { v <= 0 ? -2 : Int.bitWidth - 1 - v.leadingZeroBitCount }
        // If we have multiple windows install images, ask the user the one to use
        var wininst = 0
        if img.wininstIndex > 1 {
            let choices = img.wininstPath.prefix(Int(img.wininstIndex)).map { String($0.dropFirst(2)) }
            wininst = log2(selection(title: loc.msg(130), text: loc.msg(131), choices: choices))
            if wininst < 0 { return -2 }
            if wininst >= 4 { wininst = 0 }        // MAX_WININST
        }
        j.wininstSelection = wininst
        let res = img.isWindowsImg ? WimReader.info(path: path)
            : WimReader.info(image: path, path: "/" + String(img.wininstPath[wininst].dropFirst(3)), mask: ISOExtension.all)
        let xml: WimXML
        switch res {
        case .failure(let e): uprintf("Could not open WIM: \(e.code)"); return -1
        case .success(let w):
            guard let x = WimXML(w.xml) else { uprintf("Could not parse WIM XML"); return -1 }
            xml = x
        }
        // MacRufus deviation: there is no host Windows edition to match (GetEditionName()), so the preselected
        // edition stays unattend_edition_index's initial value
        let editionIndex = 1
        var nonStandard = false
        var choices: [String] = []
        for (n, i) in xml.images.enumerated() {
            if let s = i.displayName { choices.append(s); continue }
            if let s = i.description { choices.append(s) } else {
                uprintf("WARNING: Could not find a description for image index \(n + 1)")
                choices.append("Unknown Windows Version")
            }
            nonStandard = true
        }
        if nonStandard { uprintf("WARNING: Nonstandard Windows image (missing <DISPLAYNAME> entries)") }
        var i = xml.images.count
        if i > 1 {
            var o = SelectionDialog.Options()
            o.mask = 1 << editionIndex
            i = log2(selection(title: loc.msg(291), text: loc.msg(292), choices: choices, options: o)) + 1
        }
        var index: Int
        if i < 0 { index = -2 } else if i == 0 { index = 1 } else { index = xml.images[i - 1].index }
        if i > 0 {
            img.winVersion = xml.windowsVersion(index: i - 1)
            if img.winVersion.major == 0 || img.winVersion.build == 0 {
                uprintf("WARNING: Could not obtain version information from XML index (Nonstandard Windows image?)")
            }
            uprintf("Will use '\(choices[i - 1])' (Build: \(img.winVersion.build), Index \(index)) for Windows To Go")
            // Need Windows 10 Creator Update or later for boot on REMOVABLE to work
            if img.winVersion.build < 15000 && removable {
                if notify([.yesNo, .iconWarning], loc.msg(190), loc.msg(98)) != WinID.yes.rawValue { index = -2 }
            }
            // Display a notice about WppRecorder.sys for 1809 ISOs
            if img.winVersion.build == 17763 {
                let url = "https://github.com/pbatard/rufus/wiki/FAQ#bsods-with-windows-to-go-drives-created-from-windows-10-1809-isos"
                #if DEBUG
                if DebugState.autoAnswer([.close, .iconInfo], loc.msg(128, "Windows To Go"), loc.msg(133), self) == nil {
                    _ = NotificationDialog(type: [.close, .iconInfo], title: loc.msg(128, "Windows To Go"), text: loc.msg(133), loc: loc,
                                           moreInfo: { NSWorkspace.shared.open(URL(string: url)!) }).runModal(parent: win.window)
                }
                #else
                _ = NotificationDialog(type: [.close, .iconInfo], title: loc.msg(128, "Windows To Go"), text: loc.msg(133), loc: loc,
                                       moreInfo: { NSWorkspace.shared.open(URL(string: url)!) }).runModal(parent: win.window)
                #endif
            }
        }
        j.winToGoIndex = index
        return index
    }

    /// The WUE dialog for Windows To Go (rufus.c:1624-1676): CreateUnattendXml(arch, flags | UNATTEND_WINDOWS_TO_GO)
    func wueWinToGo(img: ImgReport, job j: inout FormatJob) -> Bool {
        let win11 = img.hasBootmgrEFI && img.winVersion.major >= 11
        var rows: [(msg: Int, tip: Int, bit: Int)] = [(332, 363, 0x0010)]
        if img.winVersion.build >= 22500 { rows.append((330, 361, 0x0004)) }
        rows.append((333, 364, 0x0040))
        rows.append((334, 365, 0x0020))
        rows.append((331, 362, 0x0008))
        if win11 {
            rows.append((324, 370, 0x1000))
            // bcdboot_supports_ex: MacRufus' bcdboot handles /bootex
            if img.winVersion.build >= 26200 { rows.append((350, 368, 0x0200)) }
        }
        if expertMode { rows.append((346, 367, 0x0100)) }
        var o = SelectionDialog.Options()
        o.checkboxes = true
        o.tooltips = rows.map { loc.msg($0.tip) }
        for (i, r) in rows.enumerated() where Int(wueMask) & r.bit != 0 { o.mask |= 1 << i }
        o.usernameIndex = (rows.firstIndex { $0.bit == 0x0040 } ?? -1) + 1
        o.username = NSUserName().isEmpty ? "User" : NSUserName()
        let d = SelectionDialog(title: loc.msg(327), message: loc.msg(328), choices: rows.map { loc.msg($0.msg) }, options: o, loc: loc)
        #if DEBUG
        let r = DebugState.wueAnswer(rows: rows.map(\.bit), dialog: d, self) ?? d.runModal(parent: win.window)
        #else
        let r = d.runModal(parent: win.window)
        #endif
        guard r >= 0 else { return false }
        var flags = 0, displayed = 0
        for (i, row) in rows.enumerated() {
            displayed |= row.bit
            if r & (1 << i) != 0 { flags |= row.bit }
        }
        wueMask = (wueMask & ~UInt32(displayed)) | UInt32(flags)
        settings.saveWUEMask(wueMask)
        unattendFlags = flags
        j.unattendFlags = flags
        j.appendSilent = flags & WUE.silentInstall.rawValue != 0   // append_silent (rufus.c:1768)
        let username = d.usernameField?.stringValue ?? ""
        let imagePath = j.imagePath ?? ""
        // CreateUnattendXml(arch, i | UNATTEND_WINDOWS_TO_GO) (rufus.c:1682): the flags are never 0, so the answer
        // file exists even when no option is selected
        j.unattendXML = Unattend.create(arch: Unattend.efiArch(img.hasEFI), flags: WUE(rawValue: flags | 0x10000), username: username,
                                        editionIndex: j.winToGoIndex,
                                        uiLanguage: { Unattend.uiLanguage(imagePath: imagePath, log: { [weak self] in self?.uprintf($0) }) },
                                        locale: LocaleDetector.current(), log: { [weak self] in self?.uprintf($0) })
        return true
    }

    /// aborted_start (rufus.c:3157-3173)
    func abortedStart(_ r: BootCheck) {
        // SendMessage(UM_MEDIA_CHANGE) before EnableControls(TRUE, FALSE): as in Rufus, op_in_progress is still set,
        // so the event stays queued for the next hot-plug event (an error below refreshes the devices anyway)
        if queuedHotplugEvent { deviceChangeNotified() }
        if r == .cancel || r == .proceed {
            busy = .none
            printStatus(loc.msg(devices.count == 1 ? 208 : 209, .i(Int64(devices.count))))
            printStatus(loc.msg(41), timeoutMs: 5000)
            ui.enableControls(true, remove: false)
            render()
            return
        }
        // ErrorStatus = RUFUS_ERROR(DOWNLOAD_ERROR ? APPERR(ERROR_CANT_DOWNLOAD) : ERROR_GEN_FAILURE), then the
        // UM_FORMAT_COMPLETED code with a non-zero wParam (so GetDevices runs)
        completed(r == .downloadError ? RufusError.app(RufusError.cantDownload) : RufusError.rufus(RufusError.genFailure),
                  message: nil, refreshDevices: true)
    }

    /// UM_FORMAT_START (rufus.c:3093-3174)
    func formatStart(_ job: FormatJob) {
        guard let d = currentDrive else { abortedStart(.cancel); return }
        let devText = d.displayName
        // rufus.c:3100: for every operation, zeroing and DD images included
        if job.partitionStyle == .mbr && d.size > 2 * TB {
            let lost = ui.sizeToHumanReadable(d.size - 2 * TB, fakeUnits: false)
            if notify([.yesNo, .iconWarning], loc.msg(128, "MBR"), loc.msg(134, .s(lost))) != WinID.yes.rawValue { abortedStart(.cancel); return }
        }
        if !job.zeroDrive && job.fileSystem == .udf {
            // Display a warning about UDF formatting times (rufus.c:3106-3117)
            let dur = RufusFormat.udfDuration(diskSize: d.size)
            if dur != (0, 0) { _ = notify([.ok, .iconInfo], loc.msg(113), loc.msg(112, .i(Int64(dur.mins)), .i(Int64(dur.secs)))) }
        }
        printStatus(loc.msg(278))
        printStatus(loc.msg(142))
        if notify([.okCancel, .iconWarning], "Rufus", loc.msg(3, .s(devText))) != WinID.ok.rawValue || cancelRequested { abortedStart(.cancel); return }
        if d.raw.partitions.filter(\.counted).count > 1 {     // rufus.c:3134, zeroing included
            if notify([.okCancel, .iconWarning], loc.msg(94), loc.msg(93)) != WinID.ok.rawValue { abortedStart(.cancel); return }
        }
        if !job.zeroDrive && job.bootType != .nonBootable && d.raw.blockSize != 512 {
            if notify([.okCancel, .iconWarning], loc.msg(197), loc.msg(196, .i(Int64(d.raw.blockSize)))) != WinID.ok.rawValue { abortedStart(.cancel); return }
        }
        var p = ProgressInit()
        p.onlyFormat = job.zeroDrive || job.writeAsImage
        p.badBlocks = job.badBlocksPassIndex != nil
        p.bootType = job.bootType
        p.selectionDefault = ui.selectionDefault
        p.imgIsISO = ui.img.isISO || ui.img.isWindowsImg
        p.imgHasWindows = ui.img.hasWindows
        p.hasUnattend = job.unattendXML != nil
        p.imageOptionIsWinToGo = job.imageOption == .winToGo
        p.fileSystem = job.fileSystem.rawValue
        p.quickFormat = job.quickFormat
        p.persistenceSize = job.persistenceSize
        p.diskSize = d.size
        p.forceLargeFAT32 = ui.forceLargeFAT32
        p.useVDS = job.useVDS
        p.archive = archivePath != nil
        slots = ProgressSlots(p)
        uprintf("\nFormat operation started")
        run(job, kind: .format)
    }

    // MARK: Running the helper

    func run(_ job: FormatJob, kind: Busy) {
        var job = job
        job.sizeUnits = loc.sizeUnits
        busy = kind
        cancelRequested = false
        privacyDenial = nil
        ui.opInProgress = true
        ui.enableControls(false, remove: false)
        ui.closeIsCancel = true
        win.progress.value = 0
        win.progress.state = .normal
        win.progress.text = ""
        // PrintInfoDebug(0, MSG_225) opens FormatThread (format.c:1505) and OpticalDiscSaveImageThread (iso.c:2121).
        // MacRufus deviation: the helper only starts after the administrator prompt, so the GUI shows it first, while
        // macOS asks for the password; the helper repeats it once it runs.
        if kind == .format || (kind == .save && job.saveImageType == .opticalISO) {
            win.progress.text = loc.render(id: "MSG_225", args: [])
        }
        lastInfoID = nil; lastInfoMsg = nil
        render()
        startClock()
        win.window.makeFirstResponder(win.closeButton)
        let direct = job.allowVirtual && virtualWithoutRoot
        do {
            let r = try HelperRunner(job: job, direct: direct)
            runner = r
            r.onMessage = { [weak self] m in self?.handle(m) }
            r.onExit = { [weak self] in self?.helperExited($0) }
            try r.start(prompt: loc.extra("admin_prompt"))
        } catch {
            runner = nil
            uprintf("Could not start the helper: \(error)")
            var message: String?
            if let p = error as? AppLocation.Problem {
                if case .replaced = p { message = loc.extra("err_app_replaced") } else { message = loc.extra("err_app_gone") }
            }
            completed(RufusError.rufus(RufusError.cantStartThread | RufusError.applicationErrorMask), message: message)
        }
    }

    func handle(_ m: HelperMessage) {
        switch m.t {
        case .log:
            if m.id == "raw" { uprintf(m.msg ?? "", newline: false) }
            else if let id = m.id, id.hasPrefix("macrufus:") { uprintf(loc.render(id: id, args: m.args ?? [])) }
            else { uprintf(m.msg ?? "") }
        case .status:
            let s = m.id.map { loc.render(id: $0, args: m.args ?? []) } ?? (m.msg ?? "")
            printStatus(s, timeoutMs: m.timeoutMs ?? 0)
        case .info:
            lastInfoID = nil; lastInfoMsg = nil
            let text = m.id.map { loc.render(id: $0, args: m.args ?? []) } ?? (m.msg ?? "")
            // PrintInfo(3500, …) is shown for that long (badblocks.c:343); a PrintInfo(0, …) waits behind it
            if let ms = m.timeoutMs, ms > 0 { printInfo(text, timeoutMs: ms) } else { printInfo(text) }
            if m.debug == true, let id = m.id { uprintf(loc.renderEnglish(id: id, args: m.args ?? [])) }
        case .progress:
            if let op = m.op, let v = slots.update(op: op, percent: Float(m.percent ?? -1)) { win.progress.value = Double(v) }
            updateDock()
        case .progressInfo:
            let now = AppController.tickCount64()
            let processed = m.processed ?? 0, total = m.total ?? 0
            if processed == 0 || lastInfoKey != (m.id ?? m.msg ?? "") {
                pinfo.initialize(now: now, total: total, noAltMode: false)
                lastInfoKey = m.id ?? m.msg ?? ""
            }
            lastInfoID = m.id; lastInfoMsg = m.msg
            let o = pinfo.update(now: now, processed: processed, total: total, mode: textMode, hasMessage: true,
                                 sizeString: { [loc] in loc.sizeToHumanReadable($0, copyToLog: false, fakeUnits: false) })
            if o.refreshBar {
                if let op = m.op, op >= 0, let v = slots.update(op: op, percent: Float(o.percent)) { win.progress.value = Double(v) }
                else if (m.op ?? opNoop) < 0 { win.progress.value = o.percent * Double(maxProgress) / 100 }
                updateDock()
            }
            if let t = o.text { win.progress.text = progressText(t) }
        case .ask:
            askQuestion(m)
        case .label:
            if let l = m.msg { ui.label = l; win.labelEdit.stringValue = l }
        case .setting:
            helperSetting(m.id, m.msg)
        case .privacy:
            if privacyDenial == nil, let a = m.id.flatMap(PrivacyArea.init(rawValue:)), let p = m.msg { privacyDenial = (a, p) }
        case .done:
            break   // the code is taken by HelperRunner (onExit)
        }
    }

    func progressText(_ data: String) -> String {
        if let id = lastInfoID { return loc.render(id: id, args: [data]) }
        if let s = lastInfoMsg, !s.isEmpty { return "\(s): \(data)" }
        return data
    }

    /// Lone-Alt cycling redraws immediately with the new mode.
    func refreshProgressText() {
        guard busy == .format || busy == .save || busy == .hash else { return }
        let now = AppController.tickCount64()
        let o = pinfo.update(now: now, processed: pinfo.processedBytes, total: pinfo.totalBytes, mode: textMode, hasMessage: true, force: true,
                             sizeString: { [loc] in loc.sizeToHumanReadable($0, copyToLog: false, fakeUnits: false) })
        if let t = o.text { win.progress.text = progressText(t) }
    }

    func askQuestion(_ m: HelperMessage) {
        let args = m.args ?? []
        let kind = args.first ?? "ok"
        let title = args.count > 1 ? loc.render(id: args[1], args: []) : "Rufus"
        let text = loc.render(id: m.id ?? "", args: Array(args.dropFirst(2)))
        let type: MB
        switch kind {
        case "abortretryignore": type = [.abortRetryIgnore, .iconWarning]
        case "yesno": type = [.yesNo, .iconWarning]
        case "yesnocancel": type = [.yesNoCancel, .iconWarning]
        case "okcancel": type = [.okCancel, .iconWarning]
        default: type = [.ok, .iconInfo]
        }
        let r = notify(type, title, text)
        let word: String
        switch WinID(rawValue: r) {
        case .abort: word = "abort"
        case .retry: word = "retry"
        case .ignore: word = "ignore"
        case .yes: word = "yes"
        case .no: word = kind == "close" ? "ok" : "no"
        case .cancel: word = "cancel"
        default: word = "ok"
        }
        runner?.answer(word)
    }

    func updateDock() {
        let f = win.progress.value / Double(maxProgress)
        let tile = NSApp.dockTile
        if f <= 0 || f >= 1 { tile.badgeLabel = nil } else { tile.badgeLabel = "\(Int(f * 100))%" }
    }

    func helperExited(_ e: HelperExit) {
        runner = nil
        switch e {
        case .done(let c):
            // rufus.c:2349 sets ErrorStatus = RUFUS_ERROR(ERROR_CANCELLED) once the cancel is confirmed, and nothing
            // replaces it: a helper that finished before it saw the cancel (or never started) still reports it
            // MacRufus: a failure macOS' privacy protection caused says what to allow instead of StrError()
            completed(cancelRequested ? RufusError.rufus(RufusError.cancelled) : c,
                      message: privacyDenial.map { PrivacyAccess.message($0.area, path: $0.path, loc: loc) })
        case .authorizationCancelled:
            uprintf("Administrator authorization cancelled")
            completed(RufusError.rufus(RufusError.cancelled), message: loc.extra("err_auth"))
        case .failed(let status, let stderr):
            uprintf("Helper exited with status \(status): \(stderr)")
            completed(RufusError.rufus(RufusError.genFailure), message: loc.helperCrash(status: status, stderr: stderr))
        }
    }

    /// UM_FORMAT_COMPLETED (rufus.c:3175-3260). `message` replaces StrError() for the MacRufus-only failures
    /// (administrator prompt refused, helper crashed).
    func completed(_ status: UInt32, message: String?, refreshDevices: Bool = false) {
        let kind = busy
        busy = .none
        ui.opInProgress = false
        // KillTimer(TID_APP_TIMER): the status bar keeps the elapsed time
        stopClock()
        // Close the cancel MessageBox if active, and re-enable CANCEL (rufus.c:3184-3187)
        cancelPrompt?.finish(WinID.no.rawValue)
        cancelPrompt = nil
        win.closeButton.isEnabled = true
        ui.closeIsCancel = false
        ui.enableControls(true, remove: false)
        NSApp.dockTile.badgeLabel = nil
        if kind == .toggle {
            // Alt-P runs in Rufus' UI thread: no completion message, then the device list follows the port reset
            win.progress.value = 0
            win.progress.text = ""
            getDevices(keep: currentDrive?.bsdName)
            render()
            return
        }
        // if (wParam && !save_image) { uprintf("\r\n"); GetDevices(DeviceNum); } (wParam is FALSE for the hash thread)
        if kind == .format || refreshDevices { uprintf(""); getDevices(keep: currentDrive?.bsdName) }
        render()
        if !RufusError.isError(status) {
            win.progress.state = .normal
            win.progress.value = Double(maxProgress)
            printInfo(loc.msg(210))
            NSSound.beep()
            NSApp.requestUserAttention(.informationalRequest)
        } else if Localization.isCancelled(status) {
            win.progress.state = .paused
            printInfo(loc.msg(211))
            _ = notify([.close, .iconInfo], loc.msg(211), loc.msg(41))
        } else {
            win.progress.state = .error
            printInfo(loc.msg(212))
            NSSound.beep()
            NSApp.requestUserAttention(.criticalRequest)
            // GetProcessSearch() + ListDialog(MSG_042, MSG_055) has no macOS counterpart here: the helper unmounts
            // the volumes itself and reports a busy device as an error code.
            _ = notify([.close, .iconError], loc.msg(42), loc.msg(43, .s(message ?? loc.strError(status))))
        }
    }

    /// format_thread != NULL: the helper (format, save) or the hash thread runs
    var formatThreadRunning: Bool { busy == .format || busy == .save || busy == .hash }

    /// IDCANCEL during an operation (rufus.c:2342-2369)
    func cancelOperation() {
        win.closeButton.isEnabled = false
        if formatThreadRunning {
            // no_confirmation_on_cancel is only set for the hash thread
            let r: Int
            if busy == .hash { r = WinID.yes.rawValue } else {
                #if DEBUG
                let auto = DebugState.autoAnswer([.yesNo, .iconWarning], loc.msg(49), loc.msg(105), self)
                #else
                let auto: Int? = nil
                #endif
                if let a = auto { r = a } else {
                    let d = NotificationDialog(type: [.yesNo, .iconWarning], title: loc.msg(49), text: loc.msg(105), loc: loc)
                    cancelPrompt = d
                    r = d.runModal(parent: win.window)
                    cancelPrompt = nil
                }
            }
            if r == WinID.yes.rawValue {
                // Operation may have completed in the meantime; CANCEL stays disabled until UM_FORMAT_COMPLETED
                if formatThreadRunning {
                    cancelRequested = true
                    if busy == .hash { hashCancelFlag = true }
                    printInfo(loc.msg(201))
                    uprintf("Cancelling")
                    runner?.cancel()
                }
            } else {
                win.closeButton.isEnabled = true
            }
            return
        }
        // op_in_progress: the user might be trying to cancel during preliminary checks, the image scan or the ISO
        // download
        if busy == .scan {
            scanCancel?.set()
        } else if busy == .download {
            AppController.downloadErrorStatus = RufusError.rufus(RufusError.cancelled)
            AppController.downloadCancel = true
        } else {
            cancelRequested = true
        }
        printInfo(loc.msg(201))
        win.closeButton.isEnabled = true
    }

    // MARK: Save drive image (vhd.c SaveImage)

    @objc func saveClicked(_ s: Any?) {
        guard busy == .none, let d = currentDrive else { return }
        // vhd.c SaveImage(): img_ext descriptions MSG_343, MSG_342, MSG_344, MSG_036
        var types: [(String, String, SaveImageType)] = [("vhd", loc.msg(343), .vhd), ("vhdx", loc.msg(342), .vhdx)]
        // FFU support requires GPT (has_ffu_support is always TRUE: the helper writes FFU itself)
        if d.raw.partitionStyle == 1 { types.append(("ffu", loc.msg(344), .ffu)) }
        if d.raw.partitions.contains(where: { $0.mountPoint != nil }) { types.append(("iso", loc.msg(36), .iso)) }
        let pref = settings.string(RufusSettings.Key.preferredSaveImageType)
        var sel = types.firstIndex { $0.0 == pref } ?? 1
        let p = NSSavePanel()
        p.nameFieldStringValue = d.label + "." + types[sel].0
        let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 26))
        for t in types { pop.addItem(withTitle: "\(t.1) (*.\(t.0))") }
        pop.selectItem(at: sel)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 34)); pop.frame.origin = NSPoint(x: 10, y: 4); box.addSubview(pop)
        p.accessoryView = box
        p.allowedContentTypes = types.compactMap { UTType(filenameExtension: $0.0) }
        p.allowsOtherFileTypes = true
        let saver = SaveTypeObserver(panel: p, popup: pop, exts: types.map(\.0))
        guard p.runModal() == .OK, let u = p.url else {
            _ = saver
            // A cancelled file dialog makes SaveImage() fail with ErrorStatus = ERROR_CANCELLED (vhd.c:630-633), so
            // IDC_SAVE logs its failure (rufus.c:2741-2747) and gives the full "cancelled" completion
            uprintf("Unable to start image save thread")
            busy = .save
            completed(RufusError.rufus(RufusError.cancelled), message: nil)
            return
        }
        // The type is the last extension of img_ext that the path contains (vhd.c:634-642)
        var i = types.count
        while i > 0 && !u.path.contains("." + types[i - 1].0) { i -= 1 }
        if i == 0 {
            uprintf("WARNING: Can not determine image type from extension - Saving to uncompressed VHD.")
            sel = 0
        } else {
            sel = i - 1
            settings.set(RufusSettings.Key.preferredSaveImageType, types[sel].0)
        }
        var j = FormatJob(device: d.identity)
        j.allowVirtual = d.raw.isVHD   // a disk image the device list showed (Rufus lists VHDs)
        j.saveImagePath = u.path
        j.saveImageType = types[sel].2
        j.label = d.label   // FfuSaveImageThread: /Name:"<GetDriveLabel()>"
        j.ownerUID = getuid(); j.ownerGID = getgid()
        var pi = ProgressInit()
        pi.onlyFormat = true      // InitProgress(TRUE) (vhd.c:691)
        slots = ProgressSlots(pi)
        run(j, kind: .save)
    }

    // MARK: Checksum (hash.c)

    @objc func hashClicked(_ s: Any?) {
        guard busy == .none, let path = ui.imagePath else { return }
        busy = .hash
        hashCancelFlag = false
        cancelRequested = false
        ui.opInProgress = true
        ui.enableControls(false, remove: false)
        ui.closeIsCancel = true
        win.progress.state = .normal
        win.progress.value = 0
        printInfo("")
        render()
        startClock()
        lastInfoID = "MSG_271"; lastInfoMsg = nil
        let now = AppController.tickCount64()
        var st = stat()
        let size = stat(path, &st) == 0 ? UInt64(st.st_size) : 0   // follows symbolic links
        pinfo.initialize(now: now, total: size, noAltMode: false)
        let extra = extraHashes
        uprintf("")
        uprintf("Computing hash for '\(path)'...")
        Task.detached {
            let res: Result<RufusHash.Result, RufusHash.Failure>
            do {
                res = .success(try RufusHash.compute(path: path, extraHashes: extra, isCancelled: { AppController.cancelFlag }) { done, _ in
                    Task { @MainActor in
                        guard let c = AppController.shared, c.busy == .hash else { return }
                        let n = AppController.tickCount64()
                        let o = c.pinfo.update(now: n, processed: done, total: size, mode: c.textMode, hasMessage: true,
                                               sizeString: { c.loc.sizeToHumanReadable($0, copyToLog: false, fakeUnits: false) })
                        if o.refreshBar { c.win.progress.value = o.percent * Double(maxProgress) / 100; c.updateDock() }
                        if let t = o.text { c.win.progress.text = c.progressText(t) }
                    }
                })
            } catch {
                res = .failure(error as? RufusHash.Failure ?? .readFault("\(error)"))
            }
            await MainActor.run {
                guard let c = AppController.shared else { return }
                switch res {
                case .failure(let e):
                    if let l = e.logLine { c.uprintf(l) }
                    var message: String?
                    if case .openFailed = e, let a = PrivacyAccess.area(forDenied: path, error: Self.openError(path), home: NSHomeDirectory()) {
                        message = PrivacyAccess.message(a, path: path, loc: c.loc)
                    }
                    c.completed(e.status, message: message)
                case .success(let h):
                    for l in h.logLines { c.uprintf(l) }
                    c.completed(0, message: nil)
                    HashDialog(fileName: (path as NSString).lastPathComponent, md5: h.md5, sha1: h.sha1, sha256: h.sha256,
                               sha512: h.sha512, loc: c.loc).runModal(parent: c.win.window)
                }
            }
        }
    }

    nonisolated static var cancelFlag: Bool { hashCancelFlag }

    /// errno of opening `path` for reading (0 when it opens): tells macOS' privacy protection (EPERM) from the rest
    nonisolated static func openError(_ path: String) -> Int32 {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        let e = errno
        if fd >= 0 { close(fd); return 0 }
        return e
    }
}

nonisolated(unsafe) var hashCancelFlag = false

/// Keeps the save panel's file extension in sync with the type popup.
@MainActor
final class SaveTypeObserver: NSObject {
    let panel: NSSavePanel, popup: NSPopUpButton, exts: [String]
    init(panel: NSSavePanel, popup: NSPopUpButton, exts: [String]) {
        self.panel = panel; self.popup = popup; self.exts = exts
        super.init()
        popup.target = self; popup.action = #selector(changed(_:))
    }
    @objc func changed(_ s: Any?) {
        let base = (panel.nameFieldStringValue as NSString).deletingPathExtension
        panel.nameFieldStringValue = base + "." + exts[popup.indexOfSelectedItem]
    }
}

/// The file type list of a file dialog (IFileDialog::SetFileTypes): "<name> (<patterns>)" entries; an empty
/// extension list is "*.*".
final class FileTypeFilter: NSObject {
    let panel: NSSavePanel, popup: NSPopUpButton, filters: [(name: String, exts: [String])]
    init(panel: NSSavePanel, filters: [(name: String, exts: [String])]) {
        self.panel = panel; self.filters = filters
        popup = NSPopUpButton(frame: NSRect(x: 10, y: 4, width: 360, height: 26))
        super.init()
        for f in filters {
            let spec = f.exts.isEmpty ? "*.*" : f.exts.map { "*.\($0)" }.joined(separator: ";")
            popup.addItem(withTitle: "\(f.name) (\(spec))")
        }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 34))
        box.addSubview(popup)
        panel.accessoryView = box
        (panel as? NSOpenPanel)?.isAccessoryViewDisclosed = true
        popup.target = self; popup.action = #selector(changed(_:))
        apply(0)
    }
    @objc func changed(_ s: Any?) { apply(popup.indexOfSelectedItem) }
    func apply(_ i: Int) {
        let exts = filters[i].exts
        panel.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = exts.isEmpty
    }
}

import UniformTypeIdentifiers

/// BootCheckUI for BootDownloads.check: Rufus' Notification(), PrintInfo(), uprintf() and DownloadToFileOrBuffer().
@MainActor
final class BootCheckBridge: BootCheckUI {
    unowned let c: AppController
    init(_ c: AppController) { self.c = c }

    nonisolated func notification(buttons: String, icon: String, titleID: String, titleArgs: [String], textID: String, textArgs: [String]) -> String {
        MainActor.assumeIsolated {
            var type: MB = buttons == "yesNo" ? .yesNo : buttons == "yesNoCancel" ? .yesNoCancel : .ok
            type.insert(icon == "error" ? .iconError : .iconWarning)
            let title = c.loc.render(id: titleID, args: titleArgs)
            let text = textID.isEmpty ? (textArgs.first ?? "") : c.loc.render(id: textID, args: textArgs)
            switch WinID(rawValue: c.notify(type, title, text)) {
            case .yes: return "yes"
            case .no: return "no"
            case .cancel: return "cancel"
            default: return "ok"
            }
        }
    }

    nonisolated func printInfo(_ id: String, _ args: [String]) {
        MainActor.assumeIsolated { c.printInfo(c.loc.render(id: id, args: args)) }
    }

    nonisolated func log(_ s: String) { MainActor.assumeIsolated { c.uprintf(s) } }

    /// DownloadToFileOrBufferEx (net.c:186-380); the main loop keeps running while it waits.
    nonisolated func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?) {
        MainActor.assumeIsolated { c.download(url, userAgent: userAgent, progress: progress) }
    }
}

/// A request BootCheckThread waits for: what the session queue has received so far, and the result.
private final class PendingDownload: @unchecked Sendable {
    private let lock = NSLock()
    private var status = 0, expected: Int64 = -1, received: UInt64 = 0
    private var result: Net.Response?
    private var finished = false
    let cancel = Flag()

    func response(_ s: Int, _ e: Int64) { lock.lock(); status = s; expected = e; lock.unlock() }
    func progress(_ r: UInt64) { lock.lock(); received = r; lock.unlock() }
    /// nil: no Internet connection
    func finish(_ r: Net.Response?) { lock.lock(); result = r; finished = true; lock.unlock() }
    var snapshot: (status: Int, expected: Int64, received: UInt64, finished: Bool, result: Net.Response?) {
        lock.lock(); defer { lock.unlock() }
        return (status, expected, received, finished, result)
    }
}

extension AppController {
    /// GetTickCount64(): milliseconds of a monotonic clock.
    nonisolated static func tickCount64() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    /// DownloadToFileOrBuffer() into a buffer for BootCheckThread, which blocks until it is done: the request and the
    /// checks of downloadToFileOrBuffer(), with the main loop polled (not the main queue, which a nested loop
    /// started from a main queue block does not service). Returns the HTTP status (0 when the request or the body
    /// failed) and the body.
    func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?) {
        let shortName = (url as NSString).lastPathComponent
        downloadBegin(url, shortName: shortName, target: progress ? .main : nil)
        guard let u = URL(string: url), u.host != nil else {
            uprintf("Unable to decode URL: \(url)")
            return (0, nil)
        }
        let p = PendingDownload()
        let headers = Self.downloadHeaders(url)
        Task.detached {
            guard await Net.isConnectedToInternet() else { p.finish(nil); return }
            p.finish(await Net.request(u, headers: headers, userAgent: userAgent, onResponse: { p.response($0, $1) },
                                       progress: { r, _ in p.progress(r) }, cancelled: { p.cancel.isSet }))
        }
        var announced = false
        var s = p.snapshot
        while !s.finished {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            // User may have cancelled the download
            if cancelRequested { p.cancel.set() }
            s = p.snapshot
            guard progress, s.status == 200 else { continue }
            if !announced && s.expected >= 0 { announced = true; announceDownloadLength(url, s.expected) }
            downloadProgress(.main, received: s.received, total: s.expected)
        }
        guard let r = s.result else {
            uprintf("Could not open Internet session: The Internet connection has been lost.")
            return (0, nil)
        }
        guard downloadComplete(r, url: url, shortName: shortName, toFile: false) else {
            if r.cancelled { uprintf("Download cancelled") }
            return (r.status == 200 ? 0 : r.status, nil)
        }
        downloadEnd(r, shortName: shortName, target: progress ? .main : nil)
        return (200, r.data)
    }
}
