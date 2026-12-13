import AppKit
import RufusCore

// Windows 10 look-alike controls for the Rufus dialogs. Every view lives in a flipped container so the
// coordinates computed by MainLayout / RufusDialogLayout (Windows client pixels at 96 DPI = points) are used as is.
// Text is placed with the GDI metrics of the Windows fonts (WinFontMetrics): the baseline sits where Windows puts
// it, and the string is drawn in Segoe UI when installed, otherwise in the system font shrunk until it is no wider
// than the Windows text extent.

/// Light (Windows 10 classic) and dark (darkmode.c) colours.
@MainActor
enum Theme {
    /// is_darkmode_enabled
    static var dark = false
    /// color_accent (darkmode.c InitAccentColor): the system accent when light enough, else DARKMODE_TOOLBAR_ICON_COLOR.
    static var accentColor = Win.rgb(0xFFD700)

    enum Role { case face, window, separator, control }

    static func color(_ r: Role) -> NSColor {
        switch r {
        case .face: return dark ? Win.rgb(0x202020) : Win.rgb(0xF0F0F0)            // dialog background
        // The white message panel / separator of the custom message boxes: the dark WM_CTLCOLORSTATIC handler
        // runs first and paints every static with the dialog background.
        case .window: return dark ? Win.rgb(0x202020) : .white
        case .separator: return dark ? Win.rgb(0x202020) : Win.rgb(0xE3E3E3)        // COLOR_3DLIGHT
        case .control: return dark ? Win.rgb(0x383838) : .white
        }
    }

    /// DarkMode setting: 0 = follow the system, 1 = dark, anything else = light (GetDarkModeFromRegistry).
    static func resolve(setting: Int, systemDark: Bool) -> Bool {
        switch setting {
        case 0: return systemDark
        case 1: return true
        default: return false
        }
    }

    /// Perceived lightness (CIE L*) of an sRGB colour, as CalculatePerceivedLightness().
    static func lightness(_ c: NSColor) -> Double {
        guard let s = c.usingColorSpace(.sRGB) else { return 0 }
        func lin(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let y = 0.2126 * lin(Double(s.redComponent)) + 0.7152 * lin(Double(s.greenComponent)) + 0.0722 * lin(Double(s.blueComponent))
        return y <= 216.0 / 24389.0 ? y * 24389.0 / 27.0 : pow(y, 1.0 / 3.0) * 116.0 - 16.0
    }

    static func initAccentColor() {
        let a = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? Win.blue
        accentColor = lightness(a) < 50.0 - 4.0 ? Win.rgb(0xFFD700) : a
    }

    /// Applies the mode to the application (title bars, menus, tool tips, panels) and repaints every window.
    /// When following the system the application appearance stays unset, so that it tracks the system setting.
    static func apply(dark d: Bool, follow: Bool) {
        dark = d
        if d { initAccentColor() }
        NSApp.appearance = follow ? nil : NSAppearance(named: d ? .darkAqua : .aqua)
        for w in NSApp.windows {
            w.appearance = NSApp.appearance
            w.contentView.map(redraw)
        }
    }

    static var systemIsDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func redraw(_ v: NSView) {
        v.needsDisplay = true
        (v as? ThemeAware)?.themeChanged()
        v.subviews.forEach(redraw)
    }
}


/// Views that cache colours (layers, text views) refresh them here.
@MainActor
protocol ThemeAware: AnyObject { func themeChanged() }

@MainActor
enum Win {
    static var face: NSColor { Theme.color(.face) }
    static var text: NSColor { Theme.dark ? rgb(0xE0E0E0) : .black }                  // DARKMODE_NORMAL_TEXT_COLOR
    static var grayText: NSColor { Theme.dark ? rgb(0x808080) : rgb(0x6D6D6D) }       // DARKMODE_DISABLED_TEXT_COLOR / COLOR_GRAYTEXT
    static var shadow: NSColor { Theme.dark ? rgb(0x808080) : rgb(0xA0A0A0) }         // COLOR_3DSHADOW (timer)
    static var edge: NSColor { rgb(0x646464) }                                         // DARKMODE_NORMAL_CONTROL_EDGE_COLOR
    static var hotEdge: NSColor { rgb(0x9B9B9B) }                                      // DARKMODE_HOT_CONTROL_EDGE_COLOR
    static var hotBackground: NSColor { rgb(0x454545) }                                // DARKMODE_HOT_CONTROL_BACKGROUND_COLOR
    static let blue = NSColor(srgbRed: 0x29 / 255, green: 0x80 / 255, blue: 0xB9 / 255, alpha: 1)   // TOOLBAR_ICON_COLOR
    /// The toolbar icon / hyperlink colour.
    static var iconColor: NSColor { Theme.dark ? Theme.accentColor : blue }
    static func rgb(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// Font of the dialogs: Segoe UI 9 pt, Segoe UI Symbol 9 pt for Thai (GetDialogTemplate).
    static var dialogFont: WinFont = .segoeUI9

    /// GetTextExtentPoint32 with the Windows metrics.
    static func measure(_ s: String, _ f: LayoutFont) -> CGSize { LayoutTexts.winMeasure(dialogFont: dialogFont)(s, f) }
    static func width(_ s: String, _ f: WinFont? = nil) -> CGFloat { CGFloat(WinFontMetrics.of(f ?? dialogFont).width(s)) }

    /// CharUpperBuffU (Unicode-aware; "Schließen" → "SCHLIESSEN" like the special case of rufus.c:2101).
    static func upper(_ s: String) -> String { s.uppercased() }

    /// Strips the Windows mnemonic '&' (a literal "&&" stays "&").
    static func noAmp(_ s: String) -> String { WinFontMetrics.stripPrefix(s) }
}

/// Text output with Windows geometry.
@MainActor
enum WinText {
    /// The installed face that has the Windows metrics, if any.
    static func installed(_ f: WinFont) -> NSFont? {
        switch f {
        case .segoeUI9: return NSFont(name: "SegoeUI", size: 12) ?? NSFont(name: "Segoe UI", size: 12)
        case .segoeUISymbol9: return NSFont(name: "SegoeUISymbol", size: 12) ?? NSFont(name: "Segoe UI Symbol", size: 12)
        case .segoeUISemibold14: return NSFont(name: "SegoeUI-Semibold", size: 19) ?? NSFont(name: "Segoe UI Semibold", size: 19)
        case .courierNew9: return NSFont(name: "CourierNewPSMT", size: 12)
        case .msSansSerif8: return NSFont(name: "MicrosoftSansSerif", size: 11)
        case .msSansSerif10: return NSFont(name: "MicrosoftSansSerif", size: 13)
        }
    }
    private static var fallbackCache: [WinFont: NSFont] = [:]
    static func base(_ f: WinFont) -> NSFont {
        if let i = installed(f) { return i }
        if let c = fallbackCache[f] { return c }
        let r: NSFont
        switch f {
        case .segoeUI9, .segoeUISymbol9: r = .systemFont(ofSize: 12)
        case .segoeUISemibold14: r = .systemFont(ofSize: 19, weight: .semibold)
        case .courierNew9: r = .monospacedSystemFont(ofSize: 12, weight: .regular)
        case .msSansSerif8: r = .systemFont(ofSize: 11)
        case .msSansSerif10: r = .systemFont(ofSize: 13)
        }
        fallbackCache[f] = r
        return r
    }

