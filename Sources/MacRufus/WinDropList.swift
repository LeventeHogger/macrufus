import AppKit
import RufusCore

/// The open list of a WinCombo: the ComboLBox of a CBS_DROPDOWNLIST combo box as Windows 10/11 (comctl32 v6) shows
/// it. A borderless, non-activating panel right below the control (above it when there is no room), 1 px
/// COLOR_WINDOWFRAME border, CS_DROPSHADOW shadow, the items in the control's font one text line apart, the item under
/// the mouse highlighted, a Windows vertical scroll bar past CB_SETMINVISIBLE (30) items. Dark mode takes the colours
/// Rufus gives a combo box's list (darkmode.c OnCtlColorListbox → OnCtlColorDlg) and the dark scroll bar.
/// Geometry and navigation are in RufusCore (`DropList`).
@MainActor
final class WinDropList: NSObject {
    private static weak var current: WinDropList?
    #if DEBUG
    /// MACRUFUS_DEBUG_DROPDOWN_MAX: a smaller CB_SETMINVISIBLE, to see the scroll bar.
    static var debugMinVisible: Int?
    #endif

    /// CS_DROPSHADOW extent to the right and below the list.
    static let shadow: CGFloat = 4

    private(set) weak var combo: WinCombo?
    let panel: DropPanel
    let list: DropListView
    private var monitors: [Any] = []
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init?(combo: WinCombo) {
        guard let window = combo.window else { return nil }
        self.combo = combo
        let font = Win.dialogFont
        let itemHeight = CGFloat(WinFontMetrics.of(font).height)
        let items = combo.itemTitles
        let selected = combo.indexOfSelectedItem
        var minVisible = DropList.minVisible
        #if DEBUG
        if let m = Self.debugMinVisible { minVisible = m }
        #endif
        let control = window.convertToScreen(combo.convert(combo.bounds, to: nil))
        let work = (window.screen ?? NSScreen.main)?.visibleFrame ?? control.insetBy(dx: -2000, dy: -2000)
        let p = DropList.place(control: control, droppedWidth: combo.droppedWidth, count: items.count, itemHeight: itemHeight,
                               workArea: work, rtl: combo.rtl, minVisible: minVisible)
        let s = Self.shadow
        panel = DropPanel(contentRect: NSRect(x: p.frame.minX, y: p.frame.minY - s, width: p.frame.width + s, height: p.frame.height + s),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        list = DropListView(frame: NSRect(x: 0, y: s, width: p.frame.width, height: p.frame.height))
        super.init()
        list.owner = self
        list.items = items
        list.font = font
        list.itemHeight = itemHeight
        list.visible = p.visible
        list.rtl = combo.rtl
        list.top = DropList.initialTop(selected: selected, count: items.count, visible: p.visible)
        list.setHot(selected, scroll: false)
        let container = DropShadowView(frame: NSRect(origin: .zero, size: panel.frame.size))
        container.addSubview(list)
        panel.contentView = container
        panel.appearance = window.effectiveAppearance
    }

    var isOpen: Bool { panel.isVisible }

    /// Closes the open list, if any, without changing the selection (a modal dialog is about to open).
    static func closeCurrent() { current?.close() }

    func show() {
        Self.current?.close()
        Self.current = self
        panel.orderFront(nil)
        installMonitors()
        NSAccessibility.post(element: list, notification: .created)
    }

    /// Closes without changing the selection.
    func close() {
        guard Self.current === self || panel.isVisible else { return }
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        for (c, o) in observers { c.removeObserver(o) }
        observers = []
        panel.orderOut(nil)
        if Self.current === self { Self.current = nil }
        combo?.dropListClosed(self)
    }

    /// Closes and selects `index` (CBN_SELENDOK + CBN_SELCHANGE).
    func commit(_ index: Int) {
        let c = combo
        close()
        c?.dropListCommitted(index)
    }

    /// Tab: the combo box loses the focus and rolls the list up without restoring the selection it had when it
    /// dropped (COMBO_KillFocus → CBRollUp(lphc, FALSE, TRUE)), so the highlighted item stays selected.
    func commitHighlighted() {
        if list.hot >= 0 && list.hot != combo?.indexOfSelectedItem { commit(list.hot) } else { close() }
    }

    // MARK: Mouse tracking started on the combo (press, drag into the list, release on an item)

    func track(screenPoint p: NSPoint) { list.trackHot(at: list.convert(panel.convertPoint(fromScreen: p), from: nil), autoscroll: true) }

    func release(screenPoint p: NSPoint) {
        let lp = list.convert(panel.convertPoint(fromScreen: p), from: nil)
        if let i = list.item(at: lp) { commit(i) }
    }

    // MARK: Closing on everything else, keys while open

    private func installMonitors() {
        // The handlers tell whether they ate the event
        let clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.mouseDownAnywhere(e) ?? false } ? nil : e
        }
        let wheel = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self] e in
            // The list has the capture: the wheel scrolls it wherever the pointer is
            MainActor.assumeIsolated { self.map { $0.list.scrollWheel(with: e); return true } ?? false } ? nil : e
        }
        let keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.keyDown(e) ?? false } ? nil : e
        }
        monitors = [clicks, wheel, keys].compactMap { $0 }
        let nc = NotificationCenter.default
        func on(_ name: Notification.Name, _ object: AnyObject?, center: NotificationCenter = nc) {
            let o = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
            observers.append((center, o))
        }
        let w = combo?.window
        for n in [NSWindow.willMoveNotification, NSWindow.didResizeNotification, NSWindow.didResignKeyNotification,
                  NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] { on(n, w) }
        for n in [NSApplication.didResignActiveNotification, NSApplication.willHideNotification,
                  NSApplication.didChangeScreenParametersNotification] { on(n, NSApp) }
        on(NSMenu.didBeginTrackingNotification, nil)
    }

    /// A press outside the list closes it and is eaten (the list box has the mouse capture); a press on the control
    /// itself is left to WinCombo.mouseDown, which closes it.
    private func mouseDownAnywhere(_ e: NSEvent) -> Bool {
        if e.window === panel {
            if list.bounds.contains(list.convert(e.locationInWindow, from: nil)) { return false }
        } else if e.type == .leftMouseDown, let c = combo, e.window === c.window,
                  c.bounds.contains(c.convert(e.locationInWindow, from: nil)) {
            return false
        }
        close()
        return true
    }

    /// Returns whether the key was used.
    private func keyDown(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.contains(.command) || mods.contains(.control) { close(); return false }
        let key = Int(e.keyCode)
        // F4, Alt+Down and Alt+Up close it again, keeping the item moved to (CBRollUp after keyboard selection)
        if key == 118 || (mods.contains(.option) && (key == 125 || key == 126)) {
            if list.hot >= 0 && list.hot != combo?.indexOfSelectedItem { commit(list.hot) } else { close() }
            return true
        }
        switch key {
        // VK_ESCAPE: CBN_SELENDCANCEL. An item the keyboard already selected stays selected (Rufus on Windows 11)
        case 53: close()
        case 36, 76:                                                        // VK_RETURN: CBN_SELENDOK
            if list.hot >= 0 && list.hot != combo?.indexOfSelectedItem { commit(list.hot) } else { close() }
        case 126, 123: list.moveHot(.up); selectHot()
        case 125, 124: list.moveHot(.down); selectHot()
        case 116: list.moveHot(.pageUp); selectHot()
        case 121: list.moveHot(.pageDown); selectHot()
        case 115: list.moveHot(.home); selectHot()
        case 119: list.moveHot(.end); selectHot()
        case 48: commitHighlighted(); return false                          // Tab: the focus moves on (DialogKeys)
        default:
            if let ch = e.characters?.first, !ch.isNewline, ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0xF700 }),
               let i = DropList.typeAhead(ch, items: list.items, from: list.hot) {
                list.setHot(i, scroll: true)
                selectHot()
            }
        }
        return true
    }

    /// A keyboard move in the open list is a selection (LBN_SELCHANGE): the combo box selects the item and sends
    /// CBN_SELCHANGE at once, with the list still open (COMBO_Command), as Rufus on Windows 11 shows: Down in the open
    /// File system list updates the cluster size right away. The mouse only highlights.
    private func selectHot() {
        if list.hot >= 0 { combo?.dropListSelected(list.hot) }
    }
}

