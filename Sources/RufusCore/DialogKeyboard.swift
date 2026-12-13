import Foundation

// Keyboard navigation of the Rufus dialogs, as IsDialogMessage() does it: the controls of each dialog in their
// z-order (the order of the .rc template, with the windows Rufus creates or moves at run time put where it puts
// them), their WS_TABSTOP / WS_GROUP styles and what each control class asks for in WM_GETDLGCODE. The GUI asks
// these functions where Tab, Shift+Tab and the arrow keys go, so that the order never depends on macOS' "Keyboard
// navigation" setting.

/// The window class of a dialog control, as far as the dialog manager cares (WM_GETDLGCODE).
public enum DialogControlKind: Sendable, Equatable {
    /// BS_PUSHBUTTON: DLGC_BUTTON | DLGC_UNDEFPUSHBUTTON (BS_SPLITBUTTON, which IDC_SELECT becomes, adds
    /// DLGC_WANTARROWS: the GUI checks the button)
    case pushButton
    /// BS_DEFPUSHBUTTON: DLGC_BUTTON | DLGC_DEFPUSHBUTTON
    case defPushButton
    /// BS_AUTOCHECKBOX: DLGC_BUTTON
    case checkBox
    /// BS_AUTORADIOBUTTON: DLGC_BUTTON | DLGC_RADIOBUTTON
    case radioButton
    /// CBS_DROPDOWNLIST: DLGC_WANTARROWS | DLGC_WANTCHARS
    case comboBox
    /// EDITTEXT: DLGC_HASSETSEL | DLGC_WANTCHARS | DLGC_WANTARROWS (multiline edits pass Tab on to the dialog)
    case edit
    /// RichEdit20W: DLGC_HASSETSEL | DLGC_WANTARROWS | DLGC_WANTCHARS, Tab passed on in dialog mode
    case richEdit
    /// msctls_trackbar32: DLGC_WANTARROWS
    case trackbar
    /// ToolbarWindow32 (TOOLBAR_STYLE has WS_TABSTOP): one tab stop for all its buttons; the arrow keys move its hot
    /// item, Space presses it (TOOLBAR_KeyDown)
    case toolbar
    /// Statics, icons, group boxes, progress bars, the status bar (DLGC_STATIC or 0): never a tab stop, but they
    /// delimit groups and the arrow keys give them the focus, which they do not show
    case other
}

/// One child window of a dialog template.
public struct DialogControl: Sendable, Equatable {
    public let id: String
    public let kind: DialogControlKind
    /// WS_TABSTOP as created (a radio button keeps it only while checked, see `isTabStop`)
    public let tabStop: Bool
    /// WS_GROUP: starts a group (LTEXT has it by default)
    public let group: Bool
    public init(_ id: String, _ kind: DialogControlKind, tabStop: Bool = false, group: Bool = false) {
        self.id = id; self.kind = kind; self.tabStop = tabStop; self.group = group
    }

    /// The dialog manager asks the control for DLGC_WANTARROWS.
    public var wantsArrows: Bool {
        switch kind {
        case .comboBox, .edit, .richEdit, .trackbar, .toolbar: return true
        default: return false
        }
    }
    /// DLGC_HASSETSEL: WM_NEXTDLGCTL selects all of its text.
    public var hasSetSel: Bool { kind == .edit || kind == .richEdit }
    public var isPushButton: Bool { kind == .pushButton || kind == .defPushButton }
}

/// The run-time state of a control (IsWindowVisible, IsWindowEnabled, BST_CHECKED for radio buttons).
public struct DialogControlState: Sendable, Equatable {
    public var visible: Bool
    public var enabled: Bool
    public var checked: Bool
    public init(visible: Bool = true, enabled: Bool = true, checked: Bool = false) {
        self.visible = visible; self.enabled = enabled; self.checked = checked
    }
    public static let normal = DialogControlState()
    public static let hidden = DialogControlState(visible: false)
    public static let disabled = DialogControlState(enabled: false)
}

/// GetNextDlgTabItem / GetNextDlgGroupItem over a template (user32 dialog.c).
public enum DialogNavigation {
    /// WS_TABSTOP as the control has it now: BM_SETCHECK gives an auto radio button WS_TABSTOP when it checks it and
    /// takes it away when it clears it, so only the checked button of a radio group is a tab stop.
    public static func isTabStop(_ c: DialogControl, _ s: DialogControlState) -> Bool {
        guard c.tabStop || c.kind == .radioButton else { return false }
        if c.kind == .radioButton { return s.checked }
        return true
    }