    private static var fitCache: [String: NSFont] = [:]
    /// The font to draw `s` with: the Windows face (or the fallback at the same pixel size), shrunk only when the
    /// string would not fit the space the control gives it (`available`). Without `available` the space is the
    /// string's own GDI extent: for controls sized to their text (headers, toolbar toggles, group box captions,
    /// rich text runs). Even the real faces may need it: Core Text uses fractional advances where GDI uses the
    /// rounded hdmx ones (Courier New 9 pt: 7.2 px instead of 7 px).
    static func font(for s: String, _ f: WinFont, bold: Bool = false, available: CGFloat? = nil) -> NSFont {
        var b = base(f)
        if bold { b = NSFontManager.shared.convert(b, toHaveTrait: .boldFontMask) }
        if s.isEmpty { return b }
        let target = available ?? (CGFloat(WinFontMetrics.of(f).width(s)) + (bold ? CGFloat(s.count) : 0))
        let key = "\(f)|\(bold)|\(target)|\(s)"
        if let c = fitCache[key] { return c }
        var size = b.pointSize
        var font = b
        var actual = (s as NSString).size(withAttributes: [.font: font]).width
        if actual > target, actual > 0 {
            size = floor(b.pointSize * target / actual * 4) / 4
            font = b.withSize(size)
            actual = (s as NSString).size(withAttributes: [.font: font]).width
            while actual > target, size > 5 {
                size -= 0.25
                font = b.withSize(size)
                actual = (s as NSString).size(withAttributes: [.font: font]).width
            }
        }
        if fitCache.count > 4000 { fitCache.removeAll() }
        fitCache[key] = font
        return font
    }

    enum Align { case left, center, right }

    /// Draws one line. `top` is the top of the Windows text cell; the baseline goes tmAscent below it.
    static func draw(_ s: String, _ f: WinFont, x: CGFloat, top: CGFloat, color: NSColor, bold: Bool = false,
                     available: CGFloat? = nil) {
        guard !s.isEmpty else { return }
        let font = font(for: s, f, bold: bold, available: available)
        let ascent = CGFloat(WinFontMetrics.of(f).ascent)
        (s as NSString).draw(at: NSPoint(x: x, y: top + ascent - font.ascender), withAttributes: [.font: font, .foregroundColor: color])
    }

    /// The width `s` is drawn with (after any shrinking), for alignment.
    static func renderedWidth(_ s: String, _ f: WinFont, available: CGFloat? = nil) -> CGFloat {
        guard !s.isEmpty else { return 0 }
        return ceil((s as NSString).size(withAttributes: [.font: font(for: s, f, available: available)]).width)
    }

    /// DrawText(DT_SINGLELINE) in a rectangle, optionally DT_VCENTER; prefixes processed unless `noPrefix`.
    static func drawLine(_ text: String, _ f: WinFont, in r: NSRect, align: Align = .left, vcenter: Bool = false,
                         color: NSColor, noPrefix: Bool = false) {
        let s = noPrefix ? text : WinFontMetrics.stripPrefix(text)
        let m = WinFontMetrics.of(f)
        let w = renderedWidth(s, f, available: r.width)
        let x: CGFloat
        switch align {
        case .left: x = r.minX
        case .center: x = r.minX + floor((r.width - w) / 2)
        case .right: x = r.maxX - w
        }
        let top = vcenter ? r.minY + floor((r.height - CGFloat(m.height)) / 2) : r.minY
        NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: r).addClip()
        draw(s, f, x: x, top: top, color: color, available: r.width)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// DrawText(DT_WORDBREAK): the lines WinFontMetrics.wrap() produces, tmHeight apart.
    static func drawWrapped(_ text: String, _ f: WinFont, in r: NSRect, rtl: Bool, color: NSColor, noPrefix: Bool = false) {
        let m = WinFontMetrics.of(f)
        var y = r.minY
        NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: r).addClip()
        for line in m.wrap(text, width: Int(r.width), noPrefix: noPrefix) {
            let w = rtl ? renderedWidth(line, f, available: r.width) : 0
            draw(line, f, x: rtl ? r.maxX - w : r.minX, top: y, color: color, available: r.width)
            y += CGFloat(m.height)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// DT_PATH_ELLIPSIS / DT_END_ELLIPSIS: shortens `s` with "..." until it fits `width` (Windows metrics).
    static func ellipsize(_ s: String, _ f: WinFont, width: CGFloat, path: Bool) -> String {
        let m = WinFontMetrics.of(f)
        if CGFloat(m.width(s)) <= width { return s }
        var chars = Array(s)
        if path, let slash = chars.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            // Keep the last path component, eat from its left
            var head = Array(chars[..<slash]), tail = Array(chars[slash...])
            while !head.isEmpty {
                head.removeLast()
                let c = String(head) + "..." + String(tail)
                if CGFloat(m.width(c)) <= width { return c }
            }
            chars = tail
            tail = []
        }
        while !chars.isEmpty {
            chars.removeLast()
            let c = String(chars) + "..."
            if CGFloat(m.width(c)) <= width { return c }
        }
        return "..."
    }
}

/// Resource lookup: the app bundle first, then the source tree (swift run).
@MainActor
enum Res {
    static func url(_ rel: String) -> URL? {
        if let r = Bundle.main.resourceURL?.appendingPathComponent(rel), FileManager.default.fileExists(atPath: r.path) { return r }
        #if DEBUG
        // Development builds run from .build and read the source tree (release builds must not embed the build path)
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources").appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: src.path) ? src : nil
        #else
        let p = Paths.resource(rel)
        return FileManager.default.fileExists(atPath: p.path) ? p : nil
        #endif
    }

    /// The original toolbar icon: 16 px at 1x and 32 px as the @2x representation, unmodified.
    static func icon(_ name: String, mirrored: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: 16, height: 16))
        for px in [16, 32] {
            guard let u = url("icons/\(name)-\(px).png"), let d = try? Data(contentsOf: u), let rep = NSBitmapImageRep(data: d) else { continue }
            rep.size = NSSize(width: 16, height: 16)
            img.addRepresentation(rep)
        }
        guard mirrored else { return img }
        return NSImage(size: img.size, flipped: false) { r in
            let t = NSAffineTransform(); t.translateX(by: r.width, yBy: 0); t.scaleX(by: -1, yBy: 1); t.concat()
            img.draw(in: r); return true
        }
    }

    /// ChangeIconColor(): every non-transparent pixel of the monochrome icon takes `color`.
    static func tinted(_ img: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: img.size, flipped: false) { r in
            img.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
    }
}

/// WM_UPDATEUISTATE / UISF_HIDEFOCUS: Windows hides focus rectangles until the keyboard is used in a window. A
/// window starts with them hidden unless it was opened from the keyboard (UIS_INITIALIZE follows the last input);
/// Tab, the arrow keys or Alt show them (UIS_CLEAR) for the rest of the window's life.
@MainActor
enum KeyboardCues {
    private static let shown = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()
    private static var lastInputWasKeyboard = false
    private static var monitor: Any?

