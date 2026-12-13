import AppKit
import RufusCore

// Win32 popup menus (CreatePopupMenu + TrackPopupMenuEx) in place of NSMenu: the language menu, the SELECT split
// button menu and the EDIT control context menu. Windows 10 themed popup menu look; in dark mode the immersive dark
// menu that SetPreferredAppMode(AppModeForceDark) + FlushMenuThemes() give (darkmode.c InitDarkMode()).
// No Windows reference image was available: the metrics and colours are Windows 10's (96 DPI) as documented for
// the MENU theme class, approximated where the theme data is not public.

/// A borderless window that never takes the key focus from the dialog under it (menus, drop-down lists, tool tips).
final class PopupPanel: NSPanel {
    init(contentSize: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: contentSize), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .popUpMenu
        hasShadow = true
        isOpaque = true
        collectionBehavior = [.transient, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The modal loop of a popup (TrackPopupMenu, a WPF Popup with StaysOpen=False): every event goes to `handle`
/// until `isDone()`; `poll` runs between events (hover tracking without mouse-moved events). Deactivating the
/// application ends it, as WM_ACTIVATEAPP ends a menu loop. Timers in common modes keep running meanwhile.
@MainActor
func runPopupLoop(isDone: () -> Bool, poll: () -> Void, handle: (NSEvent) -> Void) {
    let resigned = Flag()
    let o = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
        resigned.set()
    }
    defer { NotificationCenter.default.removeObserver(o) }
    WinToolTip.hide()
    while !isDone() && !resigned.isSet {
        poll()
        guard let e = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 1.0 / 60), inMode: .eventTracking, dequeue: true)
        else { continue }
        handle(e)
    }
}

@MainActor
final class WinPopupMenu {
    struct Item {
        var title: String
        var checked = false
        var enabled = true
        var isSeparator = false
        init(_ title: String, checked: Bool = false, enabled: Bool = true) {
            self.title = title; self.checked = checked; self.enabled = enabled
        }
        static var separator: Item { var i = Item(""); i.isSeparator = true; i.enabled = false; return i }
    }

    // Windows 10 MENU metrics at 96 DPI
    static let border: CGFloat = 1          // POPUPBORDERS
    static let padding: CGFloat = 2         // between the border and the items
    static let itemHeight: CGFloat = 22     // POPUPITEM: tmHeight 15 + the item margins
    static let separatorHeight: CGFloat = 7 // POPUPSEPARATOR
    static let gutter: CGFloat = 28         // POPUPCHECKBACKGROUND + POPUPGUTTER: the check column
    static let textGap: CGFloat = 2         // gutter → text
    static let trailing: CGFloat = 30       // text → right edge: the accelerator / submenu arrow column

    static var background: NSColor { Theme.dark ? Win.rgb(0x2B2B2B) : Win.rgb(0xF2F2F2) }
    static var frame: NSColor { Theme.dark ? Win.rgb(0x808080) : Win.rgb(0xCCCCCC) }
    static var hot: NSColor { Theme.dark ? Win.rgb(0x414141) : Win.rgb(0x91C9F7) }
    static var separatorColor: NSColor { Theme.dark ? Win.rgb(0x808080) : Win.rgb(0x919191) }
    static var textColor: NSColor { Theme.dark ? Win.rgb(0xFFFFFF) : Win.rgb(0x000000) }
    static var disabledText: NSColor { Theme.dark ? Win.rgb(0x6D6D6D) : Win.rgb(0x6D6D6D) }

    let items: [Item]
    /// The menu of a mirrored (WS_EX_LAYOUTRTL) owner: check column on the right, opens to the left of the point.
    var rtl = false
    /// TPM_RIGHTBUTTON: the right button selects too
    var rightButton = false
    /// The menu font: lfMenuFont, Segoe UI 9 pt (the dialog font's metrics stand in for scripts it lacks)
    var font: WinFont { Win.dialogFont }

    private var panel: PopupPanel?
    private var view: MenuView?
    fileprivate var hotIndex: Int? { didSet { if hotIndex != oldValue { view?.needsDisplay = true } } }
    private var result: Int?
    private var done = false

    init(_ items: [Item]) { self.items = items }