    static func usable(_ s: DialogControlState) -> Bool { s.visible && s.enabled }

    /// GetNextDlgTabItem(hDlg, current, previous): the next (or previous) visible, enabled tab stop after `current`
    /// in z-order, wrapping around; nil when there is none. From no control (`current` nil), forwards gives the
    /// first tab stop and backwards the last.
    public static func nextTabItem(_ controls: [DialogControl], _ states: [DialogControlState], from current: Int?,
                                   previous: Bool) -> Int? {
        let n = controls.count
        guard n > 0, states.count == n else { return nil }
        let start = current ?? (previous ? 0 : n - 1)
        for step in 1...n {
            let i = ((previous ? start - step : start + step) % n + n) % n
            if i == current { break }
            if usable(states[i]) && isTabStop(controls[i], states[i]) { return i }
        }
        return nil
    }

    /// GetNextDlgGroupItem(hDlg, current, previous), as Wine's user32 dialog.c implements it: the next (or previous)
    /// visible, enabled control of the group `current` belongs to, or `current` itself when there is none. Any control
    /// qualifies, statics included: Microsoft's documentation asks only for "visible and not disabled", and Rufus on
    /// Windows 11 gives labels the focus this way (they show none). A group runs from a WS_GROUP control up to the
    /// next one, also when it wraps around the end of the template; hidden and disabled controls still delimit it.
    ///
    /// Wine walks forwards from `current` (wrapping once to the first control). Before the next WS_GROUP control, the
    /// first usable control is the next one; the last usable one is remembered for `previous`. Past it, it skips to
    /// `current` again, then restarts from the last WS_GROUP control seen (the start of `current`'s group) and goes on
    /// up to `current`: there `next` takes the first usable control and `previous` the last.
    public static func nextGroupItem(_ controls: [DialogControl], _ states: [DialogControlState], from current: Int,
                                     previous: Bool) -> Int {
        let n = controls.count
        guard controls.indices.contains(current), states.count == n else { return current }
        var result = current, i = current
        var looped = false, skipping = false
        var lastGroup: Int?
        while true {
            // GetWindow(GW_HWNDNEXT), back to GetWindow(hDlg, GW_CHILD) once at the end
            if i == n - 1 {
                if looped { return result }
                looped = true
                i = 0
            } else {
                i += 1
            }
            if controls[i].group { lastGroup = i; skipping = true }
            if i == current {
                if !skipping { break }
                guard let g = lastGroup, g != i else { break }
                i = g
                skipping = false
                looped = false
            }
            if !skipping && usable(states[i]) {
                result = i
                if !previous { break }
            }
        }
        return result
    }

    /// SetWindowPos(hwnd, hWndInsertAfter, …) without SWP_NOZORDER: `id` moves right after `after` in the z-order.
    public static func setWindowPos(_ controls: [DialogControl], _ id: String, after: String) -> [DialogControl] {
        guard let i = controls.firstIndex(where: { $0.id == id }), controls.contains(where: { $0.id == after }) else { return controls }
        var c = controls
        let moved = c.remove(at: i)
        c.insert(moved, at: c.firstIndex { $0.id == after }! + 1)
        return c
    }

    /// The button a multi-button toolbar makes hot when it gets the focus (Tab, Shift+Tab, or its dialog activated
    /// again): its first enabled button, whichever was hot before (as Rufus 4.16 shows on Windows 11: Tab into the
    /// toolbar, or back to it from the About box, highlights the language button; while an operation has disabled the
    /// first three, the log button). The first button when none is enabled.
    public static func toolbarFocusItem(enabled: [Bool]) -> Int { enabled.firstIndex(of: true) ?? 0 }

    /// The hot button of a focused toolbar gets disabled (TB_ENABLEBUTTON): the next enabled button after it becomes
    /// hot, wrapping around; with none, it stays.
    public static func toolbarItemAfterDisable(_ hot: Int, enabled: [Bool]) -> Int {
        let n = enabled.count
        guard n > 1, enabled.indices.contains(hot) else { return hot }
        for step in 1..<n where enabled[(hot + step) % n] { return (hot + step) % n }
        return hot
    }