    /// Whether `w` draws focus rectangles.
    static func visible(in w: NSWindow?) -> Bool {
        install()
        guard let w else { return false }
        if let v = shown.object(forKey: w) { return v.boolValue }
        shown.setObject(NSNumber(value: lastInputWasKeyboard), forKey: w)
        return lastInputWasKeyboard
    }

    /// Tab or an arrow key handled by the dialog manager (DialogKeys eats them before the monitor below sees them).
    static func keyboardUsed(in w: NSWindow?) {
        install()
        lastInputWasKeyboard = true
        show(in: w)
    }

    private static func show(in w: NSWindow?) {
        guard let w, shown.object(forKey: w)?.boolValue != true else { return }
        shown.setObject(NSNumber(value: true), forKey: w)
        func redraw(_ v: NSView) { v.needsDisplay = true; v.subviews.forEach(redraw) }
        w.contentView.map(redraw)
    }

    private static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { e in
            MainActor.assumeIsolated { note(e) }
            return e
        }
    }

    private static func note(_ e: NSEvent) {
        switch e.type {
        case .keyDown:
            lastInputWasKeyboard = true
            // IsDialogMessage: Tab and the arrow keys clear UISF_HIDEFOCUS
            if [48, 123, 124, 125, 126].contains(Int(e.keyCode)) { show(in: e.window ?? NSApp.keyWindow) }
        case .flagsChanged:
            // Alt down (WM_SYSKEYDOWN VK_MENU)
            if (e.keyCode == 58 || e.keyCode == 61) && e.modifierFlags.contains(.option) {
                lastInputWasKeyboard = true
                show(in: e.window ?? NSApp.keyWindow)
            }
        default:
            lastInputWasKeyboard = false
        }
    }
}

class FlippedView: NSView {
    override var isFlipped: Bool { true }
    var role: Theme.Role? { didSet { needsDisplay = true } }
    var onDraw: ((NSRect) -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        if let r = role { Theme.color(r).setFill(); bounds.fill() }
        onDraw?(dirtyRect)
    }
}

/// Static text (LTEXT, SS_LEFT: DT_WORDBREAK from the top-left of its rectangle).
final class WinLabel: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var stringValue: String { get { text } set { text = newValue } }
    var winFont: WinFont?
    /// Paint the text extent with this role (opaque section headers over the separator line).
    var fillRole: Theme.Role?
    var singleLine = false
    var pathEllipsis = false
    var rtl = false
    convenience init(_ s: String = "", font: WinFont? = nil) {
        self.init(frame: .zero)
        text = s; winFont = font
    }
    // Every initialiser (WinLabel() is NSView's init()) ends here: a static text for VoiceOver
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func accessibilityValue() -> Any? { WinFontMetrics.stripPrefix(text).trimmingCharacters(in: .whitespaces) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    // ShowWindow(SW_HIDE) of a focused static (the image option row) leaves the focus to the dialog
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    var font: WinFont { winFont ?? Win.dialogFont }
    override func draw(_ dirtyRect: NSRect) {
        let c = Win.text
        var s = WinFontMetrics.stripPrefix(text)
        if let r = fillRole {
            Theme.color(r).setFill()
            let w = min(Win.width(s, font), bounds.width)
            NSRect(x: rtl ? bounds.width - w : 0, y: 0, width: w, height: bounds.height).fill()
        }
        // RTL reading order puts trailing blanks at the visual left end (bidi rule L1): right-align the rest
        if rtl { while s.last == " " { s.removeLast() } }
        if pathEllipsis {
            let e = WinText.ellipsize(s, font, width: bounds.width, path: true)
            WinText.drawLine(e, font, in: bounds, align: rtl ? .right : .left, color: c, noPrefix: true)
        } else if singleLine {
            WinText.drawLine(s, font, in: bounds, align: rtl ? .right : .left, color: c, noPrefix: true)
        } else {
            WinText.drawWrapped(text, font, in: bounds, rtl: rtl, color: c)
        }
    }
}