/// The borderless list window: never key or main, so the dialog keeps the focus as on Windows.
final class DropPanel: NSPanel {
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        worksWhenModal = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        animationBehavior = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// CS_DROPSHADOW: a soft shadow along the right and bottom edges of the list.
final class DropShadowView: NSView {
    override var isFlipped: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        guard let list = subviews.first, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let s = WinDropList.shadow
        ctx.saveGState()
        // Only outside the list: the list paints itself
        ctx.addRect(bounds)
        ctx.addRect(list.frame)
        ctx.clip(using: .evenOdd)
        ctx.setShadow(offset: CGSize(width: s - 1, height: -(s - 1)), blur: s, color: NSColor(white: 0, alpha: 0.3).cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(list.frame)
        ctx.restoreGState()
    }
    override func isAccessibilityElement() -> Bool { false }
}

/// The list box client: items, highlight, scroll bar.
final class DropListView: NSView {
    weak var owner: WinDropList?
    var items: [String] = []
    var font: WinFont = .segoeUI9
    var itemHeight: CGFloat = 15
    var visible = 1
    var rtl = false
    /// The highlighted item (the list box selection, which follows the mouse).
    private(set) var hotIndex = -1
    var hot: Int { hotIndex }
    var top = 0 { didSet { needsDisplay = true } }

