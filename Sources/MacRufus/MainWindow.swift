import AppKit
import RufusCore

/// The IDD_DIALOG main window: controls, geometry (MainLayout) and rendering of a RufusUI state.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let content = FlippedView()
    let loc: Localization
    unowned let c: AppController

    // Controls (creation order = tab order of the dialog template)
    let driveHeader = WinLabel("", font: .segoeUISemibold14), deviceLabel = WinLabel()
    let deviceCombo: WinCombo, saveButton: ToolbarButton
    let bootLabel = WinLabel(), bootCombo: WinCombo, hashButton: ToolbarButton, selectButton: WinButton
    let imageOptionLabel = WinLabel(), imageOptionCombo: WinCombo
    let persistenceSlider = WinTrackbar(), persistenceSize = WinEdit(), persistenceUnits: WinCombo
    let partitionLabel = WinLabel(), partitionCombo: WinCombo, targetLabel = WinLabel(), targetCombo: WinCombo
    let csmHelp = HelpLabel()
    let advDeviceToggle: ToolbarButton
    let listUSBHDD: WinCheckBox, oldBIOSFixes: WinCheckBox, uefiValidation: WinCheckBox
    let formatHeader = WinLabel("", font: .segoeUISemibold14), labelLabel = WinLabel(), labelEdit = WinEdit()
    let fsLabel = WinLabel(), fsCombo: WinCombo, clusterLabel = WinLabel(), clusterCombo: WinCombo
    let advFormatToggle: ToolbarButton
    let quickFormat: WinCheckBox, extendedLabel: WinCheckBox, badBlocks: WinCheckBox, passesCombo: WinCombo
    let statusHeader = WinLabel("", font: .segoeUISemibold14)
    let progress = RufusProgressBar()
    let langButton: ToolbarButton, aboutButton: ToolbarButton, settingsButton: ToolbarButton, logButton: ToolbarButton
    let startButton: WinButton, closeButton: WinButton
    let statusBar = RufusStatusBar()

    private(set) var layout = MainLayout()
    var texts = LayoutTexts()
    var rtl: Bool { loc.rtl }

    init(controller: AppController, loc: Localization) {
        c = controller
        self.loc = loc
        let a = #selector(AppController.controlChanged(_:))
        deviceCombo = WinCombo(target: controller, action: a)
        saveButton = ToolbarButton(icon: Res.icon("save"), target: controller, action: #selector(AppController.saveClicked(_:)))
        bootCombo = WinCombo(target: controller, action: a)
        hashButton = ToolbarButton(icon: Res.icon("hash"), target: controller, action: #selector(AppController.hashClicked(_:)))
        selectButton = WinButton("", target: controller, action: #selector(AppController.selectClicked(_:)))
        imageOptionCombo = WinCombo(target: controller, action: a)
        persistenceUnits = WinCombo(target: controller, action: a)
        partitionCombo = WinCombo(target: controller, action: a)
        targetCombo = WinCombo(target: controller, action: a)
        advDeviceToggle = ToolbarButton(icon: nil, target: controller, action: #selector(AppController.advancedDeviceClicked(_:)))
        listUSBHDD = WinCheckBox("", target: controller, action: a)
        oldBIOSFixes = WinCheckBox("", target: controller, action: a)
        uefiValidation = WinCheckBox("", target: controller, action: a)
        fsCombo = WinCombo(target: controller, action: a)
        clusterCombo = WinCombo(target: controller, action: a)
        advFormatToggle = ToolbarButton(icon: nil, target: controller, action: #selector(AppController.advancedFormatClicked(_:)))
        quickFormat = WinCheckBox("", target: controller, action: a)
        extendedLabel = WinCheckBox("", target: controller, action: a)
        badBlocks = WinCheckBox("", target: controller, action: a)
        passesCombo = WinCombo(target: controller, action: a)
        langButton = ToolbarButton(icon: Res.icon("lang", mirrored: loc.rtl), target: controller, action: #selector(AppController.languageClicked(_:)))
        aboutButton = ToolbarButton(icon: Res.icon("info"), target: controller, action: #selector(AppController.aboutClicked(_:)))
        settingsButton = ToolbarButton(icon: Res.icon("settings"), target: controller, action: #selector(AppController.settingsClicked(_:)))
        logButton = ToolbarButton(icon: Res.icon("log"), target: controller, action: #selector(AppController.logClicked(_:)))
        startButton = WinButton("", target: controller, action: #selector(AppController.startClicked(_:)))
        closeButton = WinButton("", target: controller, action: #selector(AppController.closeClicked(_:)))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "MacRufus \(MacRufusVersion.display)"
        window.isReleasedWhenClosed = false
        window.delegate = self
        content.role = .face
        content.onDraw = { [weak self] _ in self?.drawSectionLines() }
        window.contentView = content
        content.registerForDraggedTypes([.fileURL])
        build()
    }

    private func t(_ id: String) -> String { loc.control("IDD_DIALOG", id) ?? id }

    private var allViews: [NSView] {
        [driveHeader, deviceLabel, deviceCombo, saveButton, bootLabel, bootCombo, hashButton, selectButton,
         imageOptionLabel, imageOptionCombo, persistenceSlider, persistenceSize, persistenceUnits, partitionLabel, partitionCombo, targetLabel, targetCombo, csmHelp,
         advDeviceToggle, listUSBHDD, oldBIOSFixes, uefiValidation,
         formatHeader, labelLabel, labelEdit, fsLabel, fsCombo, clusterLabel, clusterCombo,
         advFormatToggle, quickFormat, extendedLabel, badBlocks, passesCombo,
         statusHeader, progress, langButton, aboutButton, settingsButton, logButton, startButton, closeButton, statusBar]
    }

    private func build() {
        for v in allViews { content.addSubview(v) }
        if rtl {
            content.userInterfaceLayoutDirection = .rightToLeft
            for v in allViews { v.userInterfaceLayoutDirection = .rightToLeft }
            for l in [driveHeader, deviceLabel, bootLabel, imageOptionLabel, partitionLabel, targetLabel, formatHeader,
                      labelLabel, fsLabel, clusterLabel, statusHeader] { l.rtl = true }
            csmHelp.rtl = true
            labelEdit.alignment = .right
            for cb in [listUSBHDD, oldBIOSFixes, uefiValidation, quickFormat, extendedLabel, badBlocks] { cb.rtl = true }
            for cb in [deviceCombo, bootCombo, imageOptionCombo, persistenceUnits, partitionCombo, targetCombo, fsCombo, clusterCombo, passesCombo] { cb.rtl = true }
            advDeviceToggle.rtl = true; advFormatToggle.rtl = true; statusBar.rtl = true
        }
        driveHeader.stringValue = t("IDS_DRIVE_PROPERTIES_TXT") + "  "
        formatHeader.stringValue = t("IDS_FORMAT_OPTIONS_TXT") + "  "
        statusHeader.stringValue = t("IDS_STATUS_TXT") + "  "
        for h in [driveHeader, formatHeader, statusHeader] { h.fillRole = .face; h.singleLine = true }
        deviceLabel.stringValue = t("IDS_DEVICE_TXT")
        bootLabel.stringValue = t("IDS_BOOT_SELECTION_TXT")
        imageOptionLabel.stringValue = t("IDS_IMAGE_OPTION_TXT")
        partitionLabel.stringValue = t("IDS_PARTITION_TYPE_TXT")
        targetLabel.stringValue = t("IDS_TARGET_SYSTEM_TXT")
        listUSBHDD.title = Win.noAmp(t("IDC_LIST_USB_HDD"))
        oldBIOSFixes.title = Win.noAmp(t("IDC_OLD_BIOS_FIXES"))
        uefiValidation.title = Win.noAmp(t("IDC_UEFI_MEDIA_VALIDATION"))
        labelLabel.stringValue = t("IDS_LABEL_TXT")
        fsLabel.stringValue = t("IDS_FILE_SYSTEM_TXT")
        clusterLabel.stringValue = t("IDS_CLUSTER_SIZE_TXT")
        quickFormat.title = Win.noAmp(t("IDC_QUICK_FORMAT"))
        extendedLabel.title = Win.noAmp(t("IDC_EXTENDED_LABEL"))
        badBlocks.title = Win.noAmp(t("IDC_BAD_BLOCKS"))
        selectButton.title = Win.upper(Win.noAmp(t("IDC_SELECT")))
        selectButton.onDropdown = { [unowned c] in c.selectDropdown() }
        startButton.title = Win.upper(Win.noAmp(t("IDC_START")))
        closeButton.title = Win.upper(Win.noAmp(t("IDCANCEL")))
        startButton.isDefault = true
        labelEdit.delegate = c
        persistenceSize.delegate = c
        persistenceSlider.onScroll = { [unowned c] in c.persistenceSliderMoved($0) }
        csmHelp.isHidden = true

        // Tooltips (rufus.c:2238-2258): CreateTooltip(hControl, message, duration); the toolbars' own tips
        // (TTN_GETDISPINFO, rufus.c:2958-2984) under the pointer, on one line, with the default timing
        func tip(_ v: NSView, _ m: Int, autopop: Int = -1, placement: WinToolTip.Placement? = nil) {
            WinToolTip.set(v, loc.msg(m), autopop: autopop, placement: placement)
        }
        tip(bootCombo, 164)
        tip(selectButton, 165)
        for (b, m) in [(hashButton, 272), (saveButton, 304), (langButton, 273), (aboutButton, 302), (settingsButton, 301), (logButton, 303)] {
            WinToolTip.set(b, loc.msg(m), placement: .cursor, maxWidth: nil)
            b.setAccessibilityLabel(loc.msg(m))
        }
        tip(imageOptionCombo, 305, autopop: 30000)
        tip(persistenceSlider, 125, autopop: 30000)
        tip(persistenceSize, 125, autopop: 30000)
        tip(persistenceUnits, 126, autopop: 30000)
        tip(partitionCombo, 163)
        tip(targetCombo, 150, autopop: 30000)
        // On the toolbar windows, which are not buttons (TTF_CENTERTIP)
        tip(advDeviceToggle, 160, placement: .below)
        tip(advFormatToggle, 160, placement: .below)
        tip(listUSBHDD, 170)
        tip(oldBIOSFixes, 169)
        tip(uefiValidation, 167, autopop: 10000)
        tip(labelEdit, 159)
        tip(fsCombo, 157)
        tip(clusterCombo, 158)
        tip(quickFormat, 162)
        tip(extendedLabel, 166, autopop: 10000)
        tip(badBlocks, 161)
        tip(startButton, 171)
        saveButton.setAccessibilityLabel(loc.msg(313))
        hashButton.setAccessibilityLabel(loc.msg(314))
        passesCombo.setAccessibilityLabel(loc.msg(316))
        // SetAccessibleName(hAdvancedDeviceToolbar / hAdvancedFormatToolbar, MSG_119 / MSG_120) (ui.c:1104, 1123)
        advDeviceToggle.setAccessibilityLabel(loc.msg(119))
        advFormatToggle.setAccessibilityLabel(loc.msg(120))
        // The static before each combo box or edit names it (MSAA takes the preceding label too)
        for (l, v) in [(deviceLabel, deviceCombo), (bootLabel, bootCombo), (imageOptionLabel, imageOptionCombo),
                       (partitionLabel, partitionCombo), (targetLabel, targetCombo), (labelLabel, labelEdit),
                       (fsLabel, fsCombo), (clusterLabel, clusterCombo)] as [(NSView, NSControl)] {
            v.setAccessibilityTitleUIElement(l)
            v.cell?.setAccessibilityTitleUIElement(l)
        }

        // The dialog manager: IDD_DIALOG's z-order with the toolbars where ui.c puts them (DialogTemplates.main)
        let ids: [String: [NSView]] = [
            "IDC_DEVICE": [deviceCombo], "IDC_SAVE_TOOLBAR": [saveButton], "IDC_BOOT_SELECTION": [bootCombo],
            "IDC_HASH_TOOLBAR": [hashButton], "IDC_SELECT": [selectButton], "IDC_IMAGE_OPTION": [imageOptionCombo],
            "IDC_PERSISTENCE_SLIDER": [persistenceSlider], "IDC_PERSISTENCE_SIZE": [persistenceSize],
            "IDC_PERSISTENCE_UNITS": [persistenceUnits], "IDC_PARTITION_TYPE": [partitionCombo], "IDC_TARGET_SYSTEM": [targetCombo],
            "IDC_ADVANCED_DEVICE_TOOLBAR": [advDeviceToggle], "IDC_LIST_USB_HDD": [listUSBHDD], "IDC_OLD_BIOS_FIXES": [oldBIOSFixes],
            "IDC_UEFI_MEDIA_VALIDATION": [uefiValidation], "IDC_LABEL": [labelEdit], "IDC_FILE_SYSTEM": [fsCombo],
            "IDC_CLUSTER_SIZE": [clusterCombo], "IDC_ADVANCED_FORMAT_TOOLBAR": [advFormatToggle], "IDC_QUICK_FORMAT": [quickFormat],
            "IDC_EXTENDED_LABEL": [extendedLabel], "IDC_BAD_BLOCKS": [badBlocks], "IDC_NB_PASSES": [passesCombo],
            "IDC_MULTI_TOOLBAR": [langButton, aboutButton, settingsButton, logButton], "IDC_START": [startButton],
            "IDCANCEL": [closeButton],
            // The statics, which the arrow keys focus
            "IDS_DRIVE_PROPERTIES_TXT": [driveHeader], "IDS_DEVICE_TXT": [deviceLabel], "IDS_BOOT_SELECTION_TXT": [bootLabel],
            "IDS_IMAGE_OPTION_TXT": [imageOptionLabel], "IDS_PARTITION_TYPE_TXT": [partitionLabel],
            "IDS_TARGET_SYSTEM_TXT": [targetLabel], "IDS_CSM_HELP_TXT": [csmHelp], "IDS_FORMAT_OPTIONS_TXT": [formatHeader],
            "IDS_LABEL_TXT": [labelLabel], "IDS_FILE_SYSTEM_TXT": [fsLabel], "IDS_CLUSTER_SIZE_TXT": [clusterLabel],
            "IDS_STATUS_TXT": [statusHeader], "IDC_PROGRESS": [progress], "IDC_STATUS": [statusBar],
        ]
        // InitDialog leaves the CSM help before the advanced device toolbar when the section starts expanded
        let template = c.ui.advancedModeDevice ? DialogTemplates.mainStartingExpanded : DialogTemplates.main
        let keys = DialogKeys(window: window, template: template, views: ids, defaultButton: startButton)
        // IDCANCEL (Esc) is CLOSE / CANCEL, whether the button is enabled or not
        keys.onCancel = { [unowned c] in c.closeClicked(nil) }
    }

    /// Layout texts measured like GetMainButtonsWidth / GetHalfDropwdownWidth / GetFullWidth.
    func makeTexts(ui: RufusUI) -> LayoutTexts { LayoutTexts.make(loc: loc, ui: ui) }

    func toggleText(device: Bool, expanded: Bool) -> String {
        loc.msg(expanded ? 122 : 121, .s(loc.msg(device ? 119 : 120)))
    }

    /// Recomputes the geometry and moves every control; the window top stays put (ResizeDialogs).
    func relayout(ui: RufusUI) {
        texts = makeTexts(ui: ui)
        layout = MainLayout.compute(texts: texts, metrics: LayoutMetrics(), advancedDevice: ui.advancedModeDevice,
                                    advancedFormat: ui.advancedModeFormat, imageOptionRow: ui.imageOptionRowVisible,
                                    measure: Win.measure)
        let W = layout.clientSize.width
        func put(_ v: NSView, _ k: MainControl) {
            guard var r = layout.frames[k] else { return }
            if rtl { r.origin.x = W - r.maxX }
            v.frame = r
        }
        let pairs: [(NSView, MainControl)] = [
            (driveHeader, .driveHeader), (deviceLabel, .deviceLabel), (deviceCombo, .deviceCombo), (saveButton, .saveButton),
            (bootLabel, .bootLabel), (bootCombo, .bootCombo), (hashButton, .hashButton), (selectButton, .selectButton),
            (imageOptionLabel, .imageOptionLabel), (imageOptionCombo, .imageOptionCombo),
            (persistenceSlider, .persistenceSlider), (persistenceSize, .persistenceSize), (persistenceUnits, .persistenceUnits),
            (partitionLabel, .partitionLabel), (partitionCombo, .partitionCombo), (targetLabel, .targetLabel),
            (targetCombo, .targetCombo), (csmHelp, .csmHelp), (advDeviceToggle, .advDeviceToggle),
            (listUSBHDD, .listUSBHDD), (oldBIOSFixes, .oldBIOSFixes), (uefiValidation, .uefiValidation),
            (formatHeader, .formatHeader), (labelLabel, .labelLabel), (labelEdit, .labelEdit), (fsLabel, .fsLabel),
            (fsCombo, .fsCombo), (clusterLabel, .clusterLabel), (clusterCombo, .clusterCombo),
            (advFormatToggle, .advFormatToggle), (quickFormat, .quickFormat), (extendedLabel, .extendedLabel),
            (badBlocks, .badBlocks), (passesCombo, .passesCombo), (statusHeader, .statusHeader), (progress, .progress),
            (startButton, .startButton), (closeButton, .closeButton), (statusBar, .statusBar),
        ]
        for (v, k) in pairs { put(v, k) }
        // Multi toolbar: 4 buttons with 8 px auto-size separators
        if var r = layout.frames[.multiToolbar] {
            if rtl { r.origin.x = W - r.maxX }
            let bw: CGFloat = 23, sep: CGFloat = 8
            let buttons = rtl ? [logButton, settingsButton, aboutButton, langButton] : [langButton, aboutButton, settingsButton, logButton]
            for (i, b) in buttons.enumerated() {
                b.frame = NSRect(x: r.minX + CGFloat(i) * (bw + sep), y: r.minY, width: bw, height: r.height)
            }
        }
        // Window: keep the top edge
        let old = window.frame
        let size = layout.clientSize
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var nf = NSRect(x: old.minX, y: old.maxY - frame.height, width: frame.width, height: frame.height)
        if old.width < 50 { nf.origin = .zero }
        window.setFrame(nf, display: true)
        content.needsDisplay = true
    }

    /// Section separator lines (OnPaint, ui.c:1605-1617).
    private func drawSectionLines() {
        // COLOR_WINDOWTEXT, DARKMODE_NORMAL_CONTROL_EDGE_COLOR in dark mode; a 2 px pen centred on the line
        (Theme.dark ? Win.edge : NSColor.black).setFill()
        let W = layout.clientSize.width
        for y in layout.sectionLineY {
            var r = NSRect(x: layout.mw + 10, y: y - 1, width: layout.fw - 10, height: 2)
            if rtl { r.origin.x = W - r.maxX }
            r.fill()
        }
    }

    /// Pushes the RufusUI state into the controls.
    func render(_ ui: RufusUI, devices: [RufusDrive]) {
        var dc = Combo()
        for d in devices { dc.add(d.displayName, d.number) }
        dc.setCurSel(ui.deviceIndex)
        dc.enabled = ui.deviceEnabled
        deviceCombo.set(dc)
        // CreateTooltip(hDeviceList, device_tooltip, -1) (rufus.c:945)
        WinToolTip.set(deviceCombo, ui.deviceIndex >= 0 && ui.deviceIndex < devices.count
                       ? RufusDevices.tooltip(devices[ui.deviceIndex], loc: loc) : nil)
        // CB_SETDROPPEDWIDTH: the widest device name (GetDevices, dev.c:1203-1207)
        deviceCombo.droppedWidth = devices.map { Win.width($0.displayName) }.max() ?? 0
        var bc = ui.bootCombo; bc.enabled = ui.bootEnabled
        bootCombo.set(bc)
        // SetBootTypeDropdownWidth (ui.c:1584-1602): the image name + 10, once there is an image
        if ui.imagePath != nil, let it = ui.bootCombo.items.first(where: { $0.data == BootType.image.rawValue }) {
            bootCombo.droppedWidth = Win.width(it.text) + 10
        }
        imageOptionCombo.set(ui.imageOptionCombo)
        imageOptionCombo.isEnabled = ui.imageOptionEnabled && ui.imageOptionCombo.enabled
        imageOptionLabel.isHidden = !ui.imageOptionRowVisible
        imageOptionCombo.isHidden = !ui.imageOptionComboVisible
        imageOptionLabel.stringValue = (ui.imageOptions & RufusConst.imopPersistenceBit != 0) ? loc.msg(123) : t("IDS_IMAGE_OPTION_TXT")
        renderPersistence(ui)
        partitionCombo.set(ui.partitionCombo)
        targetCombo.set(ui.targetCombo)
        fsCombo.set(ui.fsCombo)
        clusterCombo.set(ui.clusterCombo)
        passesCombo.set(ui.passesCombo)
        WinToolTip.set(passesCombo, ui.passesTooltip)
        csmHelp.isHidden = !ui.csmHelpVisible
        WinToolTip.set(csmHelp, ui.csmTooltip, autopop: 30000)
        csmHelp.enabled = ui.csmHelpEnabled
        if labelEdit.currentEditor() == nil || labelEdit.stringValue != ui.label { labelEdit.stringValue = ui.label }
        labelEdit.isEnabled = ui.labelEnabled
        for (v, s) in [(listUSBHDD, ui.listUSBHDD), (oldBIOSFixes, ui.oldBIOSFixes), (uefiValidation, ui.uefiValidation),
                       (quickFormat, ui.quickFormat), (extendedLabel, ui.extendedLabel), (badBlocks, ui.badBlocks)] {
            v.state = s.checked ? .on : .off
            v.isEnabled = s.enabled
        }
        let dev = ui.advancedModeDevice, fmt = ui.advancedModeFormat
        listUSBHDD.isHidden = !dev; oldBIOSFixes.isHidden = !dev; uefiValidation.isHidden = !dev; saveButton.isHidden = !dev
        quickFormat.isHidden = !fmt; extendedLabel.isHidden = !fmt; badBlocks.isHidden = !fmt; passesCombo.isHidden = !fmt
        passesCombo.isEnabled = ui.passesCombo.enabled     // actual_enable_bb, checked or not (rufus.c:857)
        advDeviceToggle.text = toggleText(device: true, expanded: dev)
        advDeviceToggle.drawChevron = dev
        advFormatToggle.text = toggleText(device: false, expanded: fmt)
        advFormatToggle.drawChevron = fmt
        advDeviceToggle.isEnabled = ui.togglesEnabled
        advFormatToggle.isEnabled = ui.togglesEnabled
        startButton.isEnabled = ui.startEnabled
        selectButton.isEnabled = ui.selectEnabled
        hashButton.isEnabled = ui.hashEnabled
        saveButton.isEnabled = ui.saveEnabled
        langButton.isEnabled = ui.langAboutSettingsEnabled
        aboutButton.isEnabled = ui.langAboutSettingsEnabled
        settingsButton.isEnabled = ui.langAboutSettingsEnabled
        logButton.isEnabled = true
        closeButton.title = Win.upper(Win.noAmp(ui.closeIsCancel ? loc.msg(7) : t("IDCANCEL")))
        for v in allViews { v.needsDisplay = true }
    }

    /// The persistence row (image_option_toggle_ids 0x02, TogglePersistenceControls, SetPersistencePos).
    func renderPersistence(_ ui: RufusUI) {
        let row = ui.imageOptions & RufusConst.imopPersistenceBit != 0
        persistenceSlider.isHidden = !row
        persistenceSize.isHidden = !row
        persistenceUnits.isHidden = !row || !ui.persistenceDisplay
        persistenceSlider.minValue = ui.persistenceSlider.min
        persistenceSlider.maxValue = ui.persistenceSlider.max
        persistenceSlider.pos = ui.persistenceSlider.pos
        persistenceSlider.isEnabled = ui.persistenceSlider.enabled
        persistenceUnits.set(ui.persistenceUnits)
        var r = layout.persistenceSizeFrame(display: ui.persistenceDisplay)
        if rtl { r.origin.x = layout.clientSize.width - r.maxX }
        persistenceSize.frame = r
        // WS_EX_RIGHT while a size is set (mirrored in a right-to-left dialog)
        persistenceSize.alignment = ui.persistenceDisplay != rtl ? .right : .left
        persistenceSize.isEnabled = ui.persistenceSizeEnabled
        if persistenceSize.currentEditor() == nil || persistenceSize.stringValue != ui.persistenceSizeText {
            persistenceSize.stringValue = ui.persistenceSizeText
        }
        // An edit does not shrink its text: only the fallback face is fitted to the room the Segoe text has
        let s = ui.persistenceSizeText
        let inner = (persistenceSize.cell?.drawingRect(forBounds: persistenceSize.bounds).width ?? r.width) - 4
        if persistenceSize.currentEditor() == nil { persistenceSize.font = WinText.font(for: s, Win.dialogFont, available: max(inner, Win.width(s))) }
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool { c.windowShouldClose() }
}

extension FlippedView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        AppController.shared?.canAcceptDrop == true ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              let first = urls.first else { return false }
        return MainActor.assumeIsolated { AppController.shared?.dropped(first.path) ?? false }
    }
}