/// Push button (BS_PUSHBUTTON / DEFPUSHBUTTON), Windows 10 style; DarkMode_Explorer colours in dark mode.
final class WinButton: NSButton {
    var isDefault = false { didSet { needsDisplay = true } }
    override var isEnabled: Bool { willSet { if !newValue { dropDialogFocus() } } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    /// BS_SPLITBUTTON: a drop-down part on the right; a click there calls `onDropdown` (BCN_DROPDOWN)
    var split = false { didSet { needsDisplay = true } }
    var onDropdown: (() -> Void)?
    /// Width of the drop-down part of a split button
    static let splitWidth: CGFloat = 17
    private var hover = false, pressed = false
    convenience init(_ title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title; self.target = target; self.action = action
        isBordered = false; focusRingType = .none
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override var isFlipped: Bool { true }
    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    override func mouseDown(with e: NSEvent) {
        // WM_LBUTTONDOWN: a button takes the focus when clicked
        if isEnabled && window?.firstResponder !== self { window?.makeFirstResponder(self) }
        if split && isEnabled && convert(e.locationInWindow, from: nil).x >= bounds.width - Self.splitWidth {
            onDropdown?()
            return
        }
        pressed = true; needsDisplay = true; super.mouseDown(with: e); pressed = false; needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg: Int, border: Int
        if Theme.dark {
            if !isEnabled { bg = 0x333333; border = 0x646464 }
            else if pressed { bg = 0x666666; border = 0x9B9B9B }
            else if hover { bg = 0x454545; border = 0x9B9B9B }
            else { bg = 0x333333; border = isDefault ? 0x0078D7 : 0x9B9B9B }
        } else {
            if !isEnabled { bg = 0xCCCCCC; border = 0xBFBFBF }
            else if pressed { bg = 0xCCE4F7; border = 0x005499 }
            else if hover { bg = 0xE5F1FB; border = 0x0078D7 }
            else { bg = 0xE1E1E1; border = isDefault ? 0x0078D7 : 0xADADAD }
        }
        Win.rgb(bg).setFill(); r.fill()
        Win.rgb(border).setStroke()
        let p = NSBezierPath(rect: r); p.lineWidth = 1; p.stroke()
        if isDefault && isEnabled && !hover && !pressed {
            let q = NSBezierPath(rect: r.insetBy(dx: 1, dy: 1)); q.lineWidth = 1; q.stroke()
        }
        let color = isEnabled ? Win.text : (Theme.dark ? Win.rgb(0x808080) : Win.rgb(0x838383))
        var content = bounds.insetBy(dx: 3, dy: 3)
        if split {
            // The drop-down part: a separator and a down arrow, the text centred in what remains
            let sx = bounds.width - Self.splitWidth
            content.size.width -= Self.splitWidth - 3
            Win.rgb(Theme.dark ? 0x9B9B9B : 0xADADAD).setFill()
            NSRect(x: sx, y: 4, width: 1, height: bounds.height - 8).fill()
            let ax = sx + Self.splitWidth / 2, ay = floor(bounds.height / 2)
            let a = NSBezierPath()
            a.move(to: NSPoint(x: ax - 3.5, y: ay - 1.5)); a.line(to: NSPoint(x: ax, y: ay + 2)); a.line(to: NSPoint(x: ax + 3.5, y: ay - 1.5))
            a.lineWidth = 1
            color.setStroke(); a.stroke()
        }
        // DT_CENTER | DT_VCENTER | DT_SINGLELINE in the content rectangle (3 px theme margins)
        WinText.drawLine(title, Win.dialogFont, in: content, align: .center, vcenter: true, color: color)
        if window?.firstResponder === self && isEnabled && KeyboardCues.visible(in: window) {
            Win.text.setStroke()
            var fr = bounds.insetBy(dx: 3.5, dy: 3.5)
            if split { fr.size.width -= Self.splitWidth - 2 }
            let f = NSBezierPath(rect: fr); f.setLineDash([1, 1], count: 2, phase: 0); f.stroke()
        }
    }
    // Windows draws its own focus indicator (or none): never the macOS focus ring
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override var acceptsFirstResponder: Bool { isEnabled }
    // The dialog's tab order is DialogKeys'; AppKit would only tab here with Full Keyboard Access on
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " { performClick(nil) } else { super.keyDown(with: e) }
    }
}

/// Check box (BS_AUTOCHECKBOX) or radio button (BS_AUTORADIOBUTTON), Windows 10 style; mirrored in RTL. In dark mode
/// Windows 10 keeps the light glyph and only recolours the text (darkmode.c RenderButton).
final class WinCheckBox: NSButton {
    var rtl = false
    override var isEnabled: Bool { willSet { if !newValue { dropDialogFocus() } } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    var radio = false
    convenience init(_ title: String, target: AnyObject?, action: Selector?, radio: Bool = false) {
        self.init(frame: .zero)
        setButtonType(radio ? .radio : .switch)
        self.radio = radio
        self.title = title; self.target = target; self.action = action
        isBordered = false; focusRingType = .none
    }
    override var isFlipped: Bool { true }
    override func mouseDown(with e: NSEvent) {
        // WM_LBUTTONDOWN: a button takes the focus when clicked
        if isEnabled && window?.firstResponder !== self { window?.makeFirstResponder(self) }
        super.mouseDown(with: e)
    }
    override func draw(_ dirtyRect: NSRect) {
        let box: CGFloat = 13
        let f = Win.dialogFont
        let m = WinFontMetrics.of(f)
        let y = floor((bounds.height - box) / 2)
        let bx = rtl ? bounds.width - box : 0
        let br = NSRect(x: bx + 0.5, y: y + 0.5, width: box - 1, height: box - 1)
        let ink = isEnabled ? Win.rgb(0x333333) : Win.rgb(0xCCCCCC)
        if radio {
            let c = NSRect(x: bx, y: y, width: box, height: box).insetBy(dx: 0.5, dy: 0.5)
            NSColor.white.setFill(); NSBezierPath(ovalIn: c).fill()
            ink.setStroke(); NSBezierPath(ovalIn: c).stroke()
            if state == .on { ink.setFill(); NSBezierPath(ovalIn: c.insetBy(dx: 3, dy: 3)).fill() }
        } else {
            NSColor.white.setFill(); br.fill()
            ink.setStroke(); NSBezierPath(rect: br).stroke()
            if state == .on {
                let p = NSBezierPath()
                p.move(to: NSPoint(x: bx + 3, y: y + 6.5)); p.line(to: NSPoint(x: bx + 5.5, y: y + 9)); p.line(to: NSPoint(x: bx + 10, y: y + 3.5))
                p.lineWidth = 1.6
                ink.setStroke(); p.stroke()
            }
        }
        // rcText.left = box right + 3 (RenderButton); DT_VCENTER | DT_SINGLELINE
        let s = WinFontMetrics.stripPrefix(title)
        let room = bounds.width - box - 3
        let tw = WinText.renderedWidth(s, f, available: room)
        let tx = rtl ? bounds.width - box - 3 - tw : box + 3
        let top = floor((bounds.height - CGFloat(m.height)) / 2)
        WinText.draw(s, f, x: tx, top: top, color: isEnabled ? Win.text : Win.grayText, available: room)
        if window?.firstResponder === self && isEnabled && KeyboardCues.visible(in: window) {
            Win.text.setStroke()
            let r = NSBezierPath(rect: NSRect(x: tx - 1.5, y: top - 0.5, width: tw + 3, height: CGFloat(m.height) + 1))
            r.setLineDash([1, 1], count: 2, phase: 0); r.stroke()
        }
    }
    // Windows draws its own focus indicator (or none): never the macOS focus ring
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    /// BM_CLICK on VK_SPACE: toggles a check box, checks a radio button
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " && e.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if isEnabled { performClick(nil) }
        } else { super.keyDown(with: e) }
    }
}

/// Drop-down list (CBS_DROPDOWNLIST), Windows 10 style; DarkMode_CFD colours in dark mode. The items stay NSMenu items
/// (AXPopUpButton, its value, selectItem/indexOfSelectedItem), but the list opens as Windows shows it (WinDropList),
/// never as a macOS menu.
final class WinCombo: NSPopUpButton {
    var rtl = false
    /// CB_SETDROPPEDWIDTH: the minimum width of the open list (it is never narrower than the control).
    var droppedWidth: CGFloat = 0
    private var hover = false
    private(set) var dropList: WinDropList?
    var isDropped: Bool { dropList != nil }