    private enum Part { case none, up, down, pageUp, pageDown, thumb }
    private var hoverPart: Part = .none
    private var pressedPart: Part = .none
    private var wheelRemainder: CGFloat = 0
    private var axItems: [DropItemElement] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private let border = DropList.border
    private var sbw: CGFloat { RufusDialogLayout.cxVScroll }
    var hasScrollBar: Bool { items.count > visible }
    /// The client area inside the border.
    private var client: NSRect { bounds.insetBy(dx: border, dy: border) }
    private var itemsRect: NSRect {
        var r = client
        if hasScrollBar { r.size.width -= sbw; if rtl { r.origin.x += sbw } }
        return r
    }
    private var scrollRect: NSRect {
        let c = client
        return NSRect(x: rtl ? c.minX : c.maxX - sbw, y: c.minY, width: sbw, height: c.height)
    }
    private var bar: DropList.ScrollBar { DropList.scrollBar(in: scrollRect, top: top, count: items.count, visible: visible) }

    func rect(of index: Int) -> NSRect {
        let r = itemsRect
        return NSRect(x: r.minX, y: r.minY + CGFloat(index - top) * itemHeight, width: r.width, height: itemHeight)
    }

    func item(at p: NSPoint) -> Int? {
        guard itemsRect.contains(p) else { return nil }
        return DropList.item(atY: p.y - itemsRect.minY, top: top, count: items.count, visible: visible, itemHeight: itemHeight)
    }

    // MARK: Highlight and scrolling

    func setHot(_ i: Int, scroll: Bool) {
        guard i != hotIndex || scroll else { return }
        if scroll { top = DropList.top(showing: i, top: top, count: items.count, visible: visible) }
        if i != hotIndex {
            hotIndex = i
            needsDisplay = true
            NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
        }
    }

    func moveHot(_ k: DropList.Key) {
        setHot(DropList.move(k, from: hotIndex, count: items.count, page: visible), scroll: true)
    }

    func scroll(to t: Int) { top = DropList.clampTop(t, count: items.count, visible: visible) }

    /// WM_MOUSEMOVE: the item under the mouse becomes the selection; with the button held above or below the list
    /// it scrolls (LISTBOX_HandleMouseMove with capture).
    func trackHot(at p: NSPoint, autoscroll: Bool) {
        if let i = item(at: p) { setHot(i, scroll: false); return }
        guard autoscroll, p.x >= itemsRect.minX, p.x < itemsRect.maxX else { return }
        if p.y < itemsRect.minY { setHot(max(top - 1, 0), scroll: true) }
        else if p.y >= itemsRect.maxY { setHot(min(top + visible, items.count - 1), scroll: true) }
    }

