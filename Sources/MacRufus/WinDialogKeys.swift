import AppKit
import RufusCore

/// A control that can take the dialog focus without being an NSControl (or whose enabled state is its own).
@MainActor
protocol DialogFocusable: AnyObject {
    var dialogEnabled: Bool { get }
}

extension NSView {
    /// EnableWindow(FALSE) or ShowWindow(SW_HIDE) of the focus window leaves the focus to the dialog itself
    /// (win32u/window.c: "A disabled window can't have the focus", "Revert focus to parent"); the next Tab starts
    /// from the first tab stop. AppKit would move it to the next key view instead: call before disabling or hiding.
    @MainActor
    func dropDialogFocus() {
        guard let w = window else { return }
        var r = w.firstResponder as? NSView
        if let t = r as? NSText, t.isFieldEditor { r = t.delegate as? NSView }
        if let r, r === self || r.isDescendant(of: self) { w.makeFirstResponder(nil) }
    }
}

/// IsDialogMessage() for one MacRufus window: Tab / Shift+Tab, the arrow keys, Return and Esc as the Windows dialog
/// manager handles them, over the controls of the dialog template in z-order (RufusCore `DialogTemplates`). It runs
/// from a local event monitor, before AppKit's own key view loop, so it neither needs nor depends on macOS' "Keyboard
/// navigation" setting (Full Keyboard Access), which decides whether AppKit tabs to buttons and pop-up buttons.
///
/// - Tab goes to the next visible, enabled WS_TABSTOP control (GetNextDlgTabItem) and selects the text of an edit
///   (DLGC_HASSETSEL); an open drop-down list closes first, keeping its highlighted item.
/// - The arrow keys go to the next control of the group (GetNextDlgGroupItem) unless the focused control wants them
///   (DLGC_WANTARROWS: combo boxes, edits, the trackbar, a toolbar, which moves its hot button, a split button, which
///   opens its menu on Up and Down); a radio button that gets the focus this way is checked. Statics, icons, group
///   boxes, progress bars and the status bar take the focus too, as on Windows, and show none: Tab goes on from
///   their place in the z-order, Return presses the default button, other keys do nothing.
/// - Return presses the focused push button, else the default one (DM_GETDEFID) if it is enabled, else sends IDOK.
///   A focused push button shows the default button's border, which goes back to the default one when the focus
///   leaves the push buttons (DIALOG_FixChildrenOnChangeFocus / DEFDLG_SetDefButton).
/// - Esc sends IDCANCEL.
@MainActor
final class DialogKeys: NSObject {
    struct Entry {
        let control: DialogControl
        let views: [NSView]
    }

    private(set) weak var window: NSWindow?
    /// The controls in z-order
    private(set) var entries: [Entry]
    /// DM_GETDEFID
    weak var defaultButton: NSButton?
    /// WM_COMMAND IDCANCEL (Esc); nil when the dialog ignores it
    var onCancel: (() -> Void)?
    /// WM_COMMAND IDOK, for Return in a dialog without a default button
    var onOK: (() -> Void)?
    /// Fido's WPF window: KeyboardNavigation instead of the dialog manager
    let wpf: Bool
    private var observation: NSKeyValueObservation?
    /// The focus set before the window was shown, set again once it is key (AppKit picks a key view of its own then)
    private var initialFocus: (index: Int, view: Int, select: Bool)?

    private static let registry = NSMapTable<NSWindow, DialogKeys>.weakToStrongObjects()
    private static var monitor: Any?

    static func of(_ w: NSWindow?) -> DialogKeys? { w.flatMap { registry.object(forKey: $0) } }
    /// The dialogs whose window is open.
    static var all: [DialogKeys] {
        (registry.objectEnumerator()?.allObjects as? [DialogKeys] ?? []).filter { $0.window?.isVisible == true }
    }
    func has(_ id: String) -> Bool { entries.contains { $0.control.id == id && !$0.views.isEmpty } }