    func height(_ i: Int) -> CGFloat { items[i].isSeparator ? Self.separatorHeight : Self.itemHeight }
    func top(_ i: Int) -> CGFloat { Self.border + Self.padding + (0..<i).reduce(0) { $0 + height($1) } }

    private func textWidth(_ s: String) -> CGFloat {
        let t = Win.noAmp(s)
        // The Windows extent, or what the fallback face needs to draw it unshrunk (scripts the metrics lack)
        return ceil(max(Win.width(t, font), (t as NSString).size(withAttributes: [.font: WinText.base(font)]).width))
    }

    var size: NSSize {
        let w = items.filter { !$0.isSeparator }.map { textWidth($0.title) }.max() ?? 0
        let h = (0..<items.count).reduce(0) { $0 + height($1) }
        return NSSize(width: Self.border + Self.padding + Self.gutter + Self.textGap + w + Self.trailing + Self.padding + Self.border,
                      height: h + 2 * (Self.border + Self.padding))
    }

    /// TrackPopupMenuEx(TPM_LEFTALIGN | TPM_TOPALIGN | TPM_RETURNCMD): the menu's top-left corner (top-right when
    /// `rtl`) at `point` (screen coordinates, y up). A menu that does not fit on the screen flips to the other side
    /// of the point, then is pushed back onto it. Returns the chosen item; nil when the menu was dismissed.
    @discardableResult
    func track(at point: NSPoint) -> Int? {
        let s = size
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: -1e5, y: -1e5, width: 2e5, height: 2e5)
        var x = rtl ? point.x - s.width : point.x
        var top = point.y
        if x + s.width > vis.maxX, x - s.width >= vis.minX { x -= s.width }
        if x < vis.minX, x + 2 * s.width <= vis.maxX, rtl { x += s.width }
        if top - s.height < vis.minY, top + s.height <= vis.maxY { top += s.height }
        x = min(max(x, vis.minX), vis.maxX - s.width)
        top = max(min(top, vis.maxY), vis.minY + s.height)

        let p = PopupPanel(contentSize: s)
        let v = MenuView(menu: self)
        v.frame = NSRect(origin: .zero, size: s)
        p.contentView = v
        p.backgroundColor = Self.background
        p.appearance = NSApp.appearance
        p.setFrameTopLeftPoint(NSPoint(x: x, y: top))
        panel = p; view = v
        p.orderFront(nil)
        v.setAccessibilityRole(.menu)

