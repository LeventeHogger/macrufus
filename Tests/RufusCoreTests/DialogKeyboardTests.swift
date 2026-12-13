import Testing
@testable import RufusCore

@Suite struct DialogKeyboardTests {
    /// The ids Tab visits from no focus, forwards, until it wraps.
    func tabCycle(_ c: [DialogControl], _ states: [String: DialogControlState] = [:]) -> [String] {
        let s = c.map { states[$0.id] ?? .normal }
        var out: [String] = []
        var cur = DialogNavigation.firstTabItem(c, s)
        while let i = cur, !out.contains(c[i].id) {
            out.append(c[i].id)
            cur = DialogNavigation.nextTabItem(c, s, from: i, previous: false)
        }
        return out
    }

    func backCycle(_ c: [DialogControl], from id: String, _ states: [String: DialogControlState] = [:]) -> [String] {
        let s = c.map { states[$0.id] ?? .normal }
        var out: [String] = []
        var cur = c.firstIndex { $0.id == id }
        while let i = cur, !out.contains(c[i].id) {
            out.append(c[i].id)
            cur = DialogNavigation.nextTabItem(c, s, from: i, previous: true)
        }
        return out
    }

    // rufus.rc IDD_DIALOG with the toolbars where ui.c puts them
    @Test func mainDialogFullOrder() {
        #expect(tabCycle(DialogTemplates.main) == [
            "IDC_DEVICE", "IDC_SAVE_TOOLBAR", "IDC_BOOT_SELECTION", "IDC_HASH_TOOLBAR", "IDC_SELECT", "IDC_IMAGE_OPTION",
            "IDC_PERSISTENCE_SLIDER", "IDC_PERSISTENCE_SIZE", "IDC_PERSISTENCE_UNITS", "IDC_PARTITION_TYPE", "IDC_TARGET_SYSTEM",
            "IDC_ADVANCED_DEVICE_TOOLBAR", "IDC_LIST_USB_HDD", "IDC_OLD_BIOS_FIXES", "IDC_UEFI_MEDIA_VALIDATION", "IDC_LABEL",
            "IDC_FILE_SYSTEM", "IDC_CLUSTER_SIZE", "IDC_ADVANCED_FORMAT_TOOLBAR", "IDC_QUICK_FORMAT", "IDC_EXTENDED_LABEL",
            "IDC_BAD_BLOCKS", "IDC_NB_PASSES", "IDC_MULTI_TOOLBAR", "IDC_START", "IDCANCEL",
        ])
    }

    @Test func mainDialogSkipsHiddenAndDisabled() {
        // The default view: no advanced sections, no image option row, no image (hash toolbar and START disabled)
        var s: [String: DialogControlState] = [:]
        for id in ["IDC_SAVE_TOOLBAR", "IDC_IMAGE_OPTION", "IDC_PERSISTENCE_SLIDER", "IDC_PERSISTENCE_SIZE", "IDC_PERSISTENCE_UNITS",
                   "IDC_LIST_USB_HDD", "IDC_OLD_BIOS_FIXES", "IDC_UEFI_MEDIA_VALIDATION", "IDC_QUICK_FORMAT",
                   "IDC_EXTENDED_LABEL", "IDC_BAD_BLOCKS", "IDC_NB_PASSES"] { s[id] = .hidden }
        for id in ["IDC_HASH_TOOLBAR", "IDC_START", "IDC_DEVICE", "IDC_LABEL"] { s[id] = .disabled }
        #expect(tabCycle(DialogTemplates.main, s) == [
            "IDC_BOOT_SELECTION", "IDC_SELECT", "IDC_PARTITION_TYPE", "IDC_TARGET_SYSTEM", "IDC_ADVANCED_DEVICE_TOOLBAR",
            "IDC_FILE_SYSTEM", "IDC_CLUSTER_SIZE", "IDC_ADVANCED_FORMAT_TOOLBAR", "IDC_MULTI_TOOLBAR", "IDCANCEL",
        ])
        // Shift+Tab walks it backwards and wraps
        #expect(backCycle(DialogTemplates.main, from: "IDC_BOOT_SELECTION", s) == [
            "IDC_BOOT_SELECTION", "IDCANCEL", "IDC_MULTI_TOOLBAR", "IDC_ADVANCED_FORMAT_TOOLBAR", "IDC_CLUSTER_SIZE",
            "IDC_FILE_SYSTEM", "IDC_ADVANCED_DEVICE_TOOLBAR", "IDC_TARGET_SYSTEM", "IDC_PARTITION_TYPE", "IDC_SELECT",
        ])
    }

    @Test func dialogOrders() {
        #expect(tabCycle(DialogTemplates.about) == ["IDC_ABOUT_COPYRIGHTS", "IDC_ABOUT_LICENSE", "IDOK"])
        #expect(tabCycle(DialogTemplates.license) == ["IDCANCEL", "IDC_LICENSE_TEXT"])
        #expect(tabCycle(DialogTemplates.log) == ["IDC_LOG_EDIT", "IDC_LOG_CLEAR", "IDC_LOG_SAVE", "IDCANCEL"])
        #expect(tabCycle(DialogTemplates.hash) == ["IDC_MD5", "IDC_SHA1", "IDC_SHA256", "IDOK", "IDC_SHA512"])
        #expect(tabCycle(DialogTemplates.updatePolicy) == ["IDC_POLICY", "IDC_UPDATE_FREQUENCY", "IDC_INCLUDE_BETAS",
                                                           "IDC_CHECK_NOW", "IDCANCEL"])
        #expect(tabCycle(DialogTemplates.newVersion) == ["IDCANCEL", "IDC_DOWNLOAD_URL", "IDC_DOWNLOAD"])
        #expect(tabCycle(DialogTemplates.list(items: 3)) == ["IDOK"])
    }

    @Test func notificationButtons() {
        let n = DialogTemplates.notification
        // MB_YESNO: IDYES and IDNO shown, IDABORT, More information and the check box hidden
        let yesNo: [String: DialogControlState] = ["IDABORT": .hidden, "IDC_MORE_INFO": .hidden, "IDC_DONT_DISPLAY_AGAIN": .hidden]
        #expect(tabCycle(n, yesNo) == ["IDNO", "IDYES"])
        #expect(tabCycle(n, ["IDC_DONT_DISPLAY_AGAIN": .hidden]) == ["IDNO", "IDC_MORE_INFO", "IDYES", "IDABORT"])
        #expect(tabCycle(n, ["IDC_MORE_INFO": .hidden, "IDYES": .hidden, "IDABORT": .hidden]) == ["IDNO", "IDC_DONT_DISPLAY_AGAIN"])
    }

    @Test func radioGroupIsOneTabStopOnItsCheckedButton() {
        let c = DialogTemplates.selection(choices: 3, checkboxes: false)
        // The unused username edit is hidden; the unused edition combo is visible, 0 wide (rufus.rc)
        let s: [String: DialogControlState] = ["IDC_SELECTION_CHOICE2": DialogControlState(checked: true),
                                               "IDC_SELECTION_USERNAME": .hidden]
        #expect(tabCycle(c, s) == ["IDOK", "IDCANCEL", "IDC_SELECTION_CHOICE2", "IDC_SELECTION_EDITION"])
        // The arrow keys move within the group, which the edition combo ends, and wrap
        let st = c.map { s[$0.id] ?? .normal }
        let two = c.firstIndex { $0.id == "IDC_SELECTION_CHOICE2" }!
        #expect(c[DialogNavigation.nextGroupItem(c, st, from: two, previous: false)].id == "IDC_SELECTION_CHOICE3")
        #expect(c[DialogNavigation.nextGroupItem(c, st, from: two, previous: true)].id == "IDC_SELECTION_CHOICE1")
        let three = two + 1
        #expect(c[DialogNavigation.nextGroupItem(c, st, from: three, previous: false)].id == "IDC_SELECTION_EDITION")
        let one = two - 1
        #expect(c[DialogNavigation.nextGroupItem(c, st, from: one, previous: true)].id == "IDC_SELECTION_EDITION")
    }

    // Rufus 4.16 on Windows 11, the ISOHybrid prompt (two radio buttons, the first checked): Tab goes OK, Cancel, the
    // first choice, then an invisible control (the 0-wide IDC_SELECTION_EDITION combo), then OK; Down from the second
    // choice goes to that combo too.
    @Test func isoHybridPromptReachesTheEditionCombo() {
        let c = DialogTemplates.selection(choices: 2, checkboxes: false)
        let s: [String: DialogControlState] = ["IDC_SELECTION_CHOICE1": DialogControlState(checked: true),
                                               "IDC_SELECTION_USERNAME": .hidden]
        #expect(tabCycle(c, s) == ["IDOK", "IDCANCEL", "IDC_SELECTION_CHOICE1", "IDC_SELECTION_EDITION"])
        let st = c.map { s[$0.id] ?? .normal }
        let two = c.firstIndex { $0.id == "IDC_SELECTION_CHOICE2" }!
        #expect(c[DialogNavigation.nextGroupItem(c, st, from: two, previous: false)].id == "IDC_SELECTION_EDITION")
        // The combo box keeps the arrow keys
        #expect(c.first { $0.id == "IDC_SELECTION_EDITION" }!.wantsArrows)
    }

    // The multi toolbar on Windows 11: it takes the focus on its first enabled button, and a disabled hot button
    // hands the highlight to the next enabled one (lang, about, settings disabled by an operation: log).
    @Test func toolbarHotItem() {
        #expect(DialogNavigation.toolbarFocusItem(enabled: [true, true, true, true]) == 0)
        #expect(DialogNavigation.toolbarFocusItem(enabled: [false, false, false, true]) == 3)
        #expect(DialogNavigation.toolbarFocusItem(enabled: [false, false]) == 0)
        #expect(DialogNavigation.toolbarItemAfterDisable(0, enabled: [false, true, true, true]) == 1)
        #expect(DialogNavigation.toolbarItemAfterDisable(2, enabled: [false, false, false, true]) == 3)
        #expect(DialogNavigation.toolbarItemAfterDisable(3, enabled: [true, false, false, false]) == 0)
        #expect(DialogNavigation.toolbarItemAfterDisable(1, enabled: [false, false, false, false]) == 1)
    }

    @Test func checkBoxSelectionWithUsernameAndEdition() {
        // The WUE dialog: the username edit after its row, the edition combo after its row
        let c = DialogTemplates.selection(choices: 4, checkboxes: true, usernameIndex: 2, editionIndex: 4)
        #expect(tabCycle(c) == ["IDOK", "IDCANCEL", "IDC_SELECTION_CHOICE1", "IDC_SELECTION_CHOICE2", "IDC_SELECTION_USERNAME",
                                "IDC_SELECTION_CHOICE3", "IDC_SELECTION_CHOICE4", "IDC_SELECTION_EDITION"])
        // OK disabled (SELECTION_NEEDS_ALL_TO_PROCEED): the first tab stop is Cancel
        let s = c.map { $0.id == "IDOK" ? DialogControlState.disabled : .normal }
        #expect(c[DialogNavigation.firstTabItem(c, s)!].id == "IDCANCEL")
    }

    /// The controls the arrow keys visit from `id` (GetNextDlgGroupItem, as IsDialogMessage calls it), one per key
    /// (`d` Down/Right, `u` Up/Left). Once a control that wants the arrow keys (a combo box, an edit, a toolbar…) has
    /// the focus, the keys are its own: the walk ends there.
    func arrows(_ c: [DialogControl], _ states: [String: DialogControlState] = [:], from id: String, _ keys: String) -> [String] {
        let s = c.map { states[$0.id] ?? .normal }
        var i = c.firstIndex { $0.id == id }!
        var out: [String] = []
        for k in keys {
            guard !c[i].wantsArrows else { break }
            i = DialogNavigation.nextGroupItem(c, s, from: i, previous: k == "u")
            out.append(c[i].id)
        }
        return out
    }

    /// GetNextDlgGroupItem as Wine's dialog.c implements it (Microsoft's remarks: the first visible, enabled control
    /// in the group's order, the group running from a WS_GROUP control up to the next one).
    @Test func groupItemRules() {
        let t = [DialogControl("A", .checkBox, group: true), DialogControl("B", .checkBox), DialogControl("C", .checkBox),
                 DialogControl("D", .other), DialogControl("E", .checkBox, group: true), DialogControl("F", .checkBox),
                 DialogControl("G", .checkBox)]
        let hiddenC: [String: DialogControlState] = ["C": .hidden]
        // Hidden and disabled controls are skipped, statics are not; the group wraps to its WS_GROUP control
        #expect(arrows(t, hiddenC, from: "A", "dddd") == ["B", "D", "A", "B"])
        #expect(arrows(t, ["C": .disabled], from: "A", "uuu") == ["D", "B", "A"])
        // The last group wraps past the end of the template, back to its own WS_GROUP control
        #expect(arrows(t, from: "F", "ddd") == ["G", "E", "F"])
        #expect(arrows(t, from: "E", "u") == ["G"])
        // A hidden WS_GROUP control still starts a group
        let u = [DialogControl("A", .checkBox, group: true), DialogControl("B", .checkBox),
                 DialogControl("X", .checkBox, group: true), DialogControl("Y", .checkBox)]
        #expect(arrows(u, ["X": .hidden], from: "B", "d") == ["A"])
        #expect(arrows(u, ["X": .hidden], from: "Y", "du") == ["Y", "Y"])
        // Controls before the first WS_GROUP one belong to the last group
        let v = [DialogControl("P", .other), DialogControl("Q", .checkBox, group: true), DialogControl("R", .checkBox),
                 DialogControl("S", .checkBox)]
        #expect(arrows(v, from: "S", "dd") == ["P", "Q"])
        #expect(arrows(v, from: "P", "u") == ["S"])
        #expect(arrows(v, from: "Q", "u") == ["P"])
        // No WS_GROUP at all: one group; nothing else usable: the control itself
        let w = [DialogControl("1", .pushButton), DialogControl("2", .other), DialogControl("3", .pushButton)]
        #expect(arrows(w, from: "3", "dd") == ["1", "2"])
        #expect(arrows(w, ["1": .disabled, "2": .hidden], from: "3", "du") == ["3", "3"])
    }

    /// The main window with no device and no image, the advanced sections collapsed (as Rufus starts without a drive).
    var mainNoDevice: [String: DialogControlState] {
        var s: [String: DialogControlState] = [:]
        for id in ["IDC_SAVE_TOOLBAR", "IDS_IMAGE_OPTION_TXT", "IDC_IMAGE_OPTION", "IDC_PERSISTENCE_SLIDER", "IDC_PERSISTENCE_SIZE",
                   "IDC_PERSISTENCE_UNITS", "IDS_CSM_HELP_TXT", "IDC_LIST_USB_HDD", "IDC_OLD_BIOS_FIXES",
                   "IDC_UEFI_MEDIA_VALIDATION", "IDC_QUICK_FORMAT", "IDC_EXTENDED_LABEL", "IDC_BAD_BLOCKS", "IDC_NB_PASSES"] {
            s[id] = .hidden
        }
        for id in ["IDC_HASH_TOOLBAR", "IDC_START", "IDC_DEVICE", "IDC_LABEL"] { s[id] = .disabled }
        return s
    }

    /// The main window with a device and an image, both advanced sections expanded, bad blocks off (passes disabled).
    var mainExpanded: [String: DialogControlState] {
        ["IDS_IMAGE_OPTION_TXT": .hidden, "IDC_IMAGE_OPTION": .hidden, "IDC_PERSISTENCE_SLIDER": .hidden,
         "IDC_PERSISTENCE_SIZE": .hidden, "IDC_PERSISTENCE_UNITS": .hidden, "IDS_CSM_HELP_TXT": .hidden,
         "IDC_NB_PASSES": .disabled]
    }

    // Statics take the focus from the arrow keys, as Rufus 4.16 on Windows 11 shows: the focus "disappears" for a key
    @Test func mainDriveProperties() {
        let m = DialogTemplates.main
        // Expanded: the check boxes, then "Format Options" (no WS_GROUP: it ends the group the "?" static starts)
        #expect(arrows(m, mainExpanded, from: "IDC_LIST_USB_HDD", "dddd") ==
                ["IDC_OLD_BIOS_FIXES", "IDC_UEFI_MEDIA_VALIDATION", "IDS_FORMAT_OPTIONS_TXT", "IDC_LIST_USB_HDD"])
        #expect(arrows(m, mainExpanded, from: "IDC_LIST_USB_HDD", "uuuu") ==
                ["IDS_FORMAT_OPTIONS_TXT", "IDC_UEFI_MEDIA_VALIDATION", "IDC_OLD_BIOS_FIXES", "IDC_LIST_USB_HDD"])
        // With the "?" shown (a UEFI target), it is in the loop too
        var csm = mainExpanded; csm["IDS_CSM_HELP_TXT"] = nil
        #expect(arrows(m, csm, from: "IDC_UEFI_MEDIA_VALIDATION", "ddd") == ["IDS_FORMAT_OPTIONS_TXT", "IDS_CSM_HELP_TXT", "IDC_LIST_USB_HDD"])
        #expect(arrows(m, csm, from: "IDC_LIST_USB_HDD", "u") == ["IDS_CSM_HELP_TXT"])
        // ... and disabled during an operation (EnableControls): skipped
        csm["IDS_CSM_HELP_TXT"] = .disabled
        #expect(arrows(m, csm, from: "IDS_FORMAT_OPTIONS_TXT", "d") == ["IDC_LIST_USB_HDD"])
        // Started expanded, the advanced device toolbar sits after the "?" (PositionMainControls) until the first
        // toggle: it belongs to that group, and the arrow keys stay in it once there
        let e = DialogTemplates.mainStartingExpanded
        #expect(arrows(e, mainExpanded, from: "IDC_UEFI_MEDIA_VALIDATION", "ddd") ==
                ["IDS_FORMAT_OPTIONS_TXT", "IDC_ADVANCED_DEVICE_TOOLBAR"])
        #expect(arrows(e, mainExpanded, from: "IDC_LIST_USB_HDD", "u") == ["IDC_ADVANCED_DEVICE_TOOLBAR"])
        #expect(e.map(\.id).firstIndex(of: "IDS_CSM_HELP_TXT")! + 1 == e.map(\.id).firstIndex(of: "IDC_ADVANCED_DEVICE_TOOLBAR")!)
        // SELECT (not a split button): its group starts at the "Boot selection" label
        #expect(arrows(m, mainExpanded, from: "IDC_SELECT", "dd") == ["IDS_BOOT_SELECTION_TXT", "IDC_BOOT_SELECTION"])
        #expect(arrows(m, mainExpanded, from: "IDC_SELECT", "u") == ["IDC_HASH_TOOLBAR"])
        #expect(arrows(m, mainNoDevice, from: "IDC_SELECT", "u") == ["IDC_BOOT_SELECTION"])
        // Collapsed, no device: nothing of the section is reachable but through SELECT
        #expect(arrows(m, mainNoDevice, from: "IDC_SELECT", "d") == ["IDS_BOOT_SELECTION_TXT"])
    }

    @Test func mainFormatOptionsAndButtons() {
        let m = DialogTemplates.main
        // Expanded: the check boxes, "Status", the progress bar, then the multi toolbar keeps the keys
        #expect(arrows(m, mainExpanded, from: "IDC_QUICK_FORMAT", "dddddd") ==
                ["IDC_EXTENDED_LABEL", "IDC_BAD_BLOCKS", "IDS_STATUS_TXT", "IDC_PROGRESS", "IDC_MULTI_TOOLBAR"])
        #expect(arrows(m, mainExpanded, from: "IDC_QUICK_FORMAT", "u") == ["IDC_ADVANCED_FORMAT_TOOLBAR"])
        var bb = mainExpanded; bb["IDC_NB_PASSES"] = nil
        #expect(arrows(m, bb, from: "IDC_BAD_BLOCKS", "d") == ["IDC_NB_PASSES"])
        // START, CLOSE, the status bar, "Drive Properties" (before the first WS_GROUP control: the same group), then
        // round to "Cluster size", whose combo box keeps the keys
        for s in [mainExpanded, [:]] {
            #expect(arrows(m, s, from: "IDC_START", "dddddd") ==
                    ["IDCANCEL", "IDC_STATUS", "IDS_DRIVE_PROPERTIES_TXT", "IDS_CLUSTER_SIZE_TXT", "IDC_CLUSTER_SIZE"])
            #expect(arrows(m, s, from: "IDCANCEL", "uu") == ["IDC_START", "IDC_MULTI_TOOLBAR"])
            #expect(arrows(m, s, from: "IDS_CLUSTER_SIZE_TXT", "uuu") == ["IDS_DRIVE_PROPERTIES_TXT", "IDC_STATUS", "IDCANCEL"])
        }
        // Collapsed, no device or image: START is disabled
        #expect(arrows(m, mainNoDevice, from: "IDCANCEL", "dddd") ==
                ["IDC_STATUS", "IDS_DRIVE_PROPERTIES_TXT", "IDS_CLUSTER_SIZE_TXT", "IDC_CLUSTER_SIZE"])
        #expect(arrows(m, mainNoDevice, from: "IDCANCEL", "u") == ["IDC_MULTI_TOOLBAR"])
        #expect(arrows(m, mainNoDevice, from: "IDS_STATUS_TXT", "uu") == ["IDC_ADVANCED_FORMAT_TOOLBAR"])
        #expect(arrows(m, mainNoDevice, from: "IDC_PROGRESS", "u") == ["IDS_STATUS_TXT"])
    }

    // Tab and Shift+Tab from a static go on from its place in the z-order (GetNextDlgTabItem from a control that is not
    // a tab stop)
    @Test func tabFromStatics() {
        let m = DialogTemplates.main
        let s = m.map { mainExpanded[$0.id] ?? .normal }
        func tab(_ id: String, _ prev: Bool) -> String {
            m[DialogNavigation.nextTabItem(m, s, from: m.firstIndex { $0.id == id }!, previous: prev)!].id
        }
        #expect(tab("IDS_FORMAT_OPTIONS_TXT", false) == "IDC_LABEL")
        #expect(tab("IDS_FORMAT_OPTIONS_TXT", true) == "IDC_UEFI_MEDIA_VALIDATION")
        #expect(tab("IDC_PROGRESS", false) == "IDC_MULTI_TOOLBAR")
        #expect(tab("IDS_STATUS_TXT", true) == "IDC_BAD_BLOCKS")
        #expect(tab("IDC_STATUS", false) == "IDC_DEVICE")
        #expect(tab("IDC_STATUS", true) == "IDCANCEL")
        #expect(tab("IDS_DRIVE_PROPERTIES_TXT", true) == "IDCANCEL")
        let n = m.map { mainNoDevice[$0.id] ?? .normal }
        #expect(m[DialogNavigation.nextTabItem(m, n, from: m.firstIndex { $0.id == "IDC_STATUS" }!, previous: false)!].id
                == "IDC_BOOT_SELECTION")
        let c = DialogTemplates.selection(choices: 2, checkboxes: false)
        let cs = c.map { $0.id == "IDC_SELECTION_USERNAME" ? DialogControlState.hidden : $0.id == "IDC_SELECTION_CHOICE1" ? DialogControlState(checked: true) : .normal }
        let text = c.firstIndex { $0.id == "IDC_SELECTION_TEXT" }!
        #expect(c[DialogNavigation.nextTabItem(c, cs, from: text, previous: false)!].id == "IDOK")
        #expect(c[DialogNavigation.nextTabItem(c, cs, from: text, previous: true)!].id == "IDC_SELECTION_EDITION")
    }

    @Test func selectionDialogArrows() {
        // ISOHybrid prompt: OK and Cancel share the group of the message text, which takes the focus between them
        let c = DialogTemplates.selection(choices: 2, checkboxes: false)
        let s: [String: DialogControlState] = ["IDC_SELECTION_CHOICE1": DialogControlState(checked: true),
                                               "IDC_SELECTION_USERNAME": .hidden]
        #expect(arrows(c, s, from: "IDOK", "ddd") == ["IDCANCEL", "IDC_SELECTION_TEXT", "IDOK"])
        #expect(arrows(c, s, from: "IDOK", "uuu") == ["IDC_SELECTION_TEXT", "IDCANCEL", "IDOK"])
        // The choices: their own group, ended by the edition combo (0 wide), which keeps the keys
        #expect(arrows(c, s, from: "IDC_SELECTION_CHOICE1", "ddd") == ["IDC_SELECTION_CHOICE2", "IDC_SELECTION_EDITION"])
        #expect(arrows(c, s, from: "IDC_SELECTION_CHOICE1", "u") == ["IDC_SELECTION_EDITION"])
        // WUE: check boxes, the username edit after its row keeps the keys
        let w = DialogTemplates.selection(choices: 4, checkboxes: true, usernameIndex: 2, editionIndex: 4)
        #expect(arrows(w, from: "IDC_SELECTION_CHOICE1", "ddd") == ["IDC_SELECTION_CHOICE2", "IDC_SELECTION_USERNAME"])
        #expect(arrows(w, from: "IDC_SELECTION_CHOICE3", "dd") == ["IDC_SELECTION_CHOICE4", "IDC_SELECTION_EDITION"])
        #expect(arrows(w, from: "IDCANCEL", "dd") == ["IDC_SELECTION_TEXT", "IDOK"])
    }

    @Test func otherDialogArrows() {
        let yesNo: [String: DialogControlState] = ["IDABORT": .hidden, "IDC_MORE_INFO": .hidden, "IDC_DONT_DISPLAY_AGAIN": .hidden]
        #expect(arrows(DialogTemplates.notification, yesNo, from: "IDNO", "ddd") == ["IDYES", "IDC_NOTIFICATION_TEXT", "IDNO"])
        #expect(arrows(DialogTemplates.list(items: 2), from: "IDOK", "dd") == ["IDC_LIST_TEXT", "IDOK"])
        // About: OK's group wraps to the icon and the blurb (a rich edit: it keeps the keys)
        #expect(arrows(DialogTemplates.about, from: "IDOK", "ddd") == ["IDC_ABOUT_ICON", "IDC_ABOUT_BLURB"])
        #expect(arrows(DialogTemplates.about, from: "IDOK", "u") == ["IDC_ABOUT_COPYRIGHTS"])
        #expect(arrows(DialogTemplates.about, from: "IDC_ABOUT_LICENSE", "du") == ["IDC_ABOUT_LICENSE", "IDC_ABOUT_LICENSE"])
        // Update policy: the group boxes take the focus too
        let p = DialogTemplates.updatePolicy
        #expect(arrows(p, from: "IDC_CHECK_NOW", "dd") == ["IDS_INCLUDE_BETAS_TXT", "IDC_INCLUDE_BETAS"])
        #expect(arrows(p, from: "IDC_CHECK_NOW", "uu") == ["IDS_CHECK_NOW_GRP", "IDC_INCLUDE_BETAS"])
        #expect(arrows(p, from: "IDCANCEL", "dd") == ["IDI_ICON", "IDC_POLICY"])
        #expect(arrows(p, from: "IDCANCEL", "uu") == ["IDS_UPDATE_SETTINGS_GRP", "IDC_POLICY"])
        #expect(arrows(DialogTemplates.newVersion, from: "IDCANCEL", "uu") == ["IDS_NEW_VERSION_NOTES_GRP", "IDC_RELEASE_NOTES"])
        #expect(arrows(DialogTemplates.hash, from: "IDOK", "du") == ["IDOK", "IDOK"])
    }

    @Test func singleTabStopStays() {
        let c = DialogTemplates.list(items: 1)
        let s = c.map { _ in DialogControlState.normal }
        let ok = c.firstIndex { $0.id == "IDOK" }!
        #expect(DialogNavigation.nextTabItem(c, s, from: ok, previous: false) == nil)
    }

    @Test func fidoOrder() {
        #expect(FidoTabOrder.elements(stage: 0) == ["CONTINUE", "BACK", "C0", "CHECK"])
        #expect(FidoTabOrder.elements(stage: 2) == ["CONTINUE", "BACK", "C0", "C1", "C2", "CHECK"])
        #expect(FidoTabOrder.template.map(\.kind) == [.pushButton, .pushButton, .comboBox, .comboBox, .comboBox, .comboBox, .comboBox, .checkBox])
    }
}
