import AppKit
import RufusCore

// Rufus' tool tips (CreateTooltipEx(), stdlg.c:1325-1376) and the toolbar / status bar ones, in place of
// NSView.toolTip: a comctl32 tooltips_class32 window with WS_POPUP | TTS_NOPREFIX | TTS_ALWAYSTIP, Windows 10 visual
// style (DarkMode_Explorer in dark mode, SetDarkTheme()), the comctl32 timing and placement.
// No Windows reference image was available: colours and margins are Windows 10's TOOLTIP theme class at 96 DPI.

@MainActor
enum WinToolTip {
    enum Placement {
        /// TTF_CENTERTIP (controls that are not buttons, stdlg.c:1367-1369): centred under the control
        case below
        /// Buttons, check boxes, toolbar buttons and the status bar: under the pointer
        case cursor
    }

    /// GetDoubleClickTime() = 500 ms: TTDT_INITIAL; TTDT_RESHOW is a fifth of it, TTDT_AUTOPOP ten times it
    static let initialDelay = 0.5, reshowDelay = 0.1, defaultAutopop = 5.0
    /// TTM_SETMAXTIPWIDTH, 150 * fScale (TooltipCallback, stdlg.c:1306)
    nonisolated static let rufusMaxWidth: CGFloat = 150

    /// One TTM_ADDTOOL: the tracking area owner of its control.
    final class Tool: NSResponder {
        weak var view: NSView?
        var text: String
        var autopop: Double
        var placement: Placement
        var maxWidth: CGFloat?
        var area: NSTrackingArea?
        init(view: NSView, text: String, autopop: Double, placement: Placement, maxWidth: CGFloat?) {
            self.view = view; self.text = text; self.autopop = autopop; self.placement = placement; self.maxWidth = maxWidth
            super.init()
        }
        required init?(coder: NSCoder) { fatalError() }
        override func mouseEntered(with e: NSEvent) { WinToolTip.entered(self) }
        override func mouseExited(with e: NSEvent) { WinToolTip.exited(self) }
        override func mouseMoved(with e: NSEvent) { WinToolTip.moved(self) }
    }

    private static var tools: [Tool] = []
    private static var current: Tool?
    private static var shown: Tool?
    /// After a click or the autopop, the tip comes back only once the pointer has left the control
    private static var suppressed = false
    private static var showTimer: Timer?, popTimer: Timer?
    private static var lastLeave = Date.distantPast
    private static var panel: PopupPanel?
    private static var monitor: Any?