    /// The control the dialog manager focuses first (WM_INITDIALOG returning TRUE, or DEFDLG_RestoreFocus when the
    /// dialog is activated): the first tab stop.
    public static func firstTabItem(_ controls: [DialogControl], _ states: [DialogControlState]) -> Int? {
        nextTabItem(controls, states, from: nil, previous: false)
    }
}

/// The templates of rufus.rc in z-order. Controls that are never shown (the IDC_SAVE / IDC_HASH / IDC_ABOUT /
/// IDC_TEST / IDC_ADVANCED_* placeholders the toolbars replace) are left out; the toolbars Rufus creates sit where
/// its SetWindowPos(hToolbar, hInsertAfter) calls put them.
public enum DialogTemplates {
    private typealias C = DialogControl

    /// IDD_DIALOG after InitDialog: the save toolbar after hDeviceList (ui.c:415), the hash toolbar after hBootType
    /// (ui.c:427), the advanced toolbars after hTargetSystem and hClusterSize (ui.c:1103, 1122, and again on every
    /// toggle, ui.c:620, 664), the multi toolbar after hProgress (ui.c:390), the status bar last (CreateStatusBar,
    /// stdlg.c:246, creates it after the others). PositionMainControls puts the CSM help after hTargetSystem
    /// (ui.c:454), before the advanced device toolbar, until ToggleAdvancedDeviceOptions moves the toolbar back in
    /// front of it, which InitDialog does when the section starts collapsed (rufus.c:2260): `mainStartingExpanded`.
    public static let main: [DialogControl] = [
        C("IDS_DRIVE_PROPERTIES_TXT", .other),
        C("IDS_DEVICE_TXT", .other, group: true),
        C("IDC_DEVICE", .comboBox, tabStop: true),
        C("IDC_SAVE_TOOLBAR", .toolbar, tabStop: true),
        C("IDS_BOOT_SELECTION_TXT", .other, group: true),
        C("IDC_BOOT_SELECTION", .comboBox, tabStop: true),
        C("IDC_HASH_TOOLBAR", .toolbar, tabStop: true),
        C("IDC_SELECT", .pushButton, tabStop: true),
        C("IDS_IMAGE_OPTION_TXT", .other, group: true),
        C("IDC_IMAGE_OPTION", .comboBox, tabStop: true),
        C("IDC_PERSISTENCE_SLIDER", .trackbar, tabStop: true),
        C("IDC_PERSISTENCE_SIZE", .edit, tabStop: true),
        C("IDC_PERSISTENCE_UNITS", .comboBox, tabStop: true),
        C("IDS_PARTITION_TYPE_TXT", .other, group: true),
        C("IDC_PARTITION_TYPE", .comboBox, tabStop: true),
        C("IDS_TARGET_SYSTEM_TXT", .other, group: true),
        C("IDC_TARGET_SYSTEM", .comboBox, tabStop: true),
        C("IDC_ADVANCED_DEVICE_TOOLBAR", .toolbar, tabStop: true),
        C("IDS_CSM_HELP_TXT", .other, group: true),
        C("IDC_LIST_USB_HDD", .checkBox, tabStop: true),
        C("IDC_OLD_BIOS_FIXES", .checkBox, tabStop: true),
        C("IDC_UEFI_MEDIA_VALIDATION", .checkBox, tabStop: true),
        C("IDS_FORMAT_OPTIONS_TXT", .other),
        C("IDS_LABEL_TXT", .other, group: true),
        C("IDC_LABEL", .edit, tabStop: true),
        C("IDS_FILE_SYSTEM_TXT", .other, group: true),
        C("IDC_FILE_SYSTEM", .comboBox, tabStop: true),
        C("IDS_CLUSTER_SIZE_TXT", .other, group: true),
        C("IDC_CLUSTER_SIZE", .comboBox, tabStop: true),
        C("IDC_ADVANCED_FORMAT_TOOLBAR", .toolbar, tabStop: true),
        C("IDC_QUICK_FORMAT", .checkBox, tabStop: true),
        C("IDC_EXTENDED_LABEL", .checkBox, tabStop: true),
        C("IDC_BAD_BLOCKS", .checkBox, tabStop: true),
        C("IDC_NB_PASSES", .comboBox, tabStop: true),
        C("IDS_STATUS_TXT", .other),
        C("IDC_PROGRESS", .other),
        C("IDC_MULTI_TOOLBAR", .toolbar, tabStop: true),
        C("IDC_START", .defPushButton, tabStop: true),
        C("IDCANCEL", .pushButton, tabStop: true),
        C("IDC_STATUS", .other),
    ]

