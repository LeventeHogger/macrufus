import AppKit
import RufusCore

// The drop-down of Fido's WPF ComboBox (Aero2 theme): a Popup under the box (as wide as it), a 1 px
// SystemColors.WindowFrameBrush border on SystemColors.WindowBrush, a ScrollViewer limited to MaxDropDownHeight
// (a third of the screen height), and ComboBoxItems with Padding 4,1 and the Aero2 "Itemsview" brushes.
// MacRufus deviation: Fido is always light on Windows; in dark mode the list takes Rufus' dark control colours.

@MainActor
final class WpfDropDown {
    let items: [String]
    let size: CGFloat
    let rtl: Bool
    /// IsSelected: the combo's SelectedIndex
    let selected: Int
    /// The keyboard focus, which follows the mouse (ComboBox.HighlightedInfo)
    fileprivate var focus: Int { didSet { if focus != oldValue { list?.needsDisplay = true } } }
    /// IsMouseOver
    fileprivate var mouseOver: Int? { didSet { if mouseOver != oldValue { list?.needsDisplay = true } } }
    private var result: Int?
    /// Closed by Tab (Shift+Tab: `true`): the focus moves on once the item is committed
    private(set) var tabbed: Bool?
    private var done = false
    private var panel: PopupPanel?
    private var list: ListView?
    private var scroll: WinScrollView?
    private var search = "", searchTime = Date.distantPast

    init(items: [String], selected: Int, size: CGFloat, rtl: Bool) {
        self.items = items; self.selected = selected; self.size = size; self.rtl = rtl
        focus = max(selected, 0)
    }

    /// ComboBoxItem: Padding 4,1 + BorderThickness 1 around a line of Segoe UI at the combo's FontSize (WPF line
    /// spacing 1.33)
    var itemHeight: CGFloat { (size * 1.33).rounded() + 4 }

    static var background: NSColor { Theme.dark ? Theme.color(.control) : Win.rgb(0xFFFFFF) }
    static var frame: NSColor { Win.rgb(0x646464) }

    /// Aero2 ComboBoxItem triggers: (background, border) as ARGB
    fileprivate func brushes(_ i: Int) -> (UInt32, UInt32)? {
        let sel = i == selected, over = mouseOver == i, foc = focus == i
        if Theme.dark {
            if over || (foc && !sel) { return (0xFF454545, 0xFF9B9B9B) }
            if sel { return foc ? (0x5426A0DA, 0xFF26A0DA) : (0xFF454545, 0xFF646464) }
            return nil
        }
        switch (sel, over, foc) {
        case (true, true, _): return (0x2E0080FF, 0x99006CD9)           // ItemsviewSelectedHover
        case (true, false, true): return (0x3D26A0DA, 0xFF26A0DA)       // ItemsviewSelected
        case (true, false, false): return (0x3DDADADA, 0xFFDADADA)      // ItemsviewSelectedNoFocus
        case (false, true, true): return (0x5426A0DA, 0xFF26A0DA)       // ItemsviewHoverFocus
        case (false, true, false): return (0x1F26A0DA, 0xA826A0DA)      // ItemsviewHover
        case (false, false, true): return (0x00000000, 0xFF26A0DA)      // ItemsviewFocus
        default: return nil
        }
    }

