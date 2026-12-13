import CoreGraphics

/// The drop-down list (ComboLBox) of a CBS_DROPDOWNLIST combo box as comctl32 v6 shows it: placement, scrolling and
/// keyboard navigation. Pure geometry so that it can be tested; WinDropList draws it.
public enum DropList {
    /// CB_SETMINVISIBLE default (comctl32 v6); Rufus never changes it.
    public static let minVisible = 30
    /// The list window's WS_BORDER: 1 px on every side.
    public static let border: CGFloat = 1

    public struct Placement: Equatable, Sendable {
        /// The list window, in screen coordinates with y growing upwards (AppKit).
        public var frame: CGRect
        /// Items that fit (the page size of the list box).
        public var visible: Int
        /// Opened above the control because the space below was too small.
        public var above: Bool
    }

    /// CBDropDown: the list starts at the bottom edge of the control, left aligned (right aligned when mirrored), as
    /// wide as CB_SETDROPPEDWIDTH asks or the control, whichever is wider, and as tall as min(count, minVisible) items
    /// plus the border. When it would leave the work area at the bottom it opens above the control instead; when it
    /// fits neither way it takes the larger side and loses whole items.
    public static func place(control: CGRect, droppedWidth: CGFloat, count: Int, itemHeight: CGFloat, workArea: CGRect,
                             rtl: Bool, minVisible: Int = DropList.minVisible) -> Placement {
        let width = max(droppedWidth, control.width)
        var visible = max(min(count, max(minVisible, 1)), 1)
        func height(_ n: Int) -> CGFloat { CGFloat(n) * itemHeight + 2 * border }
        let below = control.minY - workArea.minY
        let aboveRoom = workArea.maxY - control.maxY
        var above = false
        if height(visible) > below {
            if height(visible) <= aboveRoom || aboveRoom > below { above = true }
            let room = above ? aboveRoom : below
            while visible > 1 && height(visible) > room { visible -= 1 }
        }
        let h = height(visible)
        var x = rtl ? control.maxX - width : control.minX
        // Keep it on the screen horizontally
        if x + width > workArea.maxX { x = workArea.maxX - width }
        if x < workArea.minX { x = workArea.minX }
        let y = above ? control.maxY : control.minY - h
        return Placement(frame: CGRect(x: x, y: y, width: width, height: h), visible: visible, above: above)
    }

    /// LB_SETTOPINDEX as CBDropDown sends it with the current selection: as far down as the last page allows.
    public static func initialTop(selected: Int, count: Int, visible: Int) -> Int {
        clampTop(max(selected, 0), count: count, visible: visible)
    }

    public static func clampTop(_ top: Int, count: Int, visible: Int) -> Int {
        max(0, min(top, count - visible))
    }

    /// LISTBOX_MakeItemVisible: the smallest scroll that shows `index`.
    public static func top(showing index: Int, top: Int, count: Int, visible: Int) -> Int {
        guard index >= 0 else { return top }
        if index < top { return index }
        if index >= top + visible { return clampTop(index - visible + 1, count: count, visible: visible) }
        return top
    }

    /// COMBO_WM_MOUSEWHEEL turns each WM_MOUSEWHEEL into one VK_UP (delta > 0) or VK_DOWN on the closed control.
    /// Notches from macOS scroll events: one per event of a line-based wheel, one per `precisePerStep` points of a
    /// trackpad or Magic Mouse (whose deltas a precision touchpad also sends as many small WM_MOUSEWHEEL), momentum
    /// ignored. A positive count is towards the top of the list (the content scrolls down), so the direction follows
    /// the macOS scroll direction setting, as in the open list.
    public struct Wheel: Sendable {
        public static let precisePerStep: CGFloat = 16
        private var acc: CGFloat = 0
        public init() {}
        public mutating func steps(deltaY: CGFloat, precise: Bool, began: Bool, momentum: Bool) -> Int {
            if began { acc = 0 }
            guard !momentum else { return 0 }
            guard precise else { return deltaY > 0 ? 1 : deltaY < 0 ? -1 : 0 }
            acc += deltaY
            let n = Int(acc / Self.precisePerStep)
            acc -= CGFloat(n) * Self.precisePerStep
            return n
        }
    }