    /// IDD_DIALOG opened with the advanced drive properties shown, until they are first toggled.
    public static var mainStartingExpanded: [DialogControl] {
        DialogNavigation.setWindowPos(main, "IDS_CSM_HELP_TXT", after: "IDC_TARGET_SYSTEM")
    }

    /// IDD_ABOUTBOX: the blurb rich edit has no WS_TABSTOP (0x884), the copyrights one has.
    public static let about: [DialogControl] = [
        C("IDC_ABOUT_ICON", .other),
        C("IDC_ABOUT_BLURB", .richEdit),
        C("IDC_ABOUT_COPYRIGHTS", .richEdit, tabStop: true),
        C("IDC_ABOUT_LICENSE", .pushButton, tabStop: true, group: true),
        C("IDOK", .defPushButton, tabStop: true, group: true),
    ]

    /// IDD_LICENSE: the Close button comes first.
    public static let license: [DialogControl] = [
        C("IDCANCEL", .defPushButton, tabStop: true),
        C("IDC_LICENSE_TEXT", .edit, tabStop: true),
    ]

    /// IDD_LOG
    public static let log: [DialogControl] = [
        C("IDC_LOG_EDIT", .edit, tabStop: true),
        C("IDC_LOG_CLEAR", .pushButton, tabStop: true),
        C("IDC_LOG_SAVE", .pushButton, tabStop: true),
        C("IDCANCEL", .defPushButton, tabStop: true),
    ]

    /// IDD_HASH: the read-only EDITTEXTs are tab stops (and select their text when tabbed to).
    public static let hash: [DialogControl] = [
        C("IDS_MD5", .other, group: true), C("IDC_MD5", .edit, tabStop: true),
        C("IDS_SHA1", .other, group: true), C("IDC_SHA1", .edit, tabStop: true),
        C("IDS_SHA256", .other, group: true), C("IDC_SHA256", .edit, tabStop: true),
        C("IDOK", .defPushButton, tabStop: true, group: true),
        C("IDS_SHA512", .other, group: true), C("IDC_SHA512", .edit, tabStop: true),
    ]

    /// IDD_NOTIFICATION: IDNO is the default button and comes first.
    public static let notification: [DialogControl] = [
        C("IDC_NOTIFICATION_LINE", .other, group: true),
        C("IDC_STATIC", .other, group: true),
        C("IDC_NOTIFICATION_ICON", .other),
        C("IDC_NOTIFICATION_TEXT", .other, group: true),
        C("IDNO", .defPushButton, tabStop: true),
        C("IDC_MORE_INFO", .pushButton, tabStop: true),
        C("IDYES", .pushButton, tabStop: true),
        C("IDC_DONT_DISPLAY_AGAIN", .checkBox, tabStop: true),
        C("IDABORT", .pushButton, tabStop: true),
    ]

    /// IDD_SELECTION with `choices` rows. SelectionCallback moves the username edit and the edition combo right after
    /// their rows (SetWindowPos(hCtrl, hChoice), stdlg.c:973, 990). The choices are radio buttons (each WS_TABSTOP,
    /// only the first WS_GROUP) or check boxes. Unused, both stay at the end of the template: the edit hidden, the
    /// combo visible but 0 DLU wide (rufus.rc), so Tab and the arrow keys of the last choice reach an invisible combo
    /// box, as in Rufus.
    public static func selection(choices: Int, checkboxes: Bool, usernameIndex: Int = 0, editionIndex: Int = 0) -> [DialogControl] {
        var c: [DialogControl] = [
            C("IDC_SELECTION_LINE", .other, group: true),
            C("IDC_STATIC", .other, group: true),
            C("IDC_SELECTION_ICON", .other),
            C("IDC_SELECTION_TEXT", .other, group: true),
            C("IDOK", .defPushButton, tabStop: true),
            C("IDCANCEL", .pushButton, tabStop: true),
        ]
        for i in 0..<min(choices, 16) {
            c.append(C("IDC_SELECTION_CHOICE\(i + 1)", checkboxes ? .checkBox : .radioButton, tabStop: true, group: i == 0))
            if usernameIndex == i + 1 { c.append(C("IDC_SELECTION_USERNAME", .edit, tabStop: true)) }
            if editionIndex == i + 1 { c.append(C("IDC_SELECTION_EDITION", .comboBox, tabStop: true)) }
        }
        let rows = 1...max(1, min(choices, 16))
        if !rows.contains(usernameIndex) { c.append(C("IDC_SELECTION_USERNAME", .edit, tabStop: true)) }
        if !rows.contains(editionIndex) { c.append(C("IDC_SELECTION_EDITION", .comboBox, tabStop: true)) }
        return c
    }