        var lastMouse = NSEvent.mouseLocation
        runPopupLoop(isDone: { done }, poll: {
            // Hover: only when the mouse moved, so that the keyboard selection stays put otherwise
            let m = NSEvent.mouseLocation
            guard m != lastMouse else { return }
            lastMouse = m
            hotIndex = item(atScreen: m)
        }, handle: handle)
        p.orderOut(nil)
        panel = nil; view = nil
        return result
    }

    private func item(atScreen m: NSPoint) -> Int? {
        guard let p = panel, p.frame.contains(m) else { return nil }
        let y = p.frame.maxY - m.y
        for i in items.indices where y >= top(i) && y < top(i) + height(i) {
            return items[i].isSeparator ? nil : i
        }
        return nil
    }

    private func choose(_ i: Int?) {
        guard let i, items.indices.contains(i), items[i].enabled, !items[i].isSeparator else { return }
        result = i
        done = true
    }

    private func handle(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // A click outside ends the menu and is swallowed; inside, the item is picked on release
            if let p = panel, !p.frame.contains(NSEvent.mouseLocation) { done = true }
        case .leftMouseUp, .rightMouseUp:
            guard e.type == .leftMouseUp || rightButton, let p = panel, p.frame.contains(NSEvent.mouseLocation) else { return }
            choose(item(atScreen: NSEvent.mouseLocation))
        case .keyDown:
            key(e)
        case .keyUp, .flagsChanged, .scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved:
            break
        default:
            NSApp.sendEvent(e)
        }
    }

    /// MENU_TrackMenu's keyboard: arrows move over everything but separators (wrapping), Home/End, Return picks,
    /// Esc closes, a key picks the item with that '&' mnemonic (cycles when several have it, beeps when none does).
    private func key(_ e: NSEvent) {
        let selectable = items.indices.filter { !items[$0].isSeparator }
        guard !selectable.isEmpty else { done = true; return }
        switch Int(e.keyCode) {
        case 53: done = true                                                    // VK_ESCAPE
        case 36, 76: if let h = hotIndex { choose(h); if !done { NSSound.beep() } } else { done = true }   // VK_RETURN
        case 125:                                                               // VK_DOWN
            if let h = hotIndex, let i = selectable.firstIndex(of: h) { hotIndex = selectable[(i + 1) % selectable.count] }
            else { hotIndex = selectable.first }
        case 126:                                                               // VK_UP
            if let h = hotIndex, let i = selectable.firstIndex(of: h) { hotIndex = selectable[(i + selectable.count - 1) % selectable.count] }
            else { hotIndex = selectable.last }
        case 115: hotIndex = selectable.first                                   // VK_HOME
        case 119: hotIndex = selectable.last                                    // VK_END
        case 123, 124: break                                                    // VK_LEFT / VK_RIGHT: no submenus
        default:
            guard let c = e.charactersIgnoringModifiers?.lowercased().first else { return }
            let matches = selectable.filter { Self.mnemonic(items[$0].title) == c }
            if matches.count == 1 { choose(matches[0]) }
            else if let h = hotIndex, let next = matches.first(where: { $0 > h }) { hotIndex = next }
            else if let first = matches.first { hotIndex = first }
            else { NSSound.beep() }
        }
    }

    /// The character after the first single '&'
    static func mnemonic(_ s: String) -> Character? {
        var it = Array(s).makeIterator()
        while let c = it.next() {
            guard c == "&" else { continue }
            guard let n = it.next() else { return nil }
            if n != "&" { return Character(n.lowercased()) }
        }
        return nil
    }

    fileprivate final class MenuView: NSView {
        unowned let owner: WinPopupMenu
        init(menu: WinPopupMenu) { owner = menu; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            let W = WinPopupMenu.self
            let b = bounds
            W.background.setFill(); b.fill()
            W.frame.setStroke(); NSBezierPath(rect: b.insetBy(dx: 0.5, dy: 0.5)).stroke()
            let menu = owner, rtl = menu.rtl
            let inner = W.border + W.padding
            let f = menu.font
            for (i, it) in menu.items.enumerated() {
                let y = menu.top(i), h = menu.height(i)
                if it.isSeparator {
                    // From the text column to the right edge (mirrored in RTL)
                    let x0 = inner + W.gutter, x1 = b.width - inner
                    W.separatorColor.setFill()
                    NSRect(x: rtl ? b.width - x1 : x0, y: y + floor(h / 2), width: x1 - x0, height: 1).fill()
                    continue
                }
                let hot = menu.hotIndex == i
                if hot && it.enabled {
                    W.hot.setFill()
                    NSRect(x: inner, y: y, width: b.width - 2 * inner, height: h).fill()
                }
                let color = it.enabled ? W.textColor : W.disabledText
                if it.checked {
                    // MENU_POPUPCHECK: a check mark centred in the gutter
                    let cx = rtl ? b.width - inner - W.gutter / 2 : inner + W.gutter / 2, cy = y + h / 2
                    let p = NSBezierPath()
                    p.move(to: NSPoint(x: cx - 4.5, y: cy + 0.5)); p.line(to: NSPoint(x: cx - 1.5, y: cy + 3.5))
                    p.line(to: NSPoint(x: cx + 4.5, y: cy - 3.5))
                    p.lineWidth = 1.2
                    color.setStroke(); p.stroke()
                }
                let tx = inner + W.gutter + W.textGap
                let r = NSRect(x: rtl ? W.trailing : tx, y: y, width: b.width - tx - W.trailing, height: h)
                // Mnemonic underlines stay hidden for a menu opened with the mouse; a mirrored menu reads right to
                // left (RLE ... PDF), which is what languageMenuTitle()'s embedding of LTR names is made for
                let title = rtl ? "\u{202B}" + it.title + "\u{202C}" : it.title
                WinText.drawLine(title, f, in: r, align: rtl ? .right : .left, vcenter: true, color: color)
            }
        }
    }
}

// MARK: - The EDIT control context menu