    convenience init(target: AnyObject?, action: Selector?) {
        self.init(frame: .zero, pullsDown: false)
        cell = WinComboCell(textCell: "", pullsDown: false)
        self.target = target; self.action = action
        isBordered = false; focusRingType = .none
        (cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override var isFlipped: Bool { true }
    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    func set(_ c: Combo) {
        let texts = c.items.map(\.text)
        // Same items: an open list stays open (a re-render must not close it); anything else closes it
        if isDropped && (texts != itemTitles || !c.enabled) { closeDropList() }
        if texts != itemTitles {
            removeAllItems()
            for t in texts {
                let m = NSMenuItem(title: t, action: nil, keyEquivalent: "")
                m.attributedTitle = NSAttributedString(string: t, attributes: [.font: WinText.base(Win.dialogFont)])
                menu?.addItem(m)
            }
        }
        if c.selected >= 0 && c.selected < c.count { selectItem(at: c.selected) } else { select(nil) }
        isEnabled = c.enabled
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg: Int, border: Int, arrow: Int
        // While the list is open the control shows its pressed state (CBRO_PRESSED)
        let dropped = isDropped
        if Theme.dark {
            bg = !isEnabled ? 0x202020 : (hover || dropped ? 0x454545 : 0x383838)
            border = !isEnabled ? 0x646464 : (hover || dropped ? 0x9B9B9B : 0x646464)
            arrow = isEnabled ? 0xE0E0E0 : 0x808080
        } else {
            bg = !isEnabled ? 0xCCCCCC : (dropped ? 0xCCE4F7 : (hover ? 0xE5F1FB : 0xE5E5E5))
            border = !isEnabled ? 0xBFBFBF : (dropped ? 0x005499 : (hover ? 0x0078D7 : 0xADADAD))
            arrow = isEnabled ? 0x606060 : 0xA0A0A0
        }
        Win.rgb(bg).setFill(); r.fill()
        Win.rgb(border).setStroke(); NSBezierPath(rect: r).stroke()
        let ddw = RufusDialogLayout.cxVScroll
        let ax = rtl ? 1 + ddw / 2 : bounds.width - 1 - ddw / 2
        let ay = bounds.height / 2
        let a = NSBezierPath()
        a.move(to: NSPoint(x: ax - 4, y: ay - 2)); a.line(to: NSPoint(x: ax, y: ay + 2)); a.line(to: NSPoint(x: ax + 4, y: ay - 2))
        a.lineWidth = 1
        Win.rgb(arrow).setStroke(); a.stroke()
        let t = titleOfSelectedItem ?? ""
        // CBPaintText: the focus highlight only while the list is closed
        let focused = window?.firstResponder === self && isEnabled && !dropped
        // Selection field: 3 px from the edges, up to the drop-down button
        let textRect = NSRect(x: rtl ? 1 + ddw : 3, y: 3, width: bounds.width - ddw - 4, height: bounds.height - 6)
        if focused { Win.rgb(0x0078D7).setFill(); textRect.fill() }
        let color: NSColor = !isEnabled ? Win.grayText : (focused ? .white : Win.text)
        WinText.drawLine(t, Win.dialogFont, in: textRect.insetBy(dx: 1, dy: 0), align: rtl ? .right : .left, vcenter: true,
                         color: color, noPrefix: true)
    }
    // The focus is the selection fill drawn above, never the macOS focus ring
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool {
        // WM_KILLFOCUS rolls the list up without a change
        closeDropList()
        needsDisplay = true
        return super.resignFirstResponder()
    }
    override var isEnabled: Bool {
        willSet { if !newValue { dropDialogFocus() } }
        didSet { if !isEnabled { closeDropList() } }
    }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    override func viewDidHide() { closeDropList(); super.viewDidHide() }
    override func viewWillMove(toWindow w: NSWindow?) { if w == nil { closeDropList() }; super.viewWillMove(toWindow: w) }

    // MARK: The list

    /// CBDropDown. Disabled combos never open.
    func openDropList() {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, dropList == nil, let d = WinDropList(combo: self) else { return }
        dropList = d
        needsDisplay = true
        d.show()
    }

    func closeDropList() { dropList?.close() }

    /// COMBO_FlipListbox
    func toggleDropList() { if isDropped { closeDropList() } else { openDropList() } }

    func dropListClosed(_ d: WinDropList) {
        guard dropList === d else { return }
        dropList = nil
        needsDisplay = true
    }

    /// An item picked in the open list: selected, then the action, as NSPopUpButton sends it (also for the item that
    /// was already selected, like CBN_SELCHANGE after a click in the list).
    func dropListCommitted(_ index: Int) {
        guard index >= 0 && index < numberOfItems else { return }
        selectItem(at: index)
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .valueChanged)
        sendAction(action, to: target)
    }

    /// Keyboard selection in the open list: selected and notified at once, only when it changes; the list stays open.
    func dropListSelected(_ index: Int) {
        guard index != indexOfSelectedItem else { return }
        dropListCommitted(index)
    }

    /// Keyboard selection on the closed control: selected and notified at once, only when it changes.
    private func select(keyboard index: Int) {
        guard index >= 0, index != indexOfSelectedItem else { return }
        dropListCommitted(index)
    }

    /// COMBO_LButtonDown: a press opens the list and tracks the mouse, so that press, drag and release on an item
    /// selects it; a release elsewhere leaves it open. A press while it is open closes it without a change.
    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        if isDropped { closeDropList(); return }
        openDropList()
        guard let d = dropList else { return }
        while let w = window, let ev = w.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let p = w.convertPoint(toScreen: ev.locationInWindow)
            if ev.type == .leftMouseDragged { d.track(screenPoint: p); continue }
            if d.isOpen { d.release(screenPoint: p) }
            break
        }
    }

    /// The closed control's keys (the hidden list box gets them): arrows, Page Up/Down, Home/End and the first
    /// letter change the selection; F4 and Alt+Up/Down open the list. Keys while the list is open go to WinDropList.
    override func keyDown(with e: NSEvent) {
        guard isEnabled else { return super.keyDown(with: e) }
        let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = Int(e.keyCode)
        if key == 118 || (mods == .option && (key == 125 || key == 126)) { toggleDropList(); return }
        guard mods.isEmpty || mods == .shift else { return super.keyDown(with: e) }
        let count = numberOfItems, page = min(count, DropList.minVisible)
        let cur = indexOfSelectedItem
        switch key {
        case 126, 123: select(keyboard: DropList.move(.up, from: cur, count: count, page: page))
        case 125, 124: select(keyboard: DropList.move(.down, from: cur, count: count, page: page))
        case 116: select(keyboard: DropList.move(.pageUp, from: cur, count: count, page: page))
        case 121: select(keyboard: DropList.move(.pageDown, from: cur, count: count, page: page))
        case 115: select(keyboard: DropList.move(.home, from: cur, count: count, page: page))
        case 119: select(keyboard: DropList.move(.end, from: cur, count: count, page: page))
        case 48, 36, 76, 53: super.keyDown(with: e)                          // Tab, Return, Esc: the dialog's
        default:
            guard let ch = e.characters?.first, ch.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0xF700 }) else { return }
            if let i = DropList.typeAhead(ch, items: itemTitles, from: cur) { select(keyboard: i) }
        }
    }

    // NSPopUpButton would pop up its NSMenu for these
    override func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        toggleDropList()
    }

    /// COMBO_WM_MOUSEWHEEL: the wheel over the closed control is VK_UP / VK_DOWN, one item per notch, whether it
    /// has the focus or not (Windows sends the wheel to the window under the pointer), and the focus stays where it is.
    private var wheel = DropList.Wheel()
    override func scrollWheel(with e: NSEvent) {
        guard isEnabled, !isDropped else { return super.scrollWheel(with: e) }
        let count = numberOfItems, page = min(count, DropList.minVisible)
        let n = wheel.steps(e)
        for _ in 0..<abs(n) {
            select(keyboard: DropList.move(n > 0 ? .up : .down, from: indexOfSelectedItem, count: count, page: page))
        }
    }
}

/// AppKit's scroll event as DropList.Wheel takes it
extension DropList.Wheel {
    mutating func steps(_ e: NSEvent) -> Int {
        steps(deltaY: e.scrollingDeltaY, precise: e.hasPreciseScrollingDeltas,
              began: e.phase == .began || e.phase == .mayBegin, momentum: !e.momentumPhase.isEmpty)
    }
}

/// The accessibility element of a WinCombo is its cell (AXPopUpButton), as for every NSPopUpButton: pressing it
/// opens the Windows drop-down list instead of the cell's NSMenu, and the open list is its child.
final class WinComboCell: NSPopUpButtonCell {
    private var combo: WinCombo? { controlView as? WinCombo }
    override func accessibilityPerformPress() -> Bool {
        guard let c = combo, c.isEnabled else { return false }
        c.performClick(nil); return true
    }
    override func accessibilityPerformShowMenu() -> Bool { accessibilityPerformPress() }
    override func accessibilityChildren() -> [Any]? { combo?.dropList.map { [$0.list] } ?? [] }
}