    /// CreateTooltip(hControl, message, duration) / DestroyTooltip (nil). `autopop`: the duration in ms, -1 for the
    /// default. The text is also the control's accessibility help.
    static func set(_ v: NSView, _ text: String?, autopop: Int = -1, placement: Placement? = nil, maxWidth: CGFloat? = rufusMaxWidth) {
        tools.removeAll { $0.view == nil }
        v.toolTip = nil
        v.setAccessibilityHelp(text)
        let existing = tools.first { $0.view === v }
        guard let text, !text.isEmpty else {
            if let t = existing {
                if let a = t.area { v.removeTrackingArea(a) }
                tools.removeAll { $0 === t }
                if current === t || shown === t { hide(); current = nil }
            }
            return
        }
        let p = placement ?? (v is NSButton && !(v is NSPopUpButton) ? .cursor : .below)
        let d = autopop < 0 ? defaultAutopop : Double(autopop) / 1000
        if let t = existing {
            t.text = text; t.autopop = d; t.placement = p; t.maxWidth = maxWidth
            if shown === t { show(t) }
            return
        }
        let t = Tool(view: v, text: text, autopop: d, placement: p, maxWidth: maxWidth)
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: t)
        v.addTrackingArea(a)
        t.area = a
        tools.append(t)
        installMonitor()
    }

    /// The text of a control's tip (nil when it has none).
    static func text(of v: NSView) -> String? { tools.first { $0.view === v }?.text }

    private static func installMonitor() {
        guard monitor == nil else { return }
        // WM_xBUTTONDOWN relayed by TTF_SUBCLASS pops the tip; the wheel is not relayed (Rufus in Windows 11: the tip
        // of a combo stays up while the wheel changes its selection)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { e in
            MainActor.assumeIsolated {
                if current != nil { suppressed = true }
                showTimer?.invalidate(); showTimer = nil
                hide()
            }
            return e
        }
    }

    private static func schedule(_ delay: Double, _ f: @escaping @MainActor () -> Void) -> Timer {
        let t = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { f() } }
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    fileprivate static func entered(_ t: Tool) {
        if current === t { return }
        let wasShown = shown != nil
        if wasShown { hide() }
        current = t
        suppressed = false
        showTimer?.invalidate()
        // Straight from one tool to another while a tip is up: TTDT_RESHOW instead of TTDT_INITIAL
        let quick = wasShown || Date().timeIntervalSince(lastLeave) < reshowDelay
        showTimer = schedule(quick ? reshowDelay : initialDelay) { if current === t && !suppressed { show(t) } }
    }

    fileprivate static func exited(_ t: Tool) {
        guard current === t else { return }
        showTimer?.invalidate(); showTimer = nil
        if shown === t { hide(); lastLeave = Date() }
        current = nil
    }

    fileprivate static func moved(_ t: Tool) {
        if current !== t { entered(t); return }
        // Moving over the tool restarts the autopop timer (TOOLTIPS_RelayEvent)
        if shown === t { armPop(t) }
    }

    private static func armPop(_ t: Tool) {
        popTimer?.invalidate()
        popTimer = schedule(t.autopop) {
            hide()
            suppressed = true
        }
    }

    /// Whether the control would get the mouse messages that drive its tip: a disabled control, or one under a modal
    /// dialog (EnableWindow(FALSE) on its owner), gets none.
    private static func active(_ v: NSView) -> Bool {
        guard let w = v.window, w.isVisible, !v.isHiddenOrHasHiddenAncestor else { return false }
        if let c = v as? NSControl, !c.isEnabled { return false }
        if let h = v as? HelpLabel, !h.enabled { return false }
        if let m = NSApp.modalWindow, m !== w { return false }
        return true
    }

    static func hide() {
        popTimer?.invalidate(); popTimer = nil
        shown = nil
        panel?.orderOut(nil)
    }

    /// The lines of a tip: DrawText(DT_WORDBREAK) at the maximum width, or one line per '\n' without one
    static func lines(_ text: String, maxWidth: CGFloat?) -> [String] {
        let m = WinFontMetrics.of(Win.dialogFont)
        if let w = maxWidth { return m.wrap(text, width: Int(w), noPrefix: true) }
        return text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    // TOOLTIP theme class (TTP_STANDARD): 1 px border, text inset
    static let insetX: CGFloat = 6, insetY: CGFloat = 4
    static var background: NSColor { Theme.dark ? Win.rgb(0x2B2B2B) : Win.rgb(0xFFFFFF) }
    static var border: NSColor { Win.rgb(0x767676) }
    static var textColor: NSColor { Theme.dark ? Win.rgb(0xFFFFFF) : Win.rgb(0x575757) }

    /// Shows the tip of `v` now (the initial delay elapsed).
    static func show(for v: NSView) {
        guard let t = tools.first(where: { $0.view === v }) else { return }
        current = t
        show(t)
    }

    private static func show(_ t: Tool) {
        guard let v = t.view, active(v) else { return }
        let f = Win.dialogFont
        let m = WinFontMetrics.of(f)
        let ls = lines(t.text, maxWidth: t.maxWidth)
        let tw = ceil(ls.map { CGFloat(m.width($0)) }.max() ?? 0)
        let size = NSSize(width: tw + 2 * insetX, height: CGFloat(ls.count * m.height) + 2 * insetY)
        // The tooltip window is mirrored in RTL (WS_EX_LAYOUTRTL): its lines are right-aligned
        let rtl = AppController.shared?.loc.rtl ?? false
        let p = panel ?? PopupPanel(contentSize: size)
        panel = p
        p.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        p.ignoresMouseEvents = true
        p.appearance = NSApp.appearance
        p.backgroundColor = background
        let view = FlippedView(frame: NSRect(origin: .zero, size: size))
        view.onDraw = { _ in
            background.setFill(); view.bounds.fill()
            border.setStroke(); NSBezierPath(rect: view.bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
            var y = insetY
            for l in ls {
                let w = WinText.renderedWidth(l, f, available: tw)
                WinText.draw(l, f, x: rtl ? size.width - insetX - w : insetX, top: y, color: textColor, available: tw)
                y += CGFloat(m.height)
            }
        }
        p.contentView = view
        p.setContentSize(size)
        // Placement (TOOLTIPS_Show): centred 2 px under the control, or under the pointer (cursor height); above the
        // control / pointer when it would leave the screen, and kept on it horizontally
        let vr = v.window!.convertToScreen(v.convert(v.bounds, to: nil))
        let mouse = NSEvent.mouseLocation
        let vis = (v.window?.screen ?? NSScreen.main)?.visibleFrame ?? vr
        var x: CGFloat, top: CGFloat
        switch t.placement {
        case .below:
            x = floor(vr.midX - size.width / 2)
            top = vr.minY - 2
            if top - size.height < vis.minY { top = vr.maxY + size.height }
        case .cursor:
            x = mouse.x
            top = mouse.y - 20
            if top - size.height < vis.minY { top = mouse.y + size.height }
        }
        x = max(vis.minX, min(x, vis.maxX - size.width))
        p.setFrameTopLeftPoint(NSPoint(x: x, y: top))
        p.orderFront(nil)
        shown = t
        armPop(t)
    }
}