    static func argb(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255,
                alpha: CGFloat(v >> 24) / 255)
    }

    /// IsDropDownOpen = true under `combo`; returns the committed index, nil when closed without a choice.
    func track(below combo: NSView) -> Int? {
        guard let w = combo.window else { return nil }
        let cr = w.convertToScreen(combo.convert(combo.bounds, to: nil))
        let screen = w.screen ?? NSScreen.main
        let vis = screen?.visibleFrame ?? cr
        let ih = itemHeight
        // The popup is at least as wide as the combo (MinWidth = ActualWidth), wider for a longer item
        let widest = items.map { ceil(($0 as NSString).size(withAttributes: [.font: Wpf.font(size)]).width) }.max() ?? 0
        let maxH = floor((screen?.frame.height ?? 900) / 3)
        let rows = min(CGFloat(items.count), max(floor((maxH - 2) / ih), 1))
        let needsBar = CGFloat(items.count) > rows
        var width = max(cr.width, widest + 12 + (needsBar ? RufusDialogLayout.cxVScroll : 0) + 2)
        width = min(width, vis.width)
        let height = rows * ih + 2
        // Placement="Bottom", flipped above the combo when the screen has no room below
        var x = rtl ? cr.maxX - width : cr.minX
        x = max(vis.minX, min(x, vis.maxX - width))
        var top = cr.minY
        if top - height < vis.minY && cr.maxY + height <= vis.maxY { top = cr.maxY + height }

        let p = PopupPanel(contentSize: NSSize(width: width, height: height))
        p.appearance = NSApp.appearance
        p.backgroundColor = Self.background
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.onDraw = { _ in
            Self.background.setFill(); root.bounds.fill()
            Self.frame.setStroke(); NSBezierPath(rect: root.bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        let sv = WinScrollView(edge: .none, look: .wpf)
        sv.frame = root.bounds.insetBy(dx: 1, dy: 1)
        sv.autohidesScrollers = true
        sv.leftScroller = rtl
        sv.fill = Self.background
        sv.verticalLineScroll = ih
        let lv = ListView(owner: self)
        lv.frame = NSRect(x: 0, y: 0, width: sv.frame.width - (needsBar ? RufusDialogLayout.cxVScroll : 0), height: CGFloat(items.count) * ih)
        lv.autoresizingMask = [.width]
        sv.documentView = lv
        root.addSubview(sv)
        p.contentView = root
        p.setFrameTopLeftPoint(NSPoint(x: x, y: top))
        panel = p; list = lv; scroll = sv
        reveal(focus)
        p.orderFront(nil)

        var lastMouse = NSEvent.mouseLocation
        runPopupLoop(isDone: { done }, poll: {
            let m = NSEvent.mouseLocation
            guard m != lastMouse else { return }
            lastMouse = m
            if let i = index(atScreen: m) { mouseOver = i; focus = i } else { mouseOver = nil }
        }, handle: { e in handle(e, combo: combo) })
        p.orderOut(nil)
        panel = nil; list = nil; scroll = nil
        return result
    }

    private func index(atScreen m: NSPoint) -> Int? {
        guard let lv = list, let w = lv.window, let sv = scroll, w.frame.contains(m) else { return nil }
        let inClip = sv.contentView.convert(w.convertPoint(fromScreen: m), from: nil)
        guard sv.contentView.bounds.contains(inClip) else { return nil }
        let y = lv.convert(w.convertPoint(fromScreen: m), from: nil).y
        let i = Int(floor(y / itemHeight))
        return items.indices.contains(i) ? i : nil
    }

    /// BringIntoView of the focused item
    private func reveal(_ i: Int) {
        guard let sv = scroll, let lv = list else { return }
        lv.scrollToVisible(NSRect(x: 0, y: CGFloat(i) * itemHeight, width: 1, height: itemHeight))
        sv.reflectScrolledClipView(sv.contentView)
    }

    private func commit(_ i: Int) { result = i; done = true }

    private func handle(_ e: NSEvent, combo: NSView) {
        let m = NSEvent.mouseLocation
        let inside = panel?.frame.contains(m) ?? false
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Inside: the scroll bar takes it; outside (the combo included): the popup closes, the click is eaten
            if inside, let sv = scroll, let s = sv.verticalScroller, !s.isHidden,
               s.bounds.contains(s.convert(e.locationInWindow, from: nil)), e.window === panel {
                NSApp.sendEvent(e)
            } else if !inside { done = true }
        case .leftMouseUp:
            if inside, let i = index(atScreen: m) { commit(i) }
        case .scrollWheel:
            if inside { NSApp.sendEvent(e) }
        case .keyDown:
            key(e)
        case .keyUp, .flagsChanged, .rightMouseUp, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved:
            break
        default:
            NSApp.sendEvent(e)
        }
    }

    /// ComboBox.KeyDownHandler with the drop-down open
    private func key(_ e: NSEvent) {
        let page = max(Int((scroll?.contentView.bounds.height ?? itemHeight) / itemHeight) - 1, 1)
        let last = items.count - 1
        func move(_ i: Int) { focus = min(max(i, 0), last); mouseOver = nil; reveal(focus) }
        let alt = e.modifierFlags.contains(.option)
        switch Int(e.keyCode) {
        case 53: done = true                                            // Escape: close, keep the selection
        case 36, 76: commit(focus)                                      // Enter: commit the highlighted item
        case 48:                                                        // Tab: commit it, the focus moves on
            tabbed = e.modifierFlags.contains(.shift); commit(focus)
        case 118: commit(focus)                                         // F4
        case 125: if alt { commit(focus) } else { move(focus + 1) }     // Down / Alt+Down
        case 126: if alt { commit(focus) } else { move(focus - 1) }     // Up / Alt+Up
        case 115: move(0)                                               // Home
        case 119: move(last)                                            // End
        case 116: move(focus - page)                                    // PageUp
        case 121: move(focus + page)                                    // PageDown
        default:
            // TextSearch: the typed prefix (reset after a pause) finds the next item that starts with it
            guard let s = e.characters, !s.isEmpty, s.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return }
            if Date().timeIntervalSince(searchTime) > 1 { search = "" }
            searchTime = Date()
            search += s
            let order = Array(items.indices[focus...]) + Array(items.indices[..<focus])
            let start = search.count == 1 ? Array(order.dropFirst()) + [focus] : order
            if let i = start.first(where: { items[$0].lowercased().hasPrefix(search.lowercased()) }) { move(i) }
        }
    }

    fileprivate final class ListView: NSView {
        unowned let owner: WpfDropDown
        init(owner: WpfDropDown) { self.owner = owner; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            let o = owner
            let ih = o.itemHeight
            WpfDropDown.background.setFill(); dirtyRect.fill()
            let first = max(Int(floor(dirtyRect.minY / ih)), 0), lastRow = min(Int(ceil(dirtyRect.maxY / ih)), o.items.count)
            guard first < lastRow else { return }
            for i in first..<lastRow {
                let r = NSRect(x: 0, y: CGFloat(i) * ih, width: bounds.width, height: ih)
                if let (bg, border) = o.brushes(i) {
                    WpfDropDown.argb(bg).setFill(); r.fill()
                    WpfDropDown.argb(border).setStroke()
                    NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)).stroke()
                }
                // BorderThickness 1 + Padding 4,1
                let tr = NSRect(x: r.minX + 5, y: r.minY + 2, width: r.width - 10, height: r.height - 4)
                Wpf.drawText(o.items[i], size: o.size, color: Wpf.text, in: tr, align: o.rtl ? .right : .left, vcenter: true)
            }
        }
    }
}
