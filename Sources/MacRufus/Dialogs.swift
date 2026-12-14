import AppKit
import RufusCore

// The Rufus secondary dialogs (stdlg.c, hash.c, rufus.rc). Every frame comes from RufusDialogLayout, which reproduces
// the WM_INITDIALOG geometry of each dialog with the Windows font metrics.

/// Windows button IDs (the values Notification()/SelectionDialog() return).
enum WinID: Int { case ok = 1, cancel = 2, abort = 3, retry = 4, ignore = 5, yes = 6, no = 7 }

/// MB_* flags used by Rufus.
struct MB: OptionSet {
    let rawValue: Int
    static let ok = MB([]), okCancel = MB(rawValue: 0x01), abortRetryIgnore = MB(rawValue: 0x02)
    static let yesNoCancel = MB(rawValue: 0x03), yesNo = MB(rawValue: 0x04), close = MB(rawValue: 0x0F)
    static let iconError = MB(rawValue: 0x10), iconQuestion = MB(rawValue: 0x20), iconWarning = MB(rawValue: 0x30)
    static let iconInfo = MB(rawValue: 0x40)
    var buttons: Int { rawValue & 0x0F }
    var icon: Int { rawValue & 0xF0 }
}

/// Windows 10 message-box icons, drawn (32 × 32).
enum WinIcon {
    case error, warning, question, info
    func image() -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: true) { r in
            let c = r.insetBy(dx: 1, dy: 1)
            let glyph: String
            switch self {
            case .warning:
                let p = NSBezierPath()
                p.move(to: NSPoint(x: 16, y: 2)); p.line(to: NSPoint(x: 31, y: 29)); p.line(to: NSPoint(x: 1, y: 29)); p.close()
                NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 1).setFill(); p.fill()
                NSColor(srgbRed: 0.69, green: 0.55, blue: 0, alpha: 1).setStroke(); p.lineWidth = 1; p.stroke()
                glyph = "!"
                let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18, weight: .heavy), .foregroundColor: NSColor.black]
                let s = (glyph as NSString).size(withAttributes: a)
                (glyph as NSString).draw(at: NSPoint(x: 16 - s.width / 2, y: 9), withAttributes: a)
                return true
            case .error: NSColor(srgbRed: 0xE8 / 255, green: 0x11 / 255, blue: 0x23 / 255, alpha: 1).setFill(); glyph = "✕"
            case .question: NSColor(srgbRed: 0, green: 0x63 / 255, blue: 0xB1 / 255, alpha: 1).setFill(); glyph = "?"
            case .info: NSColor(srgbRed: 0, green: 0x63 / 255, blue: 0xB1 / 255, alpha: 1).setFill(); glyph = "i"
            }
            NSBezierPath(ovalIn: c).fill()
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: self == .info ? 20 : 18, weight: .bold), .foregroundColor: NSColor.white]
            let s = (glyph as NSString).size(withAttributes: a)
            (glyph as NSString).draw(at: NSPoint(x: 16 - s.width / 2, y: 16 - s.height / 2), withAttributes: a)
            return true
        }
    }
}

/// The Rufus application icon (IDI_ICON) at 32 px, with its 16 px representation.
@MainActor
func rufusIcon() -> NSImage? {
    guard let u = Res.url("icons/rufus-32.png"), let img = NSImage(contentsOf: u) else { return nil }
    if let u16 = Res.url("icons/rufus-16.png"), let r16 = NSImage(contentsOf: u16)?.representations.first { img.addRepresentation(r16) }
    return img
}

/// Base for the modal Rufus dialogs.
@MainActor
class RufusDialog: NSObject, NSWindowDelegate {
    let panel: NSPanel
    let root = FlippedView()
    var result = -1
    let rtl: Bool
    var layout: DialogLayout
    /// id → view, to re-apply a recomputed layout
    var views: [String: NSView] = [:]

    init(title: String, layout: DialogLayout, closable: Bool = false, rtl: Bool = false) {
        self.rtl = rtl
        self.layout = layout
        var style: NSWindow.StyleMask = [.titled]
        if closable { style.insert(.closable) }
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: layout.client), styleMask: style, backing: .buffered, defer: false)
        super.init()
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        root.role = .face
        panel.contentView = root
        if rtl { root.userInterfaceLayoutDirection = .rightToLeft }
    }

    /// Adds a view at the frame of control `id` (mirrored in RTL).
    func place(_ v: NSView, _ id: String) {
        views[id] = v
        root.addSubview(v)
        apply(id)
    }

    func apply(_ id: String) {
        guard let v = views[id] else { return }
        v.frame = rtl ? layout.mirrored(id) : layout[id]
        v.isHidden = layout.hidden.contains(id)
    }

    /// Re-applies a new layout; the dialog keeps its top edge.
    func relayout(_ l: DialogLayout) {
        layout = l
        let f = panel.frame
        panel.setContentSize(l.client)
        panel.setFrameOrigin(NSPoint(x: f.minX, y: f.maxY - panel.frame.height))
        root.frame = NSRect(origin: .zero, size: l.client)
        for id in views.keys { apply(id) }
        root.needsDisplay = true
    }

    /// IsDialogMessage for this dialog over `template` (rufus.rc), with the views placed by id. `cancel` is the
    /// dialog's WM_COMMAND IDCANCEL (Esc), nil when it ignores it.
    @discardableResult
    func installKeys(_ template: [DialogControl], defaultID: String?, cancel: (() -> Void)?) -> DialogKeys {
        let k = DialogKeys(window: panel, template: template, views: views.mapValues { [$0] },
                           defaultButton: defaultID.flatMap { views[$0] as? NSButton })
        k.onCancel = cancel
        return k
    }

    func label(_ s: String, rtl: Bool) -> WinLabel {
        let l = WinLabel(s); l.rtl = rtl; return l
    }

    @objc func buttonPressed(_ sender: NSButton) { finish(sender.tag) }

    func finish(_ code: Int) {
        result = code
        NSApp.stopModal(withCode: .init(code))
        // A modal loop only sees the stop with its next event: without one, a dialog closed from a timer or under a
        // nested modal (the cancel prompt when the operation ends) would stay modal and swallow the user's next click
        if let e = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(e, atStart: false)
        }
        panel.orderOut(nil)
    }

    @discardableResult
    func runModal(parent: NSWindow?) -> Int {
        // CenterDialog(): centred on the parent, 25 px higher
        if let p = parent {
            let f = panel.frame
            panel.setFrameOrigin(NSPoint(x: floor(p.frame.midX - f.width / 2), y: floor(p.frame.midY - f.height / 2) + 25))
        } else { panel.center() }
        NSApp.runModal(for: panel)
        return result
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(WinID.cancel.rawValue); return false }
}