    /// IDD_LIST: the OK button is a plain PUSHBUTTON (IsDialogMessage sends IDOK for Return).
    public static func list(items: Int) -> [DialogControl] {
        var c: [DialogControl] = [
            C("IDC_LIST_LINE", .other, group: true),
            C("IDC_STATIC", .other, group: true),
            C("IDC_LIST_ICON", .other),
            C("IDC_LIST_TEXT", .other, group: true),
            C("IDOK", .pushButton, tabStop: true),
        ]
        for i in 0..<min(items, 16) { c.append(C("IDC_LIST_ITEM\(i + 1)", .other, group: true)) }
        return c
    }

    /// IDD_UPDATE_POLICY
    public static let updatePolicy: [DialogControl] = [
        C("IDI_ICON", .other),
        C("IDC_POLICY", .richEdit, tabStop: true),
        C("IDS_UPDATE_SETTINGS_GRP", .other),
        C("IDS_UPDATE_FREQUENCY_TXT", .other, group: true),
        C("IDC_UPDATE_FREQUENCY", .comboBox, tabStop: true),
        C("IDS_INCLUDE_BETAS_TXT", .other, group: true),
        C("IDC_INCLUDE_BETAS", .comboBox, tabStop: true),
        C("IDS_CHECK_NOW_GRP", .other),
        C("IDC_CHECK_NOW", .pushButton, tabStop: true),
        C("IDCANCEL", .defPushButton, tabStop: true, group: true),
    ]

    /// IDD_NEW_VERSION: Close comes first; the release notes rich edit has no WS_TABSTOP, the URL edit has.
    public static let newVersion: [DialogControl] = [
        C("IDCANCEL", .pushButton, tabStop: true, group: true),
        C("IDC_RELEASE_NOTES", .richEdit),
        C("IDS_NEW_VERSION_NOTES_GRP", .other),
        C("IDS_NEW_VERSION_AVAIL_TXT", .other, group: true),
        C("IDC_YOUR_VERSION", .other, group: true),
        C("IDC_LATEST_VERSION", .other, group: true),
        C("IDC_WEBSITE", .other, group: true),
        C("IDS_NEW_VERSION_DOWNLOAD_GRP", .other),
        C("IDC_DOWNLOAD_URL", .edit, tabStop: true),
        C("IDC_PROGRESS", .other),
        C("IDC_DOWNLOAD", .defPushButton, tabStop: true, group: true),
    ]
}

/// Fido's WPF window: KeyboardNavigation in logical order. $XMLGrid's children are Continue, Back, the version title
/// and combo, then each Add-Entry inserts its title and combo at 2 * $Stage + 2 (before the check box), so the
/// buttons come before the combos. The window cycles (KeyboardNavigation.TabNavigation="Cycle" on a Window).
public enum FidoTabOrder {
    /// The focusable elements in tab order for `stage` added combos (0…4): "CONTINUE", "BACK", "C0"…"C<stage>", "CHECK".
    public static func elements(stage: Int) -> [String] {
        ["CONTINUE", "BACK"] + (0...max(0, min(stage, 4))).map { "C\($0)" } + ["CHECK"]
    }

    /// Every element the window can have, in tab order (the GUI skips the hidden and disabled ones).
    public static let template: [DialogControl] = elements(stage: 4).map {
        DialogControl($0, $0.hasPrefix("C") && $0 != "CHECK" && $0 != "CONTINUE" ? .comboBox : $0 == "CHECK" ? .checkBox : .pushButton,
                      tabStop: true)
    }
}