    public enum Key: Sendable { case up, down, pageUp, pageDown, home, end }

    /// LISTBOX_HandleKeyDown for a single-column list box (Left/Right act as Up/Down): the item the caret moves to.
    /// Without a current item Down and Up start at the first one.
    public static func move(_ key: Key, from current: Int, count: Int, page: Int) -> Int {
        guard count > 0 else { return -1 }
        let page = max(page, 1)
        let c = current
        var n: Int
        switch key {
        case .up: n = c < 0 ? 0 : c - 1
        case .down: n = c < 0 ? 0 : c + 1
        case .pageUp: n = c - page + 1
        case .pageDown: n = c + page - 1
        case .home: n = 0
        case .end: n = count - 1
        }
        if key == .pageUp || key == .pageDown, page == 1 { n = c + (key == .pageUp ? -1 : 1) }
        return max(0, min(n, count - 1))
    }

    /// LISTBOX_HandleChar: the next item after `current` whose text starts with `ch` (case-insensitive), wrapping.
    public static func typeAhead(_ ch: Character, items: [String], from current: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        let key = String(ch).lowercased()
        for k in 1...items.count {
            let i = ((current < 0 ? -1 : current) + k) % items.count
            if items[i].lowercased().hasPrefix(key) { return i }
        }
        return nil
    }

    /// The item under a point given in list client coordinates (y down from the top of the first visible item).
    public static func item(atY y: CGFloat, top: Int, count: Int, visible: Int, itemHeight: CGFloat) -> Int? {
        guard y >= 0, itemHeight > 0 else { return nil }
        let row = Int(y / itemHeight)
        guard row < visible else { return nil }
        let i = top + row
        return i < count ? i : nil
    }

    /// The vertical scroll bar: arrow buttons as tall as the bar is wide, the thumb proportional to the page.
    public struct ScrollBar: Equatable, Sendable {
        public var upArrow: CGRect, downArrow: CGRect, track: CGRect, thumb: CGRect
    }

    /// SM_CYVSCROLL arrows and a proportional thumb of at least SM_CYVTHUMB (both 17 px at 96 DPI, like cxVScroll).
    public static func scrollBar(in r: CGRect, top: Int, count: Int, visible: Int, arrow: CGFloat = 17, minThumb: CGFloat = 17) -> ScrollBar {
        let a = min(arrow, floor(r.height / 2))
        let up = CGRect(x: r.minX, y: r.minY, width: r.width, height: a)
        let down = CGRect(x: r.minX, y: r.maxY - a, width: r.width, height: a)
        let track = CGRect(x: r.minX, y: up.maxY, width: r.width, height: max(down.minY - up.maxY, 0))
        guard count > visible, track.height > 0 else { return ScrollBar(upArrow: up, downArrow: down, track: track, thumb: .zero) }
        let len = min(max(floor(track.height * CGFloat(visible) / CGFloat(count)), minThumb), track.height)
        let range = CGFloat(count - visible)
        let pos = range > 0 ? floor((track.height - len) * CGFloat(top) / range) : 0
        return ScrollBar(upArrow: up, downArrow: down, track: track,
                         thumb: CGRect(x: r.minX, y: track.minY + pos, width: r.width, height: len))
    }

    /// The first item when the thumb's top edge is dragged to `thumbTop` (track coordinates).
    public static func top(forThumbAt thumbTop: CGFloat, bar: ScrollBar, count: Int, visible: Int) -> Int {
        let free = bar.track.height - bar.thumb.height
        guard free > 0, count > visible else { return 0 }
        let f = (thumbTop - bar.track.minY) / free
        return clampTop(Int((f * CGFloat(count - visible)).rounded()), count: count, visible: visible)
    }
}