/// Edit control (EDITTEXT): white (dark: control colour) with a 1 px border.
final class WinEdit: NSTextField, ThemeAware {
    var readOnly = false { didSet { themeChanged() } }
    private var hover = false
    convenience init(_ s: String = "", font: WinFont? = nil) {
        self.init(string: s)
        self.font = WinText.base(font ?? Win.dialogFont)
        isBezeled = false; isBordered = false; drawsBackground = true
        focusRingType = .none
        cell?.usesSingleLineMode = true
        cell?.isScrollable = true
        wantsLayer = true
        layer?.borderWidth = 1
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        themeChanged()
    }
    override var isEnabled: Bool { willSet { if !newValue { dropDialogFocus() } } didSet { themeChanged() } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    /// Being edited: the field editor stands in for it as first responder.
    private var focused: Bool { currentEditor() != nil && window?.firstResponder === currentEditor() }
    override func mouseEntered(with e: NSEvent) { hover = true; themeChanged() }
    override func mouseExited(with e: NSEvent) { hover = false; themeChanged() }
    override func becomeFirstResponder() -> Bool {
        let r = super.becomeFirstResponder()
        DispatchQueue.main.async { [weak self] in self?.themeChanged() }
        return r
    }
    override func textDidEndEditing(_ n: Notification) { super.textDidEndEditing(n); themeChanged() }
    func themeChanged() {
        // Read-only and disabled edits get WM_CTLCOLORSTATIC: the dialog background (darkmode.c OnCtlColorStatic)
        backgroundColor = readOnly || !isEnabled ? Win.face : Theme.color(.control)
        textColor = isEnabled ? Win.text : Win.grayText
        // The themed edit border: focused 0x0078D7, hot 0x171717, normal 0x7A7A7A, disabled 0xCCCCCC; in dark mode
        // the control edge, the hot edge when hot or focused (DarkMode_CFD)
        let border: Int
        if !isEnabled { border = Theme.dark ? 0x646464 : 0xCCCCCC }
        else if readOnly { border = Theme.dark ? 0x646464 : 0x7A7A7A }
        else if focused { border = Theme.dark ? 0x9B9B9B : 0x0078D7 }
        else if hover { border = Theme.dark ? 0x9B9B9B : 0x171717 }
        else { border = Theme.dark ? 0x646464 : 0x7A7A7A }
        layer?.borderColor = Win.rgb(border).cgColor
    }
}

/// msctls_trackbar32 with TBS_BOTH | TBS_NOTICKS (the persistence slider). Geometry as comctl32 computes it for a
/// control without TBS_FIXEDLENGTH; the visual style colours, with darkmode.c DarkTrackBarNotifyCustomDraw in dark mode
/// (the channel and the pressed thumb; the rest keeps the light theme, as the control gets no dark theme).
final class WinTrackbar: NSControl {
    var minValue: Int64 = 0 { didSet { needsDisplay = true } }
    var maxValue: Int64 = 0 { didSet { needsDisplay = true } }
    var pos: Int64 = 0 { didSet { needsDisplay = true } }
    /// WM_HSCROLL: the user moved the thumb.
    var onScroll: ((Int64) -> Void)?
    private var hover = false, pressed = false
    private var dragOffset: CGFloat = 0