    /// Installs the dialog manager on `window` for `template`, whose controls are the views of `views` (by id); ids
    /// without a view are kept for the groups they delimit.
    init(window: NSWindow, template: [DialogControl], views: [String: [NSView]], defaultButton: NSButton? = nil, wpf: Bool = false) {
        self.window = window
        entries = template.map { Entry(control: $0, views: views[$0.id] ?? []) }
        self.defaultButton = defaultButton
        self.wpf = wpf
        super.init()
        Self.registry.setObject(self, forKey: window)
        Self.installMonitor()
        // A multi-button toolbar is one window on Windows: TB_ENABLEBUTTON never takes its focus away, so a button can
        // keep it while disabled (when no other one is enabled, or before the highlight moves on)
        for e in entries where e.control.kind == .toolbar && e.views.count > 1 {
            for case let b as ToolbarButton in e.views { b.focusableWhenDisabled = true }
        }
        // A static can have the focus on Windows; AppKit's labels, image views and plain views cannot
        for e in entries where e.control.kind == .other {
            for v in e.views where !v.subviews.contains(where: { $0 is StaticFocus }) {
                let f = StaticFocus(frame: v.bounds)
                f.autoresizingMask = [.width, .height]
                v.addSubview(f)
            }
        }
        // The AppKit key view loop in the same order (VoiceOver and anything that asks AppKit for the next key view)
        window.autorecalculatesKeyViewLoop = false
        let loop = entries.filter { $0.control.tabStop || $0.control.kind == .radioButton }.flatMap { e in e.views.map(focusTarget) }
        for (i, v) in loop.enumerated() { v.nextKeyView = loop[(i + 1) % loop.count] }
        observation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.focusChanged() }
        }
        if wpf {
            // A WPF window has no keyboard focus until Tab or a click (Fido focuses nothing), where AppKit would pick
            // the first key view when the window is first made key
            window.initialFirstResponder = window.contentView
        }
        NotificationCenter.default.addObserver(self, selector: #selector(becameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
    }

    /// WM_ACTIVATE: DEFDLG_RestoreFocus gives the focus back to the control that had it, which for a multi-button
    /// toolbar makes its first enabled button hot again (Rufus on Windows 11: the language button after the About
    /// box, the log button after a prompt while the others are disabled). A dialog that lost its focus (the focused
    /// control was disabled, as the hash toolbar is by the hash it starts) gives it to its first tab stop.
    @objc private func becameKey(_ n: Notification) {
        if initialFocus != nil { firstActivation(); return }
        guard !wpf, let w = window else { return }
        if let f = focused {
            let j = toolbarFocusView(f.index)
            if entries[f.index].control.kind == .toolbar && entries[f.index].views.count > 1 && j != f.view {
                focus(index: f.index, view: j, select: false)
            }
        } else if w.firstResponder === w || w.firstResponder == nil {
            focusFirst(select: false)
        }
    }

    /// SetWindowPos(id, after) without SWP_NOZORDER: the control moves in the z-order, which the arrow keys follow.
    func setWindowPos(_ id: String, after: String) {
        let order = DialogNavigation.setWindowPos(controls, id, after: after).map(\.id)
        entries = order.compactMap { id in entries.first { $0.control.id == id } }
    }

    /// TOOLBAR_SetFocus: the button a multi-button toolbar makes hot when it gets the focus.
    private func toolbarFocusView(_ i: Int) -> Int {
        let e = entries[i]
        guard e.control.kind == .toolbar, e.views.count > 1 else { return 0 }
        return DialogNavigation.toolbarFocusItem(enabled: e.views.map { ($0 as? NSControl)?.isEnabled ?? true })
    }

    /// The hot button of the focused toolbar was disabled (TB_ENABLEBUTTON): the next enabled one becomes hot.
    func toolbarButtonDisabled(_ b: NSView) {
        guard let i = entries.firstIndex(where: { $0.control.kind == .toolbar && $0.views.count > 1 && $0.views.contains { $0 === b } }),
              let j = entries[i].views.firstIndex(where: { $0 === b }) else { return }
        let n = DialogNavigation.toolbarItemAfterDisable(j, enabled: entries[i].views.map { ($0 as? NSControl)?.isEnabled ?? true })
        if n != j { focus(index: i, view: n, select: false) }
    }

    private func firstActivation() {
        guard let f = initialFocus else { return }
        initialFocus = nil
        // After the ordering front of a modal window, where AppKit's _setUpFirstResponder picks the first text field
        RunLoop.main.perform(inModes: [.common, .modalPanel]) {
            MainActor.assumeIsolated { self.focus(index: f.index, view: f.view, select: f.select) }
        }
    }

    // MARK: State

    private func state(_ e: Entry) -> DialogControlState {
        guard let v = e.views.first, let w = window, v.window === w else { return .hidden }
        let visible = !v.isHiddenOrHasHiddenAncestor
        let enabled: Bool
        if e.control.kind == .toolbar && e.views.count > 1 { enabled = true }     // TB_ENABLEBUTTON, not EnableWindow
        else if let f = v as? DialogFocusable { enabled = f.dialogEnabled }
        else if let c = v as? NSControl { enabled = c.isEnabled }
        else { enabled = true }
        return DialogControlState(visible: visible, enabled: enabled, checked: (v as? NSButton)?.state == .on)
    }

    private var states: [DialogControlState] { entries.map(state) }
    private var controls: [DialogControl] { entries.map(\.control) }

    /// The view that becomes first responder for `v`: the text view of a scrolling or read-only text box, the
    /// focus holder of a static.
    private func focusTarget(_ v: NSView) -> NSView {
        if let s = v as? NSScrollView, let d = s.documentView { return d }
        if let r = v as? WinReadOnlyEdit { return r.tv }
        if let f = v.subviews.first(where: { $0 is StaticFocus }) { return f }
        return v
    }

    /// The first responder as one of our views (an edit being edited has the field editor as first responder).
    private var focusedView: NSView? {
        guard var r = window?.firstResponder as? NSView else { return nil }
        if let t = r as? NSText, t.isFieldEditor, let d = t.delegate as? NSView { r = d }
        return r
    }

    /// The entry that has the focus, and which of its views.
    private var focused: (index: Int, view: Int)? {
        guard let r = focusedView else { return nil }
        for (i, e) in entries.enumerated() {
            if let j = e.views.firstIndex(where: { r === $0 || r.isDescendant(of: $0) }) { return (i, j) }
        }
        return nil
    }

    // MARK: Focus

    /// WM_NEXTDLGCTL(hCtrl, TRUE): DEFDLG_SetFocus selects all of an edit's text. `select: false` is the plain
    /// SetFocus of DEFDLG_RestoreFocus (a dialog whose WM_INITDIALOG returned FALSE).
    func focus(_ id: String, select: Bool = true, ifEnabled: Bool = false) {
        guard let i = entries.firstIndex(where: { $0.control.id == id }) else { return }
        if ifEnabled { let s = state(entries[i]); guard s.visible && s.enabled else { return } }
        focus(index: i, view: toolbarFocusView(i), select: select)
    }

    private func focus(index i: Int, view j: Int = 0, select: Bool = true) {
        let e = entries[i]
        guard e.views.indices.contains(j), let w = window else { return }
        let target = focusTarget(e.views[j])
        if let f = target as? StaticFocus {
            f.taking = true
            w.makeFirstResponder(f)
            f.taking = false
        } else {
            w.makeFirstResponder(target)
        }
        if !w.isVisible {
            w.initialFirstResponder = target
            initialFocus = (i, j, select)
        }
        if select && e.control.hasSetSel {
            if let tv = target as? NSTextView { tv.selectAll(nil) } else if let tf = target as? NSTextField {
                if let ed = tf.currentEditor() { ed.selectAll(nil) } else { tf.selectText(nil) }
            }
        } else if let tv = target as? NSTextView {
            tv.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    /// The first tab stop (WM_INITDIALOG returning TRUE, or DEFDLG_RestoreFocus).
    func focusFirst(select: Bool = true) {
        if let i = DialogNavigation.firstTabItem(controls, states) { focus(index: i, view: toolbarFocusView(i), select: select) }
    }

    /// The default button style follows the focus: a focused push button has it, otherwise the dialog's default one.
    private func focusChanged() {
        let f = focused
        if !wpf {
            var target = defaultButton as? WinButton
            if let f, entries[f.index].control.isPushButton, let b = entries[f.index].views[f.view] as? WinButton { target = b }
            for e in entries where e.control.isPushButton {
                for case let b as WinButton in e.views where b.isDefault != (b === target) { b.isDefault = (b === target) }
            }
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FOCUSLOG"] == "1" {
            let name = f.map { entries[$0.index].views.count > 1 ? "\(entries[$0.index].control.id)[\($0.view)]" : entries[$0.index].control.id }
                ?? (window?.firstResponder === window ? "(window)" : String(describing: type(of: window?.firstResponder as Any)))
            print("[focus] \(window?.title ?? "?"): \(name)")
            fflush(stdout)
        }
        #endif
    }

    // MARK: Keys

    private static func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
            MainActor.assumeIsolated { DialogKeys.handle(e) } ? nil : e
        }
    }

    /// Returns whether the key was used.
    private static func handle(_ e: NSEvent) -> Bool {
        guard let w = e.window, w.isKeyWindow, let keys = of(w) else { return false }
        if let m = NSApp.modalWindow, m !== w { return false }
        return keys.key(e)
    }

    private func key(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        let code = Int(e.keyCode)
        let f = focused
        let fv = f.map { entries[$0.index].views[$0.view] }
        // An open drop-down list has the keys, except Tab (the combo box does not ask for it: the focus moves on)
        if let c = fv as? WinCombo, c.isDropped, code != 48 { return false }
        switch code {
        case 48 where mods.isEmpty || mods == .shift:                          // VK_TAB
            tab(previous: mods == .shift)
            return true
        case 123...126:                                                         // VK_LEFT, VK_RIGHT, VK_DOWN, VK_UP
            guard mods.isEmpty, let f else { return false }
            KeyboardCues.keyboardUsed(in: window)
            return wpf ? wpfArrow(code, from: f) : arrow(code, from: f)
        case 36, 76:                                                            // VK_RETURN
            guard mods.isEmpty else { return false }
            if wpf {
                if let b = fv as? WpfButton, b.isEnabled { b.performClick(nil) }
                return true
            }
            if let f, entries[f.index].control.isPushButton, let b = fv as? NSButton {
                if b.isEnabled { b.performClick(nil) }
            } else if let d = defaultButton {
                if d.isEnabled && !d.isHiddenOrHasHiddenAncestor { d.performClick(nil) }
            } else {
                onOK?()
            }
            return true
        case 53 where mods.isEmpty:                                             // VK_ESCAPE
            if wpf { return true }
            onCancel?()
            return true
        case 49 where mods.isEmpty:                                             // VK_SPACE on a toolbar: its hot button
            guard let f, entries[f.index].control.kind == .toolbar, let b = fv as? NSButton else { return false }
            if b.isEnabled { b.performClick(nil) }
            return true
        default:
            return false
        }
    }

    /// Tab / Shift+Tab
    func tab(previous: Bool) {
        KeyboardCues.keyboardUsed(in: window)
        moveFocus(previous: previous)
    }

    /// WM_NEXTDLGCTL(previous, FALSE)
    func moveFocus(previous: Bool) {
        let f = focused
        // WM_KILLFOCUS rolls the list up (CBRollUp without a selection reset): the item highlighted in it stays
        if let f, let c = entries[f.index].views[f.view] as? WinCombo, c.isDropped { c.dropList?.commitHighlighted() }
        guard let n = DialogNavigation.nextTabItem(controls, states, from: f?.index, previous: previous) else { return }
        focus(index: n, view: toolbarFocusView(n))
    }

    private func arrow(_ code: Int, from f: (index: Int, view: Int)) -> Bool {
        let e = entries[f.index]
        let previous = code == 123 || code == 126
        if e.control.kind == .toolbar {
            // TOOLBAR_SetRelativeHotItem: the next enabled button, wrapping around
            let n = e.views.count
            guard n > 1 else { return true }
            for step in 1..<n {
                let j = ((previous ? f.view - step : f.view + step) % n + n) % n
                if let b = e.views[j] as? NSButton, b.isEnabled, !b.isHidden { focus(index: f.index, view: j); break }
            }
            return true
        }
        if let b = e.views[f.view] as? WinButton, b.split {
            // BS_SPLITBUTTON: DLGC_WANTARROWS; Up and Down send BCN_DROPDOWN (comctl32 button.c), Left and Right nothing
            if b.isEnabled && (code == 125 || code == 126) { b.onDropdown?() }
            return true
        }
        if e.control.wantsArrows { return false }
        let j = DialogNavigation.nextGroupItem(controls, states, from: f.index, previous: previous)
        guard j != f.index else { return true }
        if entries[j].control.kind == .radioButton {
            // DLGC_BUTTON | DLGC_RADIOBUTTON: SetFocus, and BM_CLICK if it is an unchecked auto radio button
            focus(index: j, select: false)
            if let r = entries[j].views.first as? NSButton, r.state != .on { r.performClick(nil) }
        } else {
            // WM_NEXTDLGCTL(hwndNext, TRUE): DEFDLG_SetFocus selects all of an edit's text
            focus(index: j, view: toolbarFocusView(j))
        }
        return true
    }

    /// WPF directional navigation (KeyboardNavigation.DirectionalNavigation="Continue"): the nearest focusable
    /// element in that direction. A ComboBox keeps the arrow keys (selection change).
    private func wpfArrow(_ code: Int, from f: (index: Int, view: Int)) -> Bool {
        if entries[f.index].control.kind == .comboBox { return false }
        guard let cur = entries[f.index].views.first else { return true }
        let r = cur.convert(cur.bounds, to: nil)       // window coordinates, y up
        let s = states
        var best: (Int, CGFloat)?
        for (i, e) in entries.enumerated() where i != f.index && s[i].visible && s[i].enabled && e.control.kind != .other {
            guard let v = e.views.first else { continue }
            let o = v.convert(v.bounds, to: nil)
            let primary: CGFloat, overlap: Bool
            switch code {
            case 123: primary = r.minX - o.maxX; overlap = o.maxY > r.minY && o.minY < r.maxY
            case 124: primary = o.minX - r.maxX; overlap = o.maxY > r.minY && o.minY < r.maxY
            case 126: primary = o.minY - r.maxY; overlap = o.maxX > r.minX && o.minX < r.maxX
            default: primary = r.minY - o.maxY; overlap = o.maxX > r.minX && o.minX < r.maxX
            }
            guard primary >= -1 else { continue }
            let score = primary + (overlap ? 0 : 10_000)
            if best == nil || score < best!.1 { best = (i, score) }
        }
        if let b = best { focus(index: b.0) }
        return true
    }
}

/// The keyboard focus of a static (label, icon, group box, progress bar, status bar), which on Windows takes the focus
/// from the arrow keys (GetNextDlgGroupItem) and shows none. It covers its static and lets the mouse through: a click
/// never focuses a static (DefWindowProc does not call SetFocus). VoiceOver sees the static it belongs to.
@MainActor
final class StaticFocus: NSView {
    /// Set by DialogKeys around makeFirstResponder: only the dialog manager gives a static the focus
    var taking = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        focusRingType = .none
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { taking }
    override var canBecomeKeyView: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override func becomeFirstResponder() -> Bool {
        if let s = superview, let a = NSAccessibility.unignoredAncestor(of: s) {
            NSAccessibility.post(element: a, notification: .focusedUIElementChanged)
        }
        return true
    }
    /// WM_KEYDOWN / WM_CHAR to a static: DefWindowProc ignores them (Rufus' dialogs have no '&' mnemonics)
    override func keyDown(with e: NSEvent) {
        if !e.modifierFlags.intersection([.command, .control]).isEmpty { super.keyDown(with: e) }
    }
}