/// IDD_NOTIFICATION (stdlg.c:540-780): the custom message box. Esc does nothing, no close box.
@MainActor
final class NotificationDialog: RufusDialog {
    var moreInfo: (() -> Void)?
    var dontDisplayAgain: WinCheckBox?

    init(type: MB, title: String, text: String, loc: Localization, dontDisplaySetting: Bool = false, moreInfo: (() -> Void)? = nil) {
        let t = { (id: String) in loc.control("IDD_NOTIFICATION", id) ?? id }
        let buttons: RufusDialogLayout.NotificationButtons
        switch type.buttons {
        case MB.okCancel.rawValue: buttons = .okCancel
        case MB.yesNo.rawValue: buttons = .yesNo
        case MB.yesNoCancel.rawValue: buttons = .yesNoCancel
        case MB.ok.rawValue: buttons = .ok
        case MB.abortRetryIgnore.rawValue: buttons = .abortRetryIgnore
        default: buttons = .close
        }
        let L = RufusDialogLayout.notification(text: text, buttons: buttons, moreInfo: moreInfo != nil ? t("IDC_MORE_INFO") : nil,
                                               dontDisplayAgain: dontDisplaySetting)
        super.init(title: title, layout: L, rtl: loc.rtl)
        self.moreInfo = moreInfo
        // IDC_NOTIFICATION_LINE first, the white IDC_STATIC over it
        let line = FlippedView(); line.role = .separator
        place(line, "IDC_NOTIFICATION_LINE")
        let white = FlippedView(); white.role = .window
        place(white, "IDC_STATIC")
        let icon: WinIcon = type.icon == MB.iconError.rawValue ? .error : type.icon == MB.iconWarning.rawValue ? .warning
            : type.icon == MB.iconQuestion.rawValue ? .question : .info
        place(NSImageView(image: icon.image()), "IDC_NOTIFICATION_ICON")
        place(label(text, rtl: rtl), "IDC_NOTIFICATION_TEXT")
        if dontDisplaySetting {
            let cb = WinCheckBox(loc.msg(127), target: nil, action: nil); cb.rtl = rtl
            place(cb, "IDC_DONT_DISPLAY_AGAIN"); dontDisplayAgain = cb
        }
        func btn(_ id: String, _ title: String, _ code: WinID, def: Bool = false) {
            let b = WinButton(title, target: self, action: #selector(buttonPressed(_:)))
            b.tag = code.rawValue
            b.isDefault = def
            place(b, id)
        }
        // IDNO is always the default button
        switch buttons {
        case .okCancel:
            btn("IDYES", "OK", .ok); btn("IDNO", loc.msg(7), .cancel, def: true)
        case .yesNo:
            btn("IDYES", loc.msg(8), .yes); btn("IDNO", loc.msg(9), .no, def: true)
        case .yesNoCancel:
            btn("IDABORT", loc.msg(8), .yes); btn("IDYES", loc.msg(9), .no); btn("IDNO", loc.msg(7), .cancel, def: true)
        case .ok:
            btn("IDNO", "OK", .ok, def: true)
        case .abortRetryIgnore:
            let ari = MacRufusStrings.abortRetryIgnore[loc.locale.code] ?? ("&Abort", "&Retry", "&Ignore")
            btn("IDABORT", ari.0, .abort); btn("IDYES", ari.1, .retry); btn("IDNO", ari.2, .ignore, def: true)
        case .close:
            btn("IDNO", loc.msg(6), .no, def: true)
        }
        if moreInfo != nil {
            let b = WinButton(t("IDC_MORE_INFO"), target: self, action: #selector(more(_:)))
            place(b, "IDC_MORE_INFO")
        }
        // Esc sends IDCANCEL, which NotificationCallback ignores; WM_INITDIALOG returns TRUE: IDNO has the focus
        installKeys(DialogTemplates.notification, defaultID: "IDNO", cancel: nil).focusFirst()
    }

    @objc func more(_ s: Any?) { moreInfo?() }
}

/// IDD_SELECTION (stdlg.c:861-1160): radio or check box choices.
@MainActor
final class SelectionDialog: RufusDialog, NSTextFieldDelegate {
    struct Options {
        var checkboxes = false
        var mask = 0
        var needsAllToProceed = false
        var warningIcon = false
        var tooltips: [String?] = []
        var usernameIndex = 0          // 1-based
        var username = ""
        var editionIndex = 0           // 1-based
        var editions: [(String, Int)] = []
        var editionSelected = 1
        var silentRows: (username: Int, regional: Int, privacy: Int, silent: Int)? = nil   // 1-based, for ShowSilentOption
    }
    var buttons: [NSButton] = []
    var okButton: WinButton!
    var usernameField: WinEdit?
    var editionCombo: WinCombo?
    var opts: Options
    let loc: Localization
    var onOK: ((SelectionDialog) -> Bool)?
    private var input: RufusDialogLayout.SelectionInput

    init(title: String, message: String, choices: [String], options: Options, loc: Localization) {
        opts = options
        self.loc = loc
        var input = RufusDialogLayout.SelectionInput(text: message, choices: choices)
        input.usernameIndex = options.usernameIndex
        input.editionIndex = options.editionIndex
        input.editions = options.editions.map(\.0)
        self.input = input
        super.init(title: title, layout: RufusDialogLayout.selection(input), rtl: loc.rtl)
        // IDC_SELECTION_LINE is painted with the window brush too (WM_CTLCOLORSTATIC tests IDC_NOTIFICATION_LINE)
        let line = FlippedView(); line.role = .window
        place(line, "IDC_SELECTION_LINE")
        let white = FlippedView(); white.role = .window
        place(white, "IDC_STATIC")
        place(NSImageView(image: (opts.warningIcon ? WinIcon.warning : WinIcon.question).image()), "IDC_SELECTION_ICON")
        place(label(message, rtl: rtl), "IDC_SELECTION_TEXT")
        for (i, c) in choices.prefix(16).enumerated() {
            let b = WinCheckBox(c, target: self, action: #selector(choiceChanged(_:)), radio: !opts.checkboxes)
            b.rtl = rtl
            b.tag = i
            // CreateTooltipEx(hDlg, hCtrl, tooltips[i], -1) (stdlg.c:944-947)
            if i < opts.tooltips.count { WinToolTip.set(b, opts.tooltips[i]) }
            buttons.append(b)
            place(b, RufusDialogLayout.choiceID(i))
        }
        if opts.usernameIndex > 0 {
            let f = WinEdit(opts.username)
            f.delegate = self
            place(f, "IDC_SELECTION_USERNAME")
            usernameField = f
        }
        if opts.editionIndex > 0 && !opts.editions.isEmpty {
            let p = WinCombo(target: nil, action: nil)
            var combo = Combo()
            for e in opts.editions { combo.add(e.0, e.1) }
            combo.setCurSel(opts.editionSelected)
            p.set(combo)
            p.rtl = rtl
            place(p, "IDC_SELECTION_EDITION")
            editionCombo = p
        } else {
            // The unused edition combo of rufus.rc: visible, 0 DLU wide, a tab stop after the last choice that shows
            // nothing when it has the focus
            let p = WinCombo(target: nil, action: nil)
            p.alphaValue = 0
            place(p, "IDC_SELECTION_EDITION")
        }
        // Default state
        for (i, b) in buttons.enumerated() {
            if !opts.checkboxes && opts.mask == 0 { b.state = i == 0 ? .on : .off }
            else { b.state = (opts.mask >> i) & 1 != 0 ? .on : .off }
        }
        okButton = WinButton("OK", target: self, action: #selector(okPressed(_:)))
        okButton.isDefault = true
        place(okButton, "IDOK")
        let cancel = WinButton(loc.msg(7), target: self, action: #selector(buttonPressed(_:)))
        cancel.tag = -1
        place(cancel, "IDCANCEL")
        updateOK()
        showSilentOption()
        // WM_INITDIALOG returns TRUE: the first tab stop (OK, or Cancel while OK waits for every box) has the focus
        let template = DialogTemplates.selection(choices: buttons.count, checkboxes: opts.checkboxes, usernameIndex: usernameField != nil ? opts.usernameIndex : 0,
                                                 editionIndex: editionCombo != nil ? opts.editionIndex : 0)
        installKeys(template, defaultID: "IDOK", cancel: { [unowned self] in self.finish(-1) }).focusFirst()
    }

    @objc func choiceChanged(_ s: NSButton) {
        if !opts.checkboxes { for b in buttons where b !== s { b.state = .off }; s.state = .on }
        updateOK()
        showSilentOption()
    }

    func updateOK() {
        guard opts.needsAllToProceed else { return }
        okButton.isEnabled = buttons.enumerated().allSatisfy { layout.hidden.contains(RufusDialogLayout.choiceID($0.offset)) || $0.element.state == .on }
    }

    /// ShowSilentOption (stdlg.c:841-859): the silent row is visible only when username, regional and privacy are checked.
    func showSilentOption() {
        guard let s = opts.silentRows else { return }
        let show = buttons[s.username - 1].state == .on && buttons[s.regional - 1].state == .on && buttons[s.privacy - 1].state == .on
        guard show != input.silentShown else { return }
        input.silentShown = show
        relayout(RufusDialogLayout.selection(input))
    }

    var mask: Int {
        var m = 0
        for (i, b) in buttons.enumerated() where !layout.hidden.contains(RufusDialogLayout.choiceID(i)) && b.state == .on { m |= 1 << i }
        return m
    }

    @objc func okPressed(_ s: Any?) {
        if let cb = onOK, !cb(self) { return }
        finish(mask)
    }

    override func buttonPressed(_ sender: NSButton) { finish(-1) }
    override func windowShouldClose(_ sender: NSWindow) -> Bool { finish(-1); return false }
}

/// IDD_LIST (stdlg.c:1166-1275): message + up to 16 path-ellipsised rows, OK only.
@MainActor
final class ListDialog: RufusDialog {
    init(title: String, message: String, items: [String], loc: Localization) {
        super.init(title: title, layout: RufusDialogLayout.list(text: message, items: items), rtl: loc.rtl)
        let line = FlippedView(); line.role = .separator
        place(line, "IDC_LIST_LINE")
        let white = FlippedView(); white.role = .window
        place(white, "IDC_STATIC")
        place(NSImageView(image: WinIcon.warning.image()), "IDC_LIST_ICON")
        place(label(message, rtl: rtl), "IDC_LIST_TEXT")
        for (i, it) in items.prefix(16).enumerated() {
            let r = label(it, rtl: rtl); r.pathEllipsis = true
            place(r, "IDC_LIST_ITEM\(i + 1)")
        }
        let ok = WinButton("OK", target: self, action: #selector(buttonPressed(_:)))
        ok.tag = WinID.ok.rawValue; ok.isDefault = true
        place(ok, "IDOK")
        // A plain PUSHBUTTON: Return sends IDOK; IDCANCEL ends the dialog with r = -1 (ListCallback)
        let k = installKeys(DialogTemplates.list(items: items.count), defaultID: nil, cancel: { [unowned self] in self.finish(-1) })
        k.onOK = { [unowned self] in self.finish(WinID.ok.rawValue) }
        k.focusFirst()
    }
}

/// A read-only edit (ES_READONLY): dialog background, 1 px border, selectable text. Multiline ones wrap like the
/// Windows edit control (words, or characters for a word longer than the line).
final class WinReadOnlyEdit: NSView, ThemeAware {
    /// Copies without the line separators inserted at the wrap points.
    final class TV: NSTextView {
        override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            let s = (string as NSString).substring(with: selectedRange()).replacingOccurrences(of: "\u{2028}", with: "")
            pboard.clearContents()
            return pboard.setString(s, forType: .string)
        }
    }
    let tv = TV()
    let font: WinFont
    let multiline: Bool
    var lineHeight: CGFloat { CGFloat(WinFontMetrics.of(font).height) }
    init(_ s: String, font: WinFont, multiline: Bool) {
        self.font = font
        self.multiline = multiline
        super.init(frame: .zero)
        tv.isEditable = false; tv.isSelectable = true
        tv.drawsBackground = false
        tv.focusRingType = .none
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.isHorizontallyResizable = false; tv.isVerticallyResizable = false
        addSubview(tv)
        set(s)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func set(_ s: String) {
        let m = WinFontMetrics.of(font)
        // The longest visual line decides the font size so that every line fits its Windows width
        let inner = Int(max(bounds.width - 6, 1))
        let lines = multiline ? wrapped(s, width: inner) : [s]
        let widest = lines.max { m.width($0) < m.width($1) } ?? s
        let f = WinText.font(for: widest, font, available: CGFloat(inner))
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lineHeight; para.maximumLineHeight = lineHeight
        para.lineBreakMode = multiline ? .byCharWrapping : .byClipping
        tv.textStorage?.setAttributedString(NSAttributedString(string: multiline ? lines.joined(separator: "\u{2028}") : s,
            attributes: [.font: f, .foregroundColor: Win.text, .paragraphStyle: para, .baselineOffset: 0]))
        needsLayout = true
    }

    /// Edit control word wrap: break at spaces, split words longer than the line.
    func wrapped(_ s: String, width: Int) -> [String] {
        let m = WinFontMetrics.of(font)
        var out: [String] = []
        for l in m.wrap(s, width: width, noPrefix: true) {
            var cur = ""
            for ch in l {
                if !cur.isEmpty && m.width(cur + String(ch)) > width { out.append(cur); cur = "" }
                cur.append(ch)
            }
            out.append(cur)
        }
        return out
    }

    override func layout() {
        super.layout()
        // 1 px border + 2 px margin; single line edits centre their line
        let top: CGFloat = multiline ? 2 : floor((bounds.height - lineHeight) / 2)
        tv.frame = NSRect(x: 3, y: top, width: bounds.width - 6, height: bounds.height - top - 1)
        tv.textContainer?.containerSize = NSSize(width: tv.frame.width + 2, height: .greatestFiniteMagnitude)
    }
    override func draw(_ dirtyRect: NSRect) {
        Win.face.setFill(); bounds.fill()
        (Theme.dark ? Win.edge : Win.rgb(0x7A7A7A)).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
    func themeChanged() {
        if let ts = tv.textStorage { ts.addAttribute(.foregroundColor, value: Win.text, range: NSRange(location: 0, length: ts.length)) }
    }
}

/// IDD_HASH (hash.c:1887-1964). Labels are English (no loc group), Courier New 9 pt fields.
@MainActor
final class HashDialog: RufusDialog {
    init(fileName: String, md5: String, sha1: String, sha256: String, sha512: String?, loc: Localization) {
        super.init(title: fileName, layout: RufusDialogLayout.hash(md5: md5, sha1: sha1), closable: true)
        let rows: [(String, String, String, Bool)] = [("IDS_MD5", "MD5:", md5, false), ("IDS_SHA1", "SHA1:", sha1, false),
                                                      ("IDS_SHA256", "SHA256:", sha256, true),
                                                      ("IDS_SHA512", "SHA512:", sha512 ?? loc.msg(311, "<Alt>-<H>"), true)]
        for (lid, name, value, multi) in rows {
            place(WinLabel(name), lid)
            let e = WinReadOnlyEdit("", font: .courierNew9, multiline: multi)
            place(e, lid.replacingOccurrences(of: "IDS_", with: "IDC_"))
            e.set(value)
        }
        let ok = WinButton("OK", target: self, action: #selector(buttonPressed(_:)))
        ok.tag = WinID.ok.rawValue; ok.isDefault = true
        place(ok, "IDOK")
        // HashCallback: SendMessage(hDlg, WM_NEXTDLGCTL, IDOK); Esc is IDCANCEL
        installKeys(DialogTemplates.hash, defaultID: "IDOK", cancel: { [unowned self] in self.finish(WinID.cancel.rawValue) }).focus("IDOK")
    }
}

/// A scrolling rich/plain text box (RichEdit20W or a multiline read-only EDITTEXT) with Rufus' WS_VSCROLL bar: an
/// edit control always shows it (disabled when there is nothing to scroll), a rich edit only when the text overflows
/// (no ES_DISABLENOSCROLL). In a mirrored (RTL) dialog the bar is on the left.
/// `background` and `text` are re-applied when the light/dark mode changes while the box is open.
@MainActor
func textBox(_ s: NSAttributedString, background: @escaping @MainActor () -> NSColor, text: TextBoxView.Colors = .dialogText,
             edge: WinScrollView.Edge, richEdit: Bool = true, rtl: Bool = false) -> (WinScrollView, NSTextView) {
    let tv = TextBoxView()
    tv.textStorage?.setAttributedString(s)
    tv.isEditable = false; tv.isSelectable = true
    tv.drawsBackground = true; tv.backgroundColor = background()
    tv.textContainerInset = NSSize(width: 1, height: 1)
    tv.isVerticallyResizable = true; tv.autoresizingMask = [.width]
    let sv = WinScrollView(edge: edge)
    tv.focusRingType = .none; sv.focusRingType = .none
    sv.documentView = tv
    sv.autohidesScrollers = richEdit
    sv.leftScroller = rtl
    sv.fill = background()
    sv.verticalLineScroll = ceil(tv.layoutManager?.defaultLineHeight(for: WinText.base(Win.dialogFont)) ?? 15)
    tv.box = sv
    tv.background = background
    tv.colors = text
    return (sv, tv)
}

/// The text view of a textBox(), which follows a live light/dark switch.
final class TextBoxView: NSTextView, ThemeAware {
    enum Colors {
        /// Every run in Win.text (and its emboldening stroke)
        case dialogText
        /// Rich text that keeps its own colours in light mode and is drawn in Win.text in dark mode (release notes)
        case richText(original: NSAttributedString)
    }
    weak var box: WinScrollView?
    var background: @MainActor () -> NSColor = { Win.face }
    var colors: Colors = .dialogText

    func themeChanged() {
        let bg = background()
        backgroundColor = bg
        box?.fill = bg
        guard let ts = textStorage else { return }
        let all = NSRange(location: 0, length: ts.length)
        ts.beginEditing()
        switch colors {
        case .dialogText:
            ts.addAttribute(.foregroundColor, value: Win.text, range: all)
            ts.enumerateAttribute(.strokeColor, in: all) { v, r, _ in if v != nil { ts.addAttribute(.strokeColor, value: Win.text, range: r) } }
        case .richText(let original) where Theme.dark || original.length != ts.length:
            ts.addAttribute(.foregroundColor, value: Win.text, range: all)
        case .richText(let original):
            ts.removeAttribute(.foregroundColor, range: all)
            original.enumerateAttribute(.foregroundColor, in: all) { v, r, _ in if let v { ts.addAttribute(.foregroundColor, value: v, range: r) } }
        }
        ts.endEditing()
        needsDisplay = true
    }
}

/// IDD_ABOUTBOX + IDD_LICENSE.
@MainActor
final class AboutDialog: RufusDialog {
    let loc: Localization
    init(loc: Localization) {
        self.loc = loc
        let t = { (id: String) in loc.control("IDD_ABOUTBOX", id) ?? id }
        // static_sprintf(about_blurb, about_blurb_format, lmprintf(MSG_174|MSG_RTF), …) (stdlg.c:417-420)
        // The blurb is Rufus' own: the version of the Rufus release MacRufus ports (its own is in the copyrights box)
        let v = RufusBaseVersion.parts
        let args = [loc.msgRTF(174), loc.msgRTF(175, .i(Int64(v[0])), .i(Int64(v[1])), .i(Int64(v[2]))),
                    RufusDialogLayout.aboutCopyright, loc.msgRTF(176), loc.msgRTF(177), loc.msgRTF(178)]
        super.init(title: t("IDD_ABOUTBOX").replacingOccurrences(of: "Rufus", with: "MacRufus"),
                   layout: RufusDialogLayout.about(licenseText: t("IDC_ABOUT_LICENSE"), blurb: args), closable: true, rtl: loc.rtl)
        if let img = rufusIcon() { place(NSImageView(image: img), "IDC_ABOUT_ICON") }
        // The blurb RTF as RichEdit shows it: no word wrap, each line as high as RufusDialogLayout.aboutBlurbLines says
        let blurb = NSMutableAttributedString()
        func px(_ halfPoints: Int) -> CGFloat { CGFloat(halfPoints) * 96 / 144 }
        let lines = RufusDialogLayout.aboutBlurbLines(args)
        for (n, line) in lines.enumerated() {
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = CGFloat(line.height); p.maximumLineHeight = CGFloat(line.height)
            p.alignment = loc.rtl ? .right : .left
            p.baseWritingDirection = loc.rtl ? .rightToLeft : .leftToRight
            var runs = line.runs
            if runs.isEmpty { runs = [RufusDialogLayout.RichRun(text: "", bold: false, fs: 18)] }
            for r in runs {
                var f = NSFont.systemFont(ofSize: px(r.fs), weight: r.bold ? .bold : .regular)
                if let seg = NSFont(name: r.bold ? "SegoeUI-Bold" : "SegoeUI", size: px(r.fs)) { f = seg }
                blurb.append(NSAttributedString(string: r.text, attributes: [.font: f, .foregroundColor: Win.text, .paragraphStyle: p]))
            }
            if n < lines.count - 1 {
                blurb.append(NSAttributedString(string: "\n", attributes: [.font: WinText.base(Win.dialogFont), .paragraphStyle: p]))
            }
        }
        Self.autoURLDetect(blurb)
        let (bsv, btv) = textBox(blurb, background: { Win.face }, edge: .none)
        bsv.hasVerticalScroller = false
        btv.textContainerInset = .zero; btv.textContainer?.lineFragmentPadding = 1
        btv.textContainer?.widthTracksTextView = false
        btv.textContainer?.containerSize = NSSize(width: 10_000, height: 10_000)
        place(bsv, "IDC_ABOUT_BLURB")
        // Additional copyrights; the MacRufus port credits go first (the blurb keeps Rufus' twelve lines)
        let rtf = (Res.url("loc/copyrights.txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? ""
        let cr = loc.extra("about_port", .s(MacRufusVersion.display), .s(RufusBaseVersion.string)) + "\n" + loc.extra("about_icons") + "\n\n" + rtf
        let crText = NSMutableAttributedString(string: cr, attributes: [.font: WinText.base(Win.dialogFont), .foregroundColor: Win.text])
        Self.autoURLDetect(crText)
        let (csv, _) = textBox(crText, background: { Theme.dark ? Theme.color(.control) : Win.face }, edge: .staticEdge, rtl: loc.rtl)
        place(csv, "IDC_ABOUT_COPYRIGHTS")
        let lic = WinButton(t("IDC_ABOUT_LICENSE"), target: self, action: #selector(license(_:)))
        place(lic, "IDC_ABOUT_LICENSE")
        let ok = WinButton(t("IDOK"), target: self, action: #selector(buttonPressed(_:)))
        ok.tag = 1; ok.isDefault = true
        place(ok, "IDOK")
        // WM_INITDIALOG returns FALSE: activation focuses the first tab stop, the copyrights, at EM_SETSEL(0, 0)
        installKeys(DialogTemplates.about, defaultID: "IDOK", cancel: { [unowned self] in self.finish(WinID.cancel.rawValue) })
            .focusFirst(select: false)
    }

    /// EM_AUTOURLDETECT (both rich edits of AboutCallback): only the detected URLs are links.
    static func autoURLDetect(_ t: NSMutableAttributedString) {
        let plain = t.string
        for r in RufusDialogLayout.autoURLRanges(plain) {
            let u = String(plain[r])
            if let url = URL(string: u.lowercased().hasPrefix("www.") ? "http://" + u : u) { t.addAttribute(.link, value: url, range: NSRange(r, in: plain)) }
        }
    }

    @objc func license(_ s: Any?) {
        let t = { (id: String) in self.loc.control("IDD_LICENSE", id) ?? id }
        let d = RufusDialog(title: t("IDD_LICENSE"), layout: RufusDialogLayout.license(), closable: true)
        let text = (Res.url("loc/gplv3.txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? ""
        // Read-only EDITTEXT: dialog background, dialog font, LTR even in RTL locales
        let (sv, _) = textBox(NSAttributedString(string: text, attributes: [.font: WinText.base(Win.dialogFont), .foregroundColor: Win.text]),
                              background: { Win.face }, edge: .client, richEdit: false, rtl: d.rtl)
        d.place(sv, "IDC_LICENSE_TEXT")
        let close = WinButton(t("IDCANCEL"), target: d, action: #selector(RufusDialog.buttonPressed(_:)))
        close.tag = 2; close.isDefault = true
        d.place(close, "IDCANCEL")
        // The Close button is the first tab stop
        d.installKeys(DialogTemplates.license, defaultID: "IDCANCEL", cancel: { [unowned d] in d.finish(WinID.cancel.rawValue) })
            .focusFirst(select: false)
        d.runModal(parent: panel)
    }
}

/// GROUPBOX: a frame with its caption 7 px from the left edge, cut out of the top line.
final class WinGroupBox: NSView {
    var title = "" { didSet { needsDisplay = true } }
    var rtl = false
    override var isFlipped: Bool { true }
    // BS_GROUPBOX: a titled group for VoiceOver (its controls are siblings, as on Windows)
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityTitle() -> String? { title.isEmpty ? nil : WinFontMetrics.stripPrefix(title) }
    override func draw(_ dirtyRect: NSRect) {
        let m = WinFontMetrics.of(Win.dialogFont)
        let top = floor(CGFloat(m.height) / 2)
        let r = NSRect(x: 0.5, y: top + 0.5, width: bounds.width - 1, height: bounds.height - top - 2)
        let tw = title.isEmpty ? 0 : Win.width(title) + 4
        let tx = rtl ? bounds.width - 7 - tw : 7
        NSGraphicsContext.saveGraphicsState()
        if tw > 0 {
            let clip = NSBezierPath(rect: bounds)
            clip.append(NSBezierPath(rect: NSRect(x: tx, y: 0, width: tw, height: CGFloat(m.height))))
            clip.windingRule = .evenOdd; clip.addClip()
        }
        (Theme.dark ? Win.edge : Win.rgb(0xDCDCDC)).setStroke()
        NSBezierPath(rect: r).stroke()
        NSGraphicsContext.restoreGraphicsState()
        if tw > 0 { WinText.draw(title, Win.dialogFont, x: tx + 2, top: 0, color: Win.text) }
    }
}

/// IDD_UPDATE_POLICY (stdlg.c UpdateCallback)
@MainActor
final class UpdatePolicyDialog: RufusDialog {
    let settings: RufusSettings
    weak var controller: AppController?
    let freq: WinCombo, betas: WinCombo
    var freqCombo = Combo(), betaCombo = Combo()
    let loc: Localization

    init(loc: Localization, settings: RufusSettings, controller: AppController?) {
        self.loc = loc; self.settings = settings; self.controller = controller
        let t = { (id: String) in loc.control("IDD_UPDATE_POLICY", id) ?? id }
        freq = WinCombo(target: nil, action: nil); betas = WinCombo(target: nil, action: nil)
        let interval = Int(settings.int32(RufusSettings.Key.updateInterval))
        freqCombo.add(loc.msg(13), -1)
        freqCombo.add(loc.msg(30, .s(loc.msg(14))), 86400)
        freqCombo.add(loc.msg(15), 604800)
        freqCombo.add(loc.msg(16), 2629800)
        if ![0, -1, 86400, 604800, 2629800].contains(interval) { freqCombo.add(loc.msg(17), interval) }
        freqCombo.setEntry(interval == 0 ? 86400 : interval)
        betaCombo.add(loc.msg(8), 1); betaCombo.add(loc.msg(9), 0)
        betaCombo.setCurSel(settings.bool(RufusSettings.Key.includeBetas) && AppController.isMainBuild ? 0 : 1)
        betaCombo.enabled = interval >= 0 && AppController.isMainBuild
        var pt = RufusDialogLayout.PolicyTexts()
        pt.frequencyLabel = t("IDS_UPDATE_FREQUENCY_TXT"); pt.betaLabel = t("IDS_INCLUDE_BETAS_TXT")
        pt.checkNow = t("IDC_CHECK_NOW"); pt.close = t("IDCANCEL")
        pt.comboItems = [loc.msg(13), loc.msg(30, .s(loc.msg(14))), loc.msg(15), loc.msg(16), loc.msg(8), loc.msg(9)]
        pt.policy = (179...186).map { loc.msgRTF($0) }   // lmprintf(MSG_179…186 | MSG_RTF)
        let L = RufusDialogLayout.updatePolicy(pt)
        super.init(title: t("IDD_UPDATE_POLICY"), layout: L, closable: true, rtl: loc.rtl)
        freq.target = self; freq.action = #selector(freqChanged(_:))
        betas.target = self; betas.action = #selector(betaChanged(_:))
        if let img = rufusIcon() { place(NSImageView(image: img), "IDI_ICON") }
        // The policy text, laid out with the same line breaks and heights as the layout computed
        let p = L["IDC_POLICY"]
        let lines = RufusDialogLayout.policyLines(pt.policy, width: p.width - 2 - RufusDialogLayout.cxVScroll - 2)
        let s = NSMutableAttributedString()
        for line in lines {
            let para = NSMutableParagraphStyle()
            para.minimumLineHeight = CGFloat(line.height); para.maximumLineHeight = CGFloat(line.height)
            para.alignment = rtl ? .right : .left
            for r in line.runs {
                let f = WinText.font(for: r.text, r.big ? .msSansSerif10 : .msSansSerif8, bold: r.bold)
                var a: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: Win.text, .paragraphStyle: para]
                // No bold face: embolden like GDI does (about one pixel wider strokes)
                if r.bold && !f.fontDescriptor.symbolicTraits.contains(.bold) { a[.strokeWidth] = -6; a[.strokeColor] = Win.text }
                s.append(NSAttributedString(string: r.text, attributes: a))
            }
            s.append(NSAttributedString(string: "\n", attributes: [.font: WinText.base(.msSansSerif8), .paragraphStyle: para]))
        }
        let (sv, tv) = textBox(s, background: { Theme.dark ? Theme.color(.control) : Win.face }, edge: .staticEdge, rtl: rtl)
        tv.textContainer?.lineBreakMode = .byClipping
        // The lines are already broken as the RichEdit control breaks them: never wrap again
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude)
        tv.isAutomaticLinkDetectionEnabled = true; tv.checkTextInDocument(nil)
        place(sv, "IDC_POLICY")
        let g1 = WinGroupBox(); g1.title = t("IDS_UPDATE_SETTINGS_GRP"); g1.rtl = rtl
        place(g1, "IDS_UPDATE_SETTINGS_GRP")
        let g2 = WinGroupBox(); g2.rtl = rtl
        place(g2, "IDS_CHECK_NOW_GRP")
        place(label(t("IDS_UPDATE_FREQUENCY_TXT"), rtl: rtl), "IDS_UPDATE_FREQUENCY_TXT")
        place(label(t("IDS_INCLUDE_BETAS_TXT"), rtl: rtl), "IDS_INCLUDE_BETAS_TXT")
        freq.rtl = rtl; betas.rtl = rtl
        freq.set(freqCombo)
        place(freq, "IDC_UPDATE_FREQUENCY")
        betas.set(betaCombo)
        place(betas, "IDC_INCLUDE_BETAS")
        let check = WinButton(t("IDC_CHECK_NOW"), target: self, action: #selector(checkNow(_:)))
        check.isEnabled = interval != 0
        place(check, "IDC_CHECK_NOW")
        let close = WinButton(t("IDCANCEL"), target: self, action: #selector(buttonPressed(_:)))
        close.tag = 2; close.isDefault = true
        place(close, "IDCANCEL")
        for (l, c) in [("IDS_UPDATE_FREQUENCY_TXT", freq), ("IDS_INCLUDE_BETAS_TXT", betas)] {
            c.setAccessibilityTitleUIElement(views[l]); c.cell?.setAccessibilityTitleUIElement(views[l])
        }
        // WM_INITDIALOG returns FALSE: activation focuses the first tab stop, the policy text
        installKeys(DialogTemplates.updatePolicy, defaultID: "IDCANCEL", cancel: { [unowned self] in self.finish(WinID.cancel.rawValue) })
            .focusFirst(select: false)
    }

    @objc func freqChanged(_ s: NSPopUpButton) {
        freqCombo.setCurSel(s.indexOfSelectedItem)
        let v = freqCombo.curData ?? -1
        settings.set(RufusSettings.Key.updateInterval, Int32(v))
        betas.isEnabled = v >= 0 && AppController.isMainBuild
    }
    @objc func betaChanged(_ s: NSPopUpButton) { settings.set(RufusSettings.Key.includeBetas, s.indexOfSelectedItem == 0) }
    @objc func checkNow(_ s: Any?) { (controller ?? AppController.shared)?.checkForUpdates(force: true) }
}

/// IDD_LOG: modeless, hidden on close, Clear/Save/Close, Consolas 9 pt; as tall as the main dialog (ResizeDialogs).
@MainActor
final class LogWindow: NSObject, NSWindowDelegate {
    let panel: NSPanel
    let text = NSTextView()
    let loc: Localization
    var shownOnce = false
    var onHide: (() -> Void)?
    private let clear: WinButton, save: WinButton, close: WinButton
    /// ES_MULTILINE | ES_READONLY | WS_VSCROLL, WS_EX_CLIENTEDGE: the scroll bar is always there
    private let scroll = WinScrollView(edge: .client)
    private let root = FlippedView()
    private weak var main: NSWindow?

    init(loc: Localization, height: CGFloat) {
        self.loc = loc
        let t = { (id: String) in loc.control("IDD_LOG", id) ?? id }
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: RufusDialogLayout.log().client), styleMask: [.titled, .closable],
                        backing: .buffered, defer: false)
        clear = WinButton(t("IDC_LOG_CLEAR"), target: nil, action: nil)
        save = WinButton(t("IDC_LOG_SAVE"), target: nil, action: nil)
        close = WinButton(t("IDCANCEL"), target: nil, action: nil)
        super.init()
        panel.title = t("IDD_LOG")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        root.role = .face
        panel.contentView = root
        text.isEditable = false
        text.focusRingType = .none; scroll.focusRingType = .none
        text.font = NSFont(name: "Consolas", size: 12) ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.drawsBackground = true
        scroll.documentView = text
        scroll.autohidesScrollers = false
        scroll.verticalLineScroll = ceil(text.layoutManager?.defaultLineHeight(for: text.font!) ?? 14)
        root.addSubview(scroll)
        for (b, sel) in [(clear, #selector(clearLog(_:))), (save, #selector(saveLog(_:))), (close, #selector(hide(_:)))] {
            b.target = self; b.action = sel; root.addSubview(b)
        }
        close.isDefault = true
        layout(height: height)
        themeChanged()
        let keys = DialogKeys(window: panel, template: DialogTemplates.log,
                              views: ["IDC_LOG_EDIT": [scroll], "IDC_LOG_CLEAR": [clear], "IDC_LOG_SAVE": [save], "IDCANCEL": [close]],
                              defaultButton: close)
        keys.onCancel = { [weak self] in self?.hide(nil) }
        // LogCallback WM_INITDIALOG: 'Close Log' is the selected button
        keys.focus("IDCANCEL")
    }

    /// The log edit is read-only: dialog background (WM_CTLCOLORSTATIC), dark text colours in dark mode.
    func themeChanged() {
        text.backgroundColor = Win.face
        scroll.fill = Win.face
        scroll.themeChanged()
        text.textColor = Win.text
    }

    func layout(height: CGFloat) {
        let L = RufusDialogLayout.log(shift: height - RufusDialogLayout.log().client.height)
        var f = panel.frame
        let cr = panel.frameRect(forContentRect: NSRect(origin: .zero, size: L.client))
        f.origin.y += f.height - cr.height
        f.size = cr.size
        panel.setFrame(f, display: true)
        scroll.frame = L["IDC_LOG_EDIT"]
        scroll.tile()
        text.frame.size.width = scroll.contentView.frame.width
        clear.frame = L["IDC_LOG_CLEAR"]
        save.frame = L["IDC_LOG_SAVE"]
        close.frame = L["IDCANCEL"]
    }

    func append(_ s: String, newline: Bool = true) {
        let a = NSAttributedString(string: s + (newline ? "\n" : ""), attributes: [.font: text.font!, .foregroundColor: Win.text])
        text.textStorage?.append(a)
        if panel.isVisible { text.scrollToEndOfDocument(nil) }
    }

    var content: String { text.string }

    @objc func clearLog(_ s: Any?) { text.string = "" }
    @objc func saveLog(_ s: Any?) {
        guard !text.string.isEmpty else { return }
        let p = NSSavePanel()
        p.nameFieldStringValue = "rufus.log"
        p.allowedContentTypes = [.log, .plainText]
        p.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        if p.runModal() == .OK, let u = p.url { try? text.string.write(to: u, atomically: true, encoding: .utf8) }
    }
    @objc func hide(_ s: Any?) {
        let wasKey = panel.isKeyWindow
        panel.orderOut(nil)
        // SW_HIDE of the active log window activates the main dialog again
        if wasKey { main?.makeKey() }
        onHide?()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(nil); return false }

    /// First display: flush right of the main window (left in RTL), main window shifted if needed.
    func toggle(main: NSWindow) {
        if panel.isVisible { hide(nil); return }
        if !shownOnce, let screen = main.screen?.visibleFrame {
            shownOnce = true
            var mf = main.frame
            let w = panel.frame.width
            if loc.rtl {
                if mf.minX - w < screen.minX { mf.origin.x = screen.minX + w }
                main.setFrameOrigin(mf.origin)
                panel.setFrameTopLeftPoint(NSPoint(x: mf.minX - w, y: mf.maxY))
            } else {
                if mf.maxX + w > screen.maxX { mf.origin.x = max(screen.minX, screen.maxX - w - mf.width) }
                main.setFrameOrigin(mf.origin)
                panel.setFrameTopLeftPoint(NSPoint(x: mf.maxX, y: mf.maxY))
            }
        }
        self.main = main
        // IDC_LOG (rufus.c:2445-2449): the main dialog's focus goes to the next tab stop, then to START; the log
        // window is shown last, so that it is activated and has the focus (on Close, or wherever it was left)
        if let k = DialogKeys.of(main) {
            k.moveFocus(previous: false)
            k.focus("IDC_START", ifEnabled: true)
        }
        panel.makeKeyAndOrderFront(nil)
        text.scrollToEndOfDocument(nil)
    }
}