    convenience init() {
        self.init(frame: .zero)
        focusRingType = .none
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    // Windows draws its own focus indicator (or none): never the macOS focus ring
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override var isFlipped: Bool { true }
    override var isEnabled: Bool { willSet { if !newValue { dropDialogFocus() } } didSet { needsDisplay = true } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    // Thumb length from the client height, channel inset by a quarter of it (+3), 4 px channel.
    private var thumbLen: CGFloat { max(bounds.height - 2, 5) }
    private var thumbWidth: CGFloat { CGFloat(Int(thumbLen) / 2 | 1) }
    private var channel: NSRect {
        let edge = floor(thumbLen / 4) + 3
        return NSRect(x: edge, y: floor((bounds.height - 4) / 2), width: max(bounds.width - 2 * edge, 1), height: 4)
    }
    private func center(of p: Int64) -> CGFloat {
        let c = channel, range = maxValue - minValue
        guard range > 0 else { return c.minX }
        return c.minX + floor(c.width * CGFloat(p - minValue) / CGFloat(range))
    }
    private var thumb: NSRect {
        let cx = center(of: pos)
        return NSRect(x: cx - floor(thumbWidth / 2), y: floor((bounds.height - thumbLen) / 2), width: thumbWidth, height: thumbLen)
    }
    private func value(at x: CGFloat) -> Int64 {
        let c = channel, range = maxValue - minValue
        guard range > 0 else { return minValue }
        let v = minValue + Int64(((x - c.minX) / c.width * CGFloat(range)).rounded())
        return Swift.min(Swift.max(v, minValue), maxValue)
    }
    private func move(to v: Int64) {
        let n = Swift.min(Swift.max(v, minValue), maxValue)
        guard n != pos else { return }
        pos = n
        onScroll?(n)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    // msctls_trackbar32 is a slider for VoiceOver: increment and decrement are TB_LINEDOWN / TB_LINEUP
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityValue() -> Any? { NSNumber(value: pos) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: minValue) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: maxValue) }
    override func accessibilityOrientation() -> NSAccessibilityOrientation { .horizontal }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityPerformIncrement() -> Bool { guard isEnabled else { return false }; move(to: pos + 1); return true }
    override func accessibilityPerformDecrement() -> Bool { guard isEnabled else { return false }; move(to: pos - 1); return true }
    private var pageSize: Int64 { Swift.max((maxValue - minValue) / 5, 1) }   // TBM_GETPAGESIZE default

    /// A point in the trackbar's own (unmirrored) geometry: a mirrored trackbar is drawn flipped, minimum on the right.
    private func logical(_ windowPoint: NSPoint) -> NSPoint {
        var p = convert(windowPoint, from: nil)
        if userInterfaceLayoutDirection == .rightToLeft { p.x = bounds.width - p.x }
        return p
    }

    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        let p = logical(e.locationInWindow)
        if thumb.insetBy(dx: -1, dy: -1).contains(p) {
            pressed = true; needsDisplay = true
            dragOffset = p.x - center(of: pos)
        } else {
            // A click on the channel pages towards it
            move(to: pos + (p.x < thumb.minX ? -pageSize : pageSize))
        }
    }
    override func mouseDragged(with e: NSEvent) {
        guard pressed else { return }
        move(to: value(at: logical(e.locationInWindow).x - dragOffset))
    }
    override func mouseUp(with e: NSEvent) { pressed = false; needsDisplay = true }
    override func keyDown(with e: NSEvent) {
        guard isEnabled else { return super.keyDown(with: e) }
        let rtlFlip: Int64 = userInterfaceLayoutDirection == .rightToLeft ? -1 : 1
        switch Int(e.keyCode) {
        case 123: move(to: pos - rtlFlip)                       // VK_LEFT
        case 124: move(to: pos + rtlFlip)                       // VK_RIGHT
        case 125: move(to: pos + 1)                             // VK_DOWN (TB_LINEDOWN)
        case 126: move(to: pos - 1)                             // VK_UP (TB_LINEUP)
        case 116: move(to: pos - pageSize)                      // VK_PRIOR
        case 121: move(to: pos + pageSize)                      // VK_NEXT
        case 115: move(to: minValue)                            // VK_HOME
        case 119: move(to: maxValue)                            // VK_END
        default: super.keyDown(with: e)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // A mirrored (WS_EX_LAYOUTRTL) trackbar has its minimum on the right
        if userInterfaceLayoutDirection == .rightToLeft {
            let t = NSAffineTransform(); t.translateX(by: bounds.width, yBy: 0); t.scaleX(by: -1, yBy: 1); t.concat()
        }
        let c = channel
        if Theme.dark {
            if isEnabled { Win.rgb(0x383838).setFill(); c.fill() } else {
                Win.face.setFill(); c.fill()
                Win.edge.setStroke(); NSBezierPath(rect: c.insetBy(dx: 0.5, dy: 0.5)).stroke()
            }
        } else {
            Win.rgb(0xE7EAEA).setFill(); c.fill()
            Win.rgb(0xD6D6D6).setStroke(); NSBezierPath(rect: c.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        let th = thumb
        let fill: Int
        if !isEnabled { fill = 0xCCCCCC }
        else if pressed { fill = Theme.dark ? 0x383838 : 0xCCCCCC }
        else if hover && th.contains(logical(window?.mouseLocationOutsideOfEventStream ?? .zero)) { fill = 0x171717 }
        else { fill = 0x007AD9 }
        Win.rgb(fill).setFill(); th.fill()
        if window?.firstResponder === self && isEnabled && KeyboardCues.visible(in: window) {
            // The keyboard focus rectangle (DrawFocusRect)
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            let p = NSBezierPath(rect: r); p.setLineDash([1, 1], count: 2, phase: 0); p.lineWidth = 1
            Win.text.setStroke(); p.stroke()
        }
    }
    override func mouseMoved(with e: NSEvent) { needsDisplay = true }
}

/// Flat toolbar button with an icon (TBSTYLE_FLAT), optionally with text (TBSTYLE_LIST | BTNS_SHOWTEXT).
final class ToolbarButton: NSButton {
    var image16: NSImage? { didSet { tintedImage = nil; needsDisplay = true } }
    private var tintedImage: NSImage?
    private var tintedFor: NSColor?
    var text = "" { didSet { needsDisplay = true; setAccessibilityTitle(text) } }
    var drawChevron: Bool? = nil {                                     // true = up (expanded), false = down
        didSet { needsDisplay = true; NSAccessibility.post(element: self, notification: .valueChanged) }
    }
    // The advanced toggles (a chevron) are disclosure triangles for VoiceOver, expanded or not
    override func accessibilityRole() -> NSAccessibility.Role? { drawChevron != nil ? .disclosureTriangle : .button }
    override func accessibilityValue() -> Any? { drawChevron.map { NSNumber(value: $0 ? 1 : 0) } }
    var rtl = false
    /// A button of a multi-button toolbar: the toolbar window keeps the focus on its hot button, enabled or not
    var focusableWhenDisabled = false
    /// TB_ENABLEBUTTON leaves the focus in the toolbar (DialogKeys moves the highlight to the next enabled button);
    /// EnableWindow of a one-button toolbar drops it
    private var holdFocus = false
    override var isEnabled: Bool {
        willSet {
            guard !newValue else { return }
            if focusableWhenDisabled { holdFocus = window?.firstResponder === self } else { dropDialogFocus() }
        }
        didSet {
            let held = holdFocus
            holdFocus = false
            // The hot button of the focused toolbar was disabled: the next enabled one becomes hot
            if held && !isEnabled { DialogKeys.of(window)?.toolbarButtonDisabled(self) }
        }
    }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    private var hover = false, pressed = false
    convenience init(icon: NSImage?, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        image16 = icon; self.target = target; self.action = action
        isBordered = false; title = ""; focusRingType = .none
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    // Windows draws its own focus indicator (or none): never the macOS focus ring
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override var isFlipped: Bool { true }
    // The toolbar has the focus: its hot button is drawn hot (TOOLBAR_SetFocus / TOOLBAR_SetHotItemEx), never with
    // the macOS focus ring; a disabled button cannot be hot
    override var acceptsFirstResponder: Bool { isEnabled || focusableWhenDisabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return holdFocus ? false : super.resignFirstResponder() }
    private var keyboardHot: Bool { window?.firstResponder === self }
    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    override func mouseDown(with e: NSEvent) { pressed = true; needsDisplay = true; super.mouseDown(with: e); pressed = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hover || pressed || keyboardHot) {
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            if Theme.dark {
                // DarkToolBarNotifyCustomDraw: hot = hot edge + hot background (square corners on Windows 10)
                Win.hotBackground.setFill(); r.fill()
                Win.hotEdge.setStroke(); NSBezierPath(rect: r).stroke()
            } else {
                Win.rgb(pressed ? 0xCCE8FF : 0xE5F3FF).setFill(); r.fill()
                Win.rgb(pressed ? 0x99D1FF : 0xCCE8FF).setStroke(); NSBezierPath(rect: r).stroke()
            }
        }
        let iconX: CGFloat = text.isEmpty ? floor((bounds.width - 16) / 2) : (rtl ? bounds.width - 4 - 16 : 4)
        let iconRect = NSRect(x: iconX, y: floor((bounds.height - 16) / 2), width: 16, height: 16)
        if let up = drawChevron {
            Self.chevron(in: iconRect, up: up, enabled: isEnabled)
        } else if let img = image16 {
            var i = img
            if Theme.dark {
                if tintedImage == nil || tintedFor != Theme.accentColor { tintedImage = Res.tinted(img, Theme.accentColor); tintedFor = Theme.accentColor }
                i = tintedImage!
            }
            i.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.35, respectFlipped: true, hints: nil)
        }
        if !text.isEmpty {
            let f = Win.dialogFont
            let m = WinFontMetrics.of(f)
            let room = rtl ? iconRect.minX - 6 : bounds.width - iconRect.maxX - 6
            let w = WinText.renderedWidth(text, f, available: room)
            let tx = rtl ? iconRect.minX - 6 - w : iconRect.maxX + 6
            WinText.draw(text, f, x: tx, top: floor((bounds.height - CGFloat(m.height)) / 2), color: isEnabled ? Win.text : Win.grayText,
                         available: room)
        }
    }
    /// ComDlg32 577/578 (dark: 579/580) look-alike: a chevron in a circle.
    static func chevron(in r: NSRect, up: Bool, enabled: Bool) {
        let c = r.insetBy(dx: 0.5, dy: 0.5)
        let fill: Int, ring: Int, ink: Int
        if Theme.dark {
            fill = enabled ? 0x2B2B2B : 0x202020; ring = enabled ? 0x9B9B9B : 0x646464; ink = enabled ? 0xE0E0E0 : 0x808080
        } else {
            fill = enabled ? 0xFFFFFF : 0xF0F0F0; ring = enabled ? 0xA0A0A0 : 0xCCCCCC; ink = enabled ? 0x404040 : 0xA0A0A0
        }
        Win.rgb(fill).setFill()
        let circle = NSBezierPath(ovalIn: c); circle.fill()
        Win.rgb(ring).setStroke(); circle.lineWidth = 1; circle.stroke()
        let p = NSBezierPath()
        let mx = r.midX, my = r.midY
        if up {
            p.move(to: NSPoint(x: mx - 3.5, y: my + 1.5)); p.line(to: NSPoint(x: mx, y: my - 2)); p.line(to: NSPoint(x: mx + 3.5, y: my + 1.5))
        } else {
            p.move(to: NSPoint(x: mx - 3.5, y: my - 1.5)); p.line(to: NSPoint(x: mx, y: my + 2)); p.line(to: NSPoint(x: mx + 3.5, y: my - 1.5))
        }
        p.lineWidth = 1.5
        Win.rgb(ink).setStroke(); p.stroke()
    }
}

/// The custom-painted progress bar (ProgressCallback, ui.c:893-1039).
final class RufusProgressBar: NSView {
    enum State { case normal, paused, error }
    var maximum: Double = Double(maxProgress)
    var value: Double = 0 { didSet { needsDisplay = true } }
    var state: State = .normal { didSet { needsDisplay = true } }
    var text = "" { didSet { needsDisplay = true } }
    private(set) var marquee = false
    // A progress indicator for VoiceOver, with the text drawn on it as its description
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .progressIndicator }
    override func accessibilityValue() -> Any? { NSNumber(value: marquee ? 0 : value) }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: maximum) }
    override func accessibilityValueDescription() -> String? { text.isEmpty ? nil : text }
    override func accessibilityLabel() -> String? { text.isEmpty ? nil : text }
    private var marqueePos: Double = 0
    private var timer: Timer?
    override var isFlipped: Bool { true }