/// WM_CONTEXTMENU of the edit controls (EDIT_WM_ContextMenu): Undo, Cut, Copy, Paste, Delete, Select All, enabled
/// as the edit control enables them, for every text view and text field of the app's windows. It opens on the
/// release of the right button (WM_CONTEXTMENU follows WM_RBUTTONUP), or of a Control-click, at the pointer.
/// MacRufus deviation: Windows shows the menu in the Windows UI language; like the menu bar, it follows the macOS
/// language here (systemMenuTitle()). Windows 10 also appends the Unicode control character items, left out.
@MainActor
enum EditContextMenu {
    private static var monitor: Any?
    /// The text view the pending right click went down on
    private static weak var pending: NSView?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .rightMouseUp, .leftMouseDown, .leftMouseUp]) { e in
            let consumed = MainActor.assumeIsolated { handle(e) }
            return consumed ? nil : e
        }
    }

    private static func target(_ e: NSEvent) -> NSView? {
        guard let w = e.window, !(w is PopupPanel), let cv = w.contentView, let sv = cv.superview else { return nil }
        var v = cv.hitTest(sv.convert(e.locationInWindow, from: nil))
        while let x = v {
            if let tv = x as? NSTextView { return tv.isFieldEditor ? (tv.delegate as? NSTextField) ?? tv : tv }
            if let tf = x as? NSTextField, tf.isEditable || tf.isSelectable { return tf }
            v = x.superview
        }
        return nil
    }

    private static func handle(_ e: NSEvent) -> Bool {
        let secondary = e.type == .rightMouseDown || e.type == .rightMouseUp || e.modifierFlags.contains(.control)
        switch e.type {
        case .rightMouseDown, .leftMouseDown:
            guard secondary, let t = target(e) else { pending = nil; return false }
            pending = t
            return true
        case .rightMouseUp, .leftMouseUp:
            guard let t = pending else { return false }
            pending = nil
            let at = NSEvent.mouseLocation
            // After the event is done with, as WM_CONTEXTMENU is posted after the button release
            RunLoop.main.perform { MainActor.assumeIsolated { show(for: t, at: at) } }
            return true
        default:
            return false
        }
    }

    /// The text view the commands act on: a text field is focused first (EDIT_WM_ContextMenu's SetFocus)
    private static func textView(_ t: NSView) -> NSTextView? {
        if let tv = t as? NSTextView { return tv }
        guard let tf = t as? NSTextField, let w = tf.window else { return nil }
        if tf.currentEditor() == nil {
            w.makeFirstResponder(tf)
            // SetFocus() keeps the edit's selection; a click put the caret at the end of the text
            (tf.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: (tf.stringValue as NSString).length, length: 0))
        }
        return tf.currentEditor() as? NSTextView
    }

    static func show(for t: NSView, at point: NSPoint) {
        guard let tv = textView(t) else { return }
        let sel = tv.selectedRange()
        let len = (tv.string as NSString).length
        let editable = tv.isEditable
        let secure = t is NSSecureTextField
        let canPaste = NSPasteboard.general.availableType(from: [.string]) != nil
        let canUndo = editable && tv.allowsUndo && (tv.undoManager?.canUndo ?? false)
        let m = WinPopupMenu([
            .init(systemMenuTitle("Undo"), enabled: canUndo),
            .separator,
            .init(systemMenuTitle("Cut"), enabled: sel.length > 0 && editable && !secure),
            .init(systemMenuTitle("Copy"), enabled: sel.length > 0 && !secure),
            .init(systemMenuTitle("Paste"), enabled: canPaste && editable),
            .init(systemMenuTitle("Delete"), enabled: sel.length > 0 && editable),
            .separator,
            .init(systemMenuTitle("Select All"), enabled: !(sel.location == 0 && sel.length == len)),
        ])
        m.rightButton = true
        m.rtl = (t.window?.contentView?.userInterfaceLayoutDirection ?? .leftToRight) == .rightToLeft
        let choice = m.track(at: point)
        switch choice {
        case 0: tv.undoManager?.undo()
        case 2: tv.cut(nil)
        case 3: tv.copy(nil)
        case 4: tv.paste(nil)
        case 5: tv.delete(nil)
        case 7: tv.selectAll(nil)
        default: break
        }
    }
}