    // MARK: Mouse

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        trackHot(at: p, autoscroll: false)
        let part = hasScrollBar && scrollRect.contains(p) ? self.part(at: p) : .none
        if part != hoverPart { hoverPart = part; needsDisplay = true }
    }
    override func mouseExited(with e: NSEvent) {
        if hoverPart != .none { hoverPart = .none; needsDisplay = true }
    }

    private func part(at p: NSPoint) -> Part {
        let b = bar
        if b.upArrow.contains(p) { return .up }
        if b.downArrow.contains(p) { return .down }
        if b.thumb.contains(p) { return .thumb }
        if b.track.contains(p) { return p.y < b.thumb.minY ? .pageUp : .pageDown }
        return .none
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if hasScrollBar && scrollRect.contains(p) { return trackScrollBar(e, at: p) }
        // LBUTTONDOWN in the list: track until the release, which selects the item under the mouse
        trackHot(at: p, autoscroll: true)
        while let ev = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let q = convert(ev.locationInWindow, from: nil)
            if ev.type == .leftMouseDragged { trackHot(at: q, autoscroll: true); continue }
            if let i = item(at: q) { owner?.commit(i) }
            break
        }
    }

    private func trackScrollBar(_ e: NSEvent, at p: NSPoint) {
        let part = self.part(at: p)
        pressedPart = part
        needsDisplay = true
        defer { pressedPart = .none; needsDisplay = true }
        let grab = p.y - bar.thumb.minY
        func step() {
            switch part {
            case .up: scroll(to: top - 1)
            case .down: scroll(to: top + 1)
            case .pageUp: scroll(to: top - visible)
            case .pageDown: scroll(to: top + visible)
            default: break
            }
        }
        step()
        // SB_LINEUP/SB_PAGEUP repeat while held (first after the keyboard delay, then quicker)
        var next = part == .thumb ? Date.distantFuture : Date().addingTimeInterval(NSEvent.keyRepeatDelay)
        var lastPoint = p
        while let w = window {
            guard let ev = w.nextEvent(matching: [.leftMouseUp, .leftMouseDragged], until: next, inMode: .eventTracking, dequeue: true) else {
                // Timed out: repeat while the pointer stays on the part (a page stops when the thumb reaches it)
                if self.part(at: lastPoint) == part { step(); needsDisplay = true }
                next = Date().addingTimeInterval(0.05)
                continue
            }
            if ev.type == .leftMouseUp { break }
            if ev.type == .leftMouseDragged {
                lastPoint = convert(ev.locationInWindow, from: nil)
                if part == .thumb { scroll(to: DropList.top(forThumbAt: lastPoint.y - grab, bar: bar, count: items.count, visible: visible)) }
            }
        }
    }

    /// WM_MOUSEWHEEL: three lines a notch (SPI_GETWHEELSCROLLLINES default).
    override func scrollWheel(with e: NSEvent) {
        let lines = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / itemHeight : e.scrollingDeltaY * 3
        wheelRemainder += lines
        let n = Int(wheelRemainder.rounded(.towardZero))
        guard n != 0 else { return }
        wheelRemainder -= CGFloat(n)
        scroll(to: top - n)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // COLOR_WINDOW / COLOR_WINDOWTEXT; dark: the dialog colours (OnCtlColorListbox for LBS_COMBOBOX)
        let bg = Theme.dark ? Win.rgb(0x202020) : NSColor.white
        let fg = Theme.dark ? Win.text : NSColor.black
        bg.setFill(); bounds.fill()
        // WS_BORDER: COLOR_WINDOWFRAME (100, 100, 100), the same in both modes
        Win.rgb(0x646464).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        let ir = itemsRect
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: ir).addClip()
        for row in 0..<visible {
            let i = top + row
            guard i < items.count else { break }
            let r = rect(of: i)
            let selected = i == hotIndex
            if selected { Win.rgb(0x0078D7).setFill(); r.fill() }           // COLOR_HIGHLIGHT
            let s = items[i]
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: r).addClip()                                   // ETO_CLIPPED
            let x = rtl ? r.maxX - 2 - WinText.renderedWidth(s, font) : r.minX + 2
            WinText.draw(s, font, x: x, top: r.minY, color: selected ? .white : fg)   // COLOR_HIGHLIGHTTEXT
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.restoreGraphicsState()
        if hasScrollBar { drawScrollBar() }
    }

    /// The themed vertical scroll bar (Windows 10 "ScrollBar"; DarkMode_Explorer::ScrollBar in dark mode).
    private func drawScrollBar() {
        let b = bar
        let d = Theme.dark
        let active = hoverPart != .none || pressedPart != .none
        Win.rgb(d ? 0x171717 : 0xF0F0F0).setFill(); scrollRect.fill()
        for (r, part, up) in [(b.upArrow, Part.up, true), (b.downArrow, Part.down, false)] {
            let pressed = pressedPart == part, hot = hoverPart == part
            if pressed || hot {
                Win.rgb(pressed ? (d ? 0x9E9E9E : 0x606060) : (d ? 0x373737 : 0xDADADA)).setFill(); r.fill()
            }
            let canScroll = up ? top > 0 : top < items.count - visible
            let glyph: Int
            if !canScroll { glyph = d ? 0x3B3B3B : 0xBFBFBF }
            else if pressed { glyph = d ? 0x000000 : 0xFFFFFF }
            else if hot { glyph = d ? 0xFFFFFF : 0x000000 }
            else { glyph = active ? (d ? 0xA6A6A6 : 0x606060) : (d ? 0x676767 : 0x606060) }
            Win.rgb(glyph).setFill()
            let cx = r.midX, cy = r.midY
            let t = NSBezierPath()
            if up {
                t.move(to: NSPoint(x: cx - 4, y: cy + 2)); t.line(to: NSPoint(x: cx + 4, y: cy + 2)); t.line(to: NSPoint(x: cx, y: cy - 2))
            } else {
                t.move(to: NSPoint(x: cx - 4, y: cy - 2)); t.line(to: NSPoint(x: cx + 4, y: cy - 2)); t.line(to: NSPoint(x: cx, y: cy + 2))
            }
            t.close(); t.fill()
        }
        if b.thumb.height > 0 {
            let thumb: Int
            if pressedPart == .thumb { thumb = d ? 0xA6A6A6 : 0x606060 }
            else if hoverPart == .thumb { thumb = d ? 0x7A7A7A : 0xA6A6A6 }
            else { thumb = d ? 0x4D4D4D : 0xCDCDCD }
            Win.rgb(thumb).setFill()
            b.thumb.insetBy(dx: 1, dy: 0).fill()
        }
    }

    // MARK: Accessibility: a menu of the items, pressable

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .menu }
    override func accessibilityChildren() -> [Any]? {
        if axItems.count != items.count {
            axItems = items.indices.map { DropItemElement(list: self, index: $0) }
        }
        return axItems
    }
    override func accessibilityVisibleChildren() -> [Any]? {
        guard let all = accessibilityChildren() as? [DropItemElement] else { return nil }
        return Array(all[min(top, all.count)..<min(top + visible, all.count)])
    }
    override func accessibilitySelectedChildren() -> [Any]? {
        guard hotIndex >= 0, let all = accessibilityChildren(), hotIndex < all.count else { return [] }
        return [all[hotIndex]]
    }
    override func accessibilityParent() -> Any? { owner?.combo?.cell ?? super.accessibilityParent() }

    func screenRect(of index: Int) -> NSRect {
        guard let w = window else { return .zero }
        return w.convertToScreen(convert(rect(of: index), to: nil))
    }
}

/// One item of the open list for accessibility clients: AXMenuItem, AXPress selects it.
final class DropItemElement: NSAccessibilityElement {
    private weak var list: DropListView?
    let index: Int
    init(list: DropListView, index: Int) {
        self.list = list
        self.index = index
        super.init()
        setAccessibilityRole(.menuItem)
        setAccessibilityTitle(list.items[index])
        setAccessibilityParent(list)
    }
    override func accessibilityFrame() -> NSRect {
        MainActor.assumeIsolated { list?.screenRect(of: index) ?? .zero }
    }
    override func isAccessibilitySelected() -> Bool {
        MainActor.assumeIsolated { list?.hot == index }
    }
    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated {
            guard let l = list, let o = l.owner else { return false }
            o.commit(index)
            return true
        }
    }
}