    func setMarquee(_ on: Bool) {
        marquee = on
        timer?.invalidate(); timer = nil
        if on {
            state = .normal
            marqueePos = 0
            // 1 % of the range every 10 ms
            timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let s = self else { return }
                    s.marqueePos += s.maximum / 100
                    if s.marqueePos > s.maximum { s.marqueePos = 0 }
                    s.needsDisplay = true
                }
            }
            RunLoop.main.add(timer!, forMode: .common)   // also during modal dialogs, like SetTimer
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        // ui.c:967-970
        let background = Theme.dark ? Win.rgb(0x383838) : Win.rgb(0xE6E6E6)
        let textColor: NSColor = Theme.dark ? .white : .black
        let invertedText: NSColor = Theme.dark ? .black : .white
        let border = Theme.dark ? Win.edge : Win.rgb(0xBCBCBC)
        background.setFill(); b.fill()
        border.setStroke(); NSBezierPath(rect: b.insetBy(dx: 0.5, dy: 0.5)).stroke()
        let inner = b.insetBy(dx: 1, dy: 1)
        let fill: NSColor = state == .error ? Win.rgb(0xDA2626) : (state == .paused ? Win.rgb(0xDACB26) : Win.rgb(0x06B025))
        fill.setFill()
        var filled: [NSRect] = []
        if marquee {
            let w = inner.width
            let x = inner.minX + CGFloat(marqueePos / maximum) * w
            let bw = w / 5
            let r1 = NSRect(x: x, y: inner.minY, width: min(bw, inner.maxX - x), height: inner.height)
            filled.append(r1)
            if x + bw > inner.maxX { filled.append(NSRect(x: inner.minX, y: inner.minY, width: x + bw - inner.maxX, height: inner.height)) }
        } else {
            let w = floor(inner.width * CGFloat(min(max(value / maximum, 0), 1)))
            filled.append(NSRect(x: inner.minX, y: inner.minY, width: w, height: inner.height))
        }
        if userInterfaceLayoutDirection == .rightToLeft {
            filled = filled.map { NSRect(x: b.width - $0.maxX, y: $0.minY, width: $0.width, height: $0.height) }
        }
        filled.forEach { $0.fill() }
        guard !text.isEmpty else { return }
        // hInfoFont = Segoe UI 9 pt; text centred on the inner rectangle, clipped per segment
        let m = WinFontMetrics.segoeUI9
        let tw = min(WinText.renderedWidth(text, .segoeUI9, available: inner.width), inner.width)
        let x = inner.minX + floor((inner.width - tw) / 2)
        let top = inner.minY + floor((inner.height - CGFloat(m.height)) / 2)
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(rect: b)
        filled.forEach { clip.append(NSBezierPath(rect: $0)) }
        clip.windingRule = .evenOdd
        clip.addClip()
        WinText.draw(text, .segoeUI9, x: x, top: top, color: textColor, available: inner.width)
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        let c2 = NSBezierPath(); filled.forEach { c2.append(NSBezierPath(rect: $0)) }
        c2.addClip()
        WinText.draw(text, .segoeUI9, x: x, top: top, color: invertedText, available: inner.width)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// The two-part status bar (STATUSCLASSNAME, owner-drawn; timer part 58 px).
final class RufusStatusBar: NSView {
    // SBARS_TOOLTIPS: the status bar's own tip, under the pointer, one line per '\n'
    var text = "" { didSet { needsDisplay = true; WinToolTip.set(self, text, placement: .cursor, maxWidth: nil) } }
    var timer = "00:00:00" { didSet { needsDisplay = true } }
    var rtl = false
    static let timerWidth: CGFloat = 58
    // The status text and the timer as static text for VoiceOver
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text.isEmpty ? timer : "\(text), \(timer)" }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        Win.face.setFill(); bounds.fill()
        // darkmode.c PaintStatusBar: top edge and part divider with the edge pen
        (Theme.dark ? Win.edge : Win.rgb(0xD7D7D7)).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        let split = rtl ? Self.timerWidth : bounds.width - Self.timerWidth
        NSRect(x: split - 1, y: 3, width: 1, height: bounds.height - 6).fill()
        let f = WinFont.segoeUI9
        let m = WinFontMetrics.of(f)
        let left = rtl ? NSRect(x: split + 4, y: 1, width: bounds.width - split - 8, height: bounds.height - 1)
                       : NSRect(x: 4, y: 1, width: split - 8, height: bounds.height - 1)
        // DT_END_ELLIPSIS | DT_PATH_ELLIPSIS
        let shown = WinText.ellipsize(text, f, width: left.width, path: true)
        let top = floor((bounds.height - CGFloat(m.height)) / 2) + 1
        WinText.drawLine(shown, f, in: NSRect(x: left.minX, y: top, width: left.width, height: CGFloat(m.height)),
                         align: rtl ? .right : .left, color: Win.text, noPrefix: true)
        let tw = WinText.renderedWidth(timer, f, available: Self.timerWidth - 7)
        let tx = rtl ? 4 : min(split + 4, bounds.width - tw - 3)
        WinText.draw(timer, f, x: tx, top: top, color: Win.shadow, available: Self.timerWidth - 7)
    }
}

/// The "?" CSM help static (SS_NOTIFY): toolbar-icon colour in light mode, the accent colour in dark mode
/// (hHyperlinkFont is never created, so it uses the dialog font).
final class HelpLabel: NSView, DialogFocusable {
    var rtl = false
    /// EnableWindow (EnableControls, rufus.c:898)
    var enabled = true { willSet { if !newValue { dropDialogFocus() } } didSet { needsDisplay = true } }
    var dialogEnabled: Bool { enabled }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    // A static text (ROLE_SYSTEM_STATICTEXT) for VoiceOver; its tool tip is the AX help (WinToolTip.set)
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { "?" }
    override func isAccessibilityEnabled() -> Bool { enabled }
    override func draw(_ dirtyRect: NSRect) {
        WinText.drawLine("?", Win.dialogFont, in: bounds, align: rtl ? .right : .left, color: enabled ? Win.iconColor : Win.grayText, noPrefix: true)
    }
}
