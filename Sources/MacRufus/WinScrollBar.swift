import AppKit
import RufusCore

// The WS_VSCROLL scroll bar of Rufus' edit and rich edit controls, and the frame those controls draw, in place of
// NSScrollView's macOS scrollers and bezel. Windows 10 SCROLLBAR theme class at 96 DPI (SM_CXVSCROLL = 17 px wide,
// 17 px arrow buttons), DarkMode_Explorer::ScrollBar in dark mode (darkmode.c DarkModeForChildCallback). The WPF
// look (Aero2 ScrollBar, chevron glyphs) serves Fido's drop-down list.
// No Windows reference image was available: the light colours are the Windows 10 / Aero2 scroll bar brushes, the
// dark ones Windows 10's dark Explorer scroll bar, both from documented values.

final class WinScroller: NSScroller {
    enum Look { case win32, wpf }
    var look: Look = .win32 { didSet { needsDisplay = true } }

    private enum Part: Equatable { case up, down, pageUp, pageDown, thumb }
    private var hover: Part?
    private var pressed: Part?

    override class var isCompatibleWithOverlayScrollers: Bool { false }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        RufusDialogLayout.cxVScroll
    }
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollerStyle = .legacy
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                       owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    // NSScroller invalidates only the rects of its own knob geometry when the value changes, not those of the thumb
    // drawn here: the old thumb stayed on screen as a trail. Any change redraws the whole bar.
    override var doubleValue: Double { didSet { needsDisplay = true } }
    override var knobProportion: CGFloat { didSet { needsDisplay = true } }
    override func setNeedsDisplay(_ invalidRect: NSRect) { super.setNeedsDisplay(bounds) }

    private var button: CGFloat { min(RufusDialogLayout.cxVScroll, floor(bounds.height / 2)) }
    /// Something to scroll: else the bar is drawn disabled (ESB_DISABLE_BOTH), without a thumb
    private var scrollable: Bool { isEnabled && knobProportion > 0 && knobProportion < 1 }
    private var track: NSRect { NSRect(x: 0, y: button, width: bounds.width, height: max(bounds.height - 2 * button, 0)) }
    private var thumb: NSRect {
        let t = track
        // SCROLL_MIN_THUMB; no thumb when the track is too short for one
        let len = max(floor(t.height * knobProportion), 8)
        guard scrollable, len < t.height else { return .zero }
        return NSRect(x: 0, y: t.minY + floor((t.height - len) * CGFloat(doubleValue)), width: bounds.width, height: len)
    }
    private func part(at p: NSPoint) -> Part? {
        guard bounds.contains(p) else { return nil }
        if p.y < button { return .up }
        if p.y >= bounds.height - button { return .down }
        let th = thumb
        if th.height > 0 {
            if th.contains(p) { return .thumb }
            return p.y < th.minY ? .pageUp : .pageDown
        }
        return nil
    }

    // MARK: Colours

    private struct Palette { let track, thumb, thumbHot, thumbPressed, glyph, glyphHot, buttonHot, glyphPressed, buttonPressed, glyphDisabled: Int }
    private var palette: Palette {
        Theme.dark
            ? Palette(track: 0x171717, thumb: 0x4D4D4D, thumbHot: 0x7A7A7A, thumbPressed: 0xA6A6A6, glyph: 0x676767, glyphHot: 0xE0E0E0,
                      buttonHot: 0x373737, glyphPressed: 0x171717, buttonPressed: 0xA6A6A6, glyphDisabled: 0x3B3B3B)
            : Palette(track: 0xF0F0F0, thumb: 0xCDCDCD, thumbHot: 0xA6A6A6, thumbPressed: 0x606060, glyph: 0x606060, glyphHot: 0x000000,
                      buttonHot: 0xDADADA, glyphPressed: 0xFFFFFF, buttonPressed: 0x606060, glyphDisabled: 0xBFBFBF)
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = palette
        Win.rgb(c.track).setFill(); bounds.fill()
        for (part, r) in [(Part.up, NSRect(x: 0, y: 0, width: bounds.width, height: button)),
                          (Part.down, NSRect(x: 0, y: bounds.height - button, width: bounds.width, height: button))] {
            var glyph = c.glyph
            if !scrollable { glyph = c.glyphDisabled }
            else if pressed == part && hover == part { Win.rgb(c.buttonPressed).setFill(); r.fill(); glyph = c.glyphPressed }
            else if hover == part || pressed == part { Win.rgb(c.buttonHot).setFill(); r.fill(); glyph = c.glyphHot }
            arrow(in: r, up: part == .up, color: Win.rgb(glyph))
        }
        let th = thumb
        if th.height > 0 {
            let fill = pressed == .thumb ? c.thumbPressed : (hover == .thumb ? c.thumbHot : c.thumb)
            Win.rgb(fill).setFill()
            // 1 px of track on each side of the thumb
            th.insetBy(dx: 1, dy: 0).fill()
        }
    }

    private func arrow(in r: NSRect, up: Bool, color: NSColor) {
        let cx = r.midX, cy = r.midY
        let p = NSBezierPath()
        switch look {
        case .win32:
            // A solid triangle, 7 × 4
            let h: CGFloat = 4, w: CGFloat = 7
            let tipY = up ? cy - h / 2 : cy + h / 2, baseY = up ? cy + h / 2 : cy - h / 2
            p.move(to: NSPoint(x: cx, y: tipY)); p.line(to: NSPoint(x: cx + w / 2, y: baseY)); p.line(to: NSPoint(x: cx - w / 2, y: baseY))
        case .wpf:
            // Aero2 ScrollBar.ArrowTop / ArrowBottom: a 7 × 6 chevron, 2 px thick
            let pts: [(CGFloat, CGFloat)] = [(0, 4), (0, 6), (3.5, 2.5), (7, 6), (7, 4), (3.5, 0.5)]
            for (i, q) in pts.enumerated() {
                let y = up ? q.1 : 6 - q.1
                let pt = NSPoint(x: cx - 3.5 + q.0, y: cy - 3 + y)
                if i == 0 { p.move(to: pt) } else { p.line(to: pt) }
            }
        }
        p.close()
        color.setFill(); p.fill()
    }

    // MARK: Mouse

    override func mouseEntered(with e: NSEvent) { updateHover(e) }
    override func mouseMoved(with e: NSEvent) { updateHover(e) }
    override func mouseExited(with e: NSEvent) { hover = nil; needsDisplay = true }
    private func updateHover(_ e: NSEvent) {
        let h = scrollable ? part(at: convert(e.locationInWindow, from: nil)) : nil
        if h != hover { hover = h; needsDisplay = true }
    }

    private var scrollView: NSScrollView? { superview as? NSScrollView }

    /// SB_LINEUP / SB_LINEDOWN / SB_PAGEUP / SB_PAGEDOWN / SB_THUMBTRACK on the clip view (a flipped document)
    private func scroll(by dy: CGFloat) {
        guard let sv = scrollView, let doc = sv.documentView else { return }
        let clip = sv.contentView
        var o = clip.bounds.origin
        let maxY = max(doc.frame.height - clip.bounds.height, 0)
        o.y = min(max(o.y + dy, 0), maxY)
        clip.scroll(to: o)
        sv.reflectScrolledClipView(clip)
    }
    private func scroll(toFraction f: CGFloat) {
        guard let sv = scrollView, let doc = sv.documentView else { return }
        let clip = sv.contentView
        let maxY = max(doc.frame.height - clip.bounds.height, 0)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: floor(maxY * min(max(f, 0), 1))))
        sv.reflectScrolledClipView(clip)
    }

    override func mouseDown(with e: NSEvent) {
        let p0 = convert(e.locationInWindow, from: nil)
        guard scrollable, let sv = scrollView, let hit = part(at: p0) else { return }
        pressed = hit
        hover = hit
        needsDisplay = true
        defer { pressed = nil; needsDisplay = true }
        let line = max(sv.verticalLineScroll, 1)
        let page = sv.contentView.bounds.height
        if hit == .thumb {
            let grab = p0.y - thumb.minY
            while let ev = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true),
                  ev.type == .leftMouseDragged {
                let y = convert(ev.locationInWindow, from: nil).y - grab
                let room = track.height - thumb.height
                if room > 0 { scroll(toFraction: (y - track.minY) / room) }
                needsDisplay = true
            }
            hover = part(at: convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil))
            return
        }
        // The arrows and the track repeat while the button is held over them: SCROLL_FIRST_DELAY, SCROLL_REPEAT_DELAY
        func step() {
            switch hit {
            case .up: scroll(by: -line)
            case .down: scroll(by: line)
            case .pageUp: scroll(by: -page)
            case .pageDown: scroll(by: page)
            case .thumb: break
            }
            needsDisplay = true
        }
        step()
        var delay = 0.2
        var mouse = p0
        while true {
            let ev = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: delay), inMode: .eventTracking, dequeue: true)
            if let ev {
                if ev.type == .leftMouseUp { break }
                mouse = convert(ev.locationInWindow, from: nil)
                hover = part(at: mouse)
                needsDisplay = true
                continue
            }
            delay = 0.05
            // Paging stops once the thumb reaches the pointer
            if part(at: mouse) == hit { step() }
        }
        hover = part(at: convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil))
    }
}

/// An NSScrollView framed and scrolled as a Windows edit / rich edit control: the edge in the non-client area, the
/// 17 px scroll bar inside it (on the left in a mirrored dialog), the text in what remains (the client area).
final class WinScrollView: NSScrollView, ThemeAware {
    enum Edge {
        case none
        /// WS_EX_CLIENTEDGE of an edit control: the themed 2 px edit border. Dark mode: WS_BORDER instead (darkmode.c)
        case client
        /// WS_EX_STATICEDGE of a rich edit: a 1 px sunken edge. Dark mode: WS_BORDER instead (darkmode.c)
        case staticEdge
    }
    var edge: Edge = .none { didSet { tile(); needsDisplay = true } }
    var leftScroller = false { didSet { tile() } }
    var fill: NSColor = Win.face { didSet { backgroundColor = fill; needsDisplay = true } }

    init(edge: Edge, look: WinScroller.Look = .win32) {
        super.init(frame: .zero)
        self.edge = edge
        borderType = .noBorder
        let clip = EdgeClipView()
        clip.owner = self
        contentView = clip
        let s = WinScroller(frame: NSRect(x: 0, y: 0, width: RufusDialogLayout.cxVScroll, height: 100))
        s.look = look
        verticalScroller = s
        hasVerticalScroller = true
        hasHorizontalScroller = false
        super.scrollerStyle = .legacy
        drawsBackground = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var scrollerStyle: NSScroller.Style {
        get { .legacy }
        set { super.scrollerStyle = .legacy }
    }

    var edgeWidth: CGFloat {
        switch edge {
        case .none: return 0
        case .client: return Theme.dark ? 1 : 2
        case .staticEdge: return 1
        }
    }

    /// The client area: inside the edge, beside the scroll bar
    /// Inside the edge (never a null rect, as insetBy makes of a frame smaller than the edge)
    private var inner: NSRect {
        let e = edgeWidth
        return NSRect(x: bounds.minX + e, y: bounds.minY + e, width: max(bounds.width - 2 * e, 0), height: max(bounds.height - 2 * e, 0))
    }
    fileprivate var clipRect: NSRect {
        let b = inner
        let sw = scrollerShown ? RufusDialogLayout.cxVScroll : 0
        return NSRect(x: leftScroller ? b.minX + sw : b.minX, y: b.minY, width: max(b.width - sw, 0), height: max(b.height, 0))
    }
    private var scrollerShown: Bool { hasVerticalScroller && verticalScroller?.isHidden == false }

    override func tile() {
        super.tile()
        guard bounds.width.isFinite, bounds.height.isFinite else { return }
        let b = inner
        let sw = scrollerShown ? RufusDialogLayout.cxVScroll : 0
        verticalScroller?.frame = NSRect(x: leftScroller ? b.minX : b.maxX - sw, y: b.minY, width: sw, height: max(b.height, 0))
        contentView.frame = clipRect
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill(); bounds.fill()
        let b = bounds
        func line(_ r: NSRect, _ c: Int) { Win.rgb(c).setFill(); r.fill() }
        // Flipped or not, the edges are symmetric but for the sunken edge's light/dark sides: compute in view space
        let topY = isFlipped ? b.minY : b.maxY - 1, bottomY = isFlipped ? b.maxY - 1 : b.minY
        switch edge {
        case .none: break
        case _ where Theme.dark:
            Win.edge.setStroke(); NSBezierPath(rect: b.insetBy(dx: 0.5, dy: 0.5)).stroke()
        case .client:
            Win.rgb(0x7A7A7A).setStroke(); NSBezierPath(rect: b.insetBy(dx: 0.5, dy: 0.5)).stroke()
        case .staticEdge:
            // BDR_SUNKENOUTER: COLOR_3DSHADOW top and left, COLOR_3DHILIGHT bottom and right
            line(NSRect(x: b.minX, y: topY, width: b.width, height: 1), 0xA0A0A0)
            line(NSRect(x: b.minX, y: b.minY, width: 1, height: b.height), 0xA0A0A0)
            line(NSRect(x: b.minX, y: bottomY, width: b.width, height: 1), 0xFFFFFF)
            line(NSRect(x: b.maxX - 1, y: b.minY, width: 1, height: b.height), 0xFFFFFF)
        }
    }

    func themeChanged() { tile(); needsDisplay = true; verticalScroller?.needsDisplay = true }
}

/// NSScrollView places its clip view over the whole frame in more places than tile(): this one keeps to the client
/// area of its WinScrollView.
private final class EdgeClipView: NSClipView {
    weak var owner: WinScrollView?
    /// The owner's client area, once it has a usable frame (tile() also runs from init, before it has one)
    private var target: NSRect? {
        guard let r = owner?.clipRect, r.minX.isFinite, r.minY.isFinite, r.width.isFinite, r.height.isFinite else { return nil }
        return r
    }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(target?.size ?? s) }
    override func setFrameOrigin(_ p: NSPoint) { super.setFrameOrigin(target?.origin ?? p) }
}
