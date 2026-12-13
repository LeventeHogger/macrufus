import AppKit
import RufusCore

// net.c DownloadISOThread() / DownloadISO(), and Fido.ps1 (https://github.com/pbatard/Fido, GPLv3, by Pete Batard),
// the script it runs. MacRufus deviation: there is no PowerShell, so Fido is ported natively: its WPF window is
// FidoDialog and its web requests are FidoClient; the download URL comes back as the script's pipe message would.

extension AppController {
    /// DownloadISO(): IDC_SELECT in DOWNLOAD mode (EnableControls(FALSE, FALSE) first, rufus.c:2631-2633)
    func downloadISO() {
        busy = .download
        ui.enableControls(false, remove: false)
        ui.closeIsCancel = true
        render()
        Task { @MainActor in await self.downloadISOThread() }
    }

    /// Fido's $PlatformArch: the Mac's architecture. Debug builds: MACRUFUS_DEBUG_FIDO_ARCH=<arch> (e.g. x64)
    /// preselects another one.
    static var fidoPlatformArch: String {
        #if DEBUG
        if let a = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FIDO_ARCH"], !a.isEmpty { return a }
        #endif
        return platformArch
    }

    /// DownloadISOThread() (net.c:847-1035)
    func downloadISOThread() async {
        var dwExitCode = 99
        let data = await fidoScriptData()
        printInfo(loc.msg(148))
        let locData = [loc.locale.code] + RufusFido.locMessages.map { loc.msg($0) }
        let fido = await modal {
            FidoDialog(controller: self, data: data, locData: locData, appTitle: self.loc.msg(149),
                       platformArch: Self.fidoPlatformArch)
        }
        let url: String? = await modal { fido.runModal(parent: self.win.window); return fido.pipeMessage }
        dwExitCode = fido.exitCode
        uprintf("Exited download script with code: \(dwExitCode)")
        out: if dwExitCode == 0, let url, url.utf8.count > 4 {
            let name = Net.shortName(url)
            guard let path = await modal({ AppController.savePath(name, message: self.loc.msg(36)) }) else { break out }
            // Download the ISO and report errors if any
            progressInitMain()
            Self.downloadErrorStatus = 0
            startClock()
            if await downloadToFileOrBuffer(url, file: path, progress: .main).size == 0 {
                progressExitMain()
                if Self.downloadErrorStatus == RufusError.rufus(RufusError.cancelled) {
                    uprintf("Download cancelled by user")
                    _ = await modal { self.notify([.close, .iconInfo], self.loc.msg(211), self.loc.msg(41)) }
                    printInfo(loc.msg(211))
                } else {
                    let err = RufusError.isError(Self.downloadErrorStatus) ? loc.strError(Self.downloadErrorStatus) : "HTTP \(Self.downloadStatus)"
                    _ = await modal { self.notify([.close, .iconError], self.loc.msg(194, .s(name)), self.loc.msg(43, .s(err))) }
                    printInfo(loc.msg(212))
                }
            } else {
                // Download was successful => Select and scan the ISO (UM_SELECT_ISO, after UM_ENABLE_CONTROLS)
                enableControlsAfterDownload()
                selectProvidedImage(path)
                return
            }
        }
        enableControlsAfterDownload()
    }

    /// net.c:883-918: the session's Fido script (fido_script), downloaded from fido_url (Fido.ver) once, its `.sig`
    /// checked against Rufus' key and decompressed with Bled. MacRufus deviation: the script is not run (there is no
    /// PowerShell, and so no Authenticode check of it either): the port takes its data (FidoScript.parse()). On any
    /// failure Rufus gives up the download; MacRufus logs Rufus' line and uses the built-in Fido 1.72 data, which is
    /// not kept, so that the next download tries the script again.
    func fidoScriptData() async -> FidoScriptData {
        if let d = Self.fidoScript { return d }
        func fallback(_ why: String) -> FidoScriptData {
            uprintf("\(why): using the built-in data of Fido \(RufusFido.version)")
            Self.downloadErrorStatus = 0
            progressInitMain()
            return .builtIn
        }
        guard let url = Self.fidoURL else { return fallback("No download script URL") }
        let maxSize = Int64(FidoScript.maxScriptSize)
        let (n, compressed) = await downloadToFileOrBuffer(url, file: nil, progress: .main, maxBuffer: maxSize)
        if n == 0 || n > UInt64(maxSize) { return fallback("Could not download the download script") }
        let (_, sig) = await downloadToFileOrBuffer(url + ".sig", file: nil, progress: nil, maxBuffer: 4096)
        guard let script = FidoScript.unpack(compressed, signature: sig, log: { self.uprintf($0) }) else {
            return fallback("The download script cannot be used")
        }
        do {
            let d = try FidoScript.parse(script)
            uprintf("Using the data of Fido \(d.version) (\(d.windowsVersions.map(\.name).joined(separator: ", ")))")
            Self.fidoScript = d
            progressInitMain()
            return d
        } catch {
            return fallback("The download script cannot be used (\(error))")
        }
    }

    /// UM_PROGRESS_INIT of the main dialog
    private func progressInitMain() {
        win.progress.state = .normal
        win.progress.setMarquee(false)
        win.progress.value = 0
    }

    /// UM_PROGRESS_EXIT of the main dialog: paused when cancelled, error otherwise
    private func progressExitMain() {
        if Self.downloadErrorStatus == RufusError.rufus(RufusError.cancelled) { win.progress.state = .paused }
        else if RufusError.isError(Self.downloadErrorStatus) || Self.downloadStatus != 200 { win.progress.state = .error; NSSound.beep() }
    }

    /// UM_ENABLE_CONTROLS (rufus.c:2764-2780)
    private func enableControlsAfterDownload() {
        stopClock()
        let e = Self.downloadErrorStatus
        if !RufusError.isError(e) { printInfo(loc.msg(210)) }
        else if e == RufusError.rufus(RufusError.cancelled) { printInfo(loc.msg(211)) }
        else if e & 0xFFFF == RufusError.badSignature { printInfo(loc.msg(283)) }
        else { printInfo(loc.msg(212)) }
        busy = .none
        ui.closeIsCancel = false
        ui.enableControls(true, remove: false)
        render()
    }

    /// UM_SELECT_ISO (rufus.c:2788-2793): back to SELECT, and IDC_SELECT with img_provided
    private func selectProvidedImage(_ path: String) {
        selectIndex = 0
        win.selectButton.title = uppercaseSelect[0]
        win.selectButton.needsDisplay = true
        scanProvidedImage(path)     // archive_path is kept (rufus.c:2635-2637)
    }
}

// MARK: - Fido's web requests

/// Invoke-WebRequest / Invoke-RestMethod as Fido uses them: Windows PowerShell 5.1's User-Agent (with a fixed
/// en-US culture, so nothing about this system is sent), $DefaultTimeout, a new session (no cookies) per request.
enum FidoClient {
    static let userAgent = "Mozilla/5.0 (Windows NT; Windows NT 10.0; en-US) WindowsPowerShell/5.1.26100.4768"

    struct Failure: Error { let message: String }

    /// A request that must succeed (2xx), as Invoke-WebRequest throws otherwise. `redirects`: -MaximumRedirection 0
    /// makes a redirect an error.
    static func get(_ url: String, redirects: Bool = true, headers: [String: String] = [:]) async throws -> Data {
        guard let u = URL(string: url) else { throw Failure(message: "Invalid URI: The format of the URI could not be determined.") }
        let r = await Net.request(u, headers: headers, timeout: RufusFido.defaultTimeout, userAgent: userAgent,
                                  maxBuffer: RufusFido.maxReply, followRedirects: redirects)
        if let m = RufusFido.webRequestError(status: r.status, error: r.error, code: r.errorCode, host: u.host,
                                                  tooLarge: r.tooLarge, redirects: redirects) {
            throw Failure(message: m)
        }
        return r.data
    }
}

// MARK: - Fido's WPF window

/// Fido's look: WPF's Aero2 theme (with a dark variant, see below), Segoe UI at WPF sizes in pixels.
@MainActor
enum Wpf {
    static func font(_ size: CGFloat) -> NSFont {
        NSFont(name: "SegoeUI", size: size) ?? NSFont(name: "Segoe UI", size: size) ?? .systemFont(ofSize: size)
    }
    // MacRufus deviation: Fido's WPF window is always light on Windows; here it follows MacRufus' theme, with the
    // dark colours of Rufus' own controls (darkmode.c) in dark mode
    static var text: NSColor { Theme.dark ? Win.rgb(0xE0E0E0) : Win.rgb(0x000000) }
    static var disabledText: NSColor { Theme.dark ? Win.rgb(0x808080) : Win.rgb(0x838383) }

    static func drawText(_ s: String, size: CGFloat, color: NSColor, in r: NSRect, align: NSTextAlignment, vcenter: Bool) {
        let f = font(size)
        let p = NSMutableParagraphStyle(); p.alignment = align; p.lineBreakMode = .byClipping
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color, .paragraphStyle: p]
        let h = ceil(f.ascender - f.descender + f.leading)
        let y = vcenter ? r.minY + floor((r.height - h) / 2) : r.minY
        (s as NSString).draw(in: NSRect(x: r.minX, y: y, width: r.width, height: h), withAttributes: attrs)
    }
}

/// TextBlock
final class WpfText: NSView {
    var text = "" { didSet { needsDisplay = true; setAccessibilityValue(text) } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }
    var size: CGFloat = 16
    var rtl = false
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        MainActor.assumeIsolated { Wpf.drawText(text, size: size, color: Wpf.text, in: bounds, align: rtl ? .right : .left, vcenter: false) }
    }
}

/// Button (Aero2 ButtonChrome colours)
final class WpfButton: NSButton {
    var size: CGFloat = 16
    override var isEnabled: Bool { willSet { if !newValue { dropDialogFocus() } } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    private var hover = false, pressed = false
    convenience init(target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.target = target; self.action = action
        isBordered = false; focusRingType = .none
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override var isFlipped: Bool { true }
    // Focusable and Tab-reachable whatever the macOS keyboard navigation setting (DialogKeys); a click focuses it
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override var focusRingMaskBounds: NSRect { .zero }
    override func drawFocusRingMask() {}
    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    override func mouseDown(with e: NSEvent) {
        if isEnabled && window?.firstResponder !== self { window?.makeFirstResponder(self) }
        pressed = true; needsDisplay = true; super.mouseDown(with: e); pressed = false; needsDisplay = true
    }
    /// ButtonBase: Space clicks
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " { if isEnabled { performClick(nil) } } else { super.keyDown(with: e) }
    }
    override func draw(_ dirtyRect: NSRect) {
        MainActor.assumeIsolated {
            let (bg, border): (Int, Int) = Theme.dark
                ? (!isEnabled ? (0x333333, 0x646464) : pressed ? (0x666666, 0x9B9B9B) : hover ? (0x454545, 0x9B9B9B) : (0x333333, 0x9B9B9B))
                : (!isEnabled ? (0xF4F4F4, 0xADB2B5) : pressed ? (0xC4E5F6, 0x2C628B) : hover ? (0xBEE6FD, 0x3C7FB1) : (0xDDDDDD, 0x707070))
            Win.rgb(bg).setFill(); bounds.fill()
            Win.rgb(border).setStroke()
            let p = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1; p.stroke()
            Wpf.drawText(title, size: size, color: isEnabled ? Wpf.text : Wpf.disabledText, in: bounds.insetBy(dx: 1, dy: 1),
                         align: .center, vcenter: true)
            // FocusVisualStyle: only after keyboard navigation
            if window?.firstResponder === self && isEnabled && window?.isKeyWindow == true && KeyboardCues.visible(in: window) {
                Wpf.text.setStroke()
                let f = NSBezierPath(rect: bounds.insetBy(dx: 2.5, dy: 2.5)); f.setLineDash([1, 2], count: 2, phase: 0); f.stroke()
            }
        }
    }
}

/// ComboBox (non-editable, Aero2): the selected item, a chevron, and the item list below it on click
final class WpfCombo: NSView, DialogFocusable {
    var items: [String] = [] { didSet { needsDisplay = true } }
    var selectedIndex = 0 { didSet { needsDisplay = true; NSAccessibility.post(element: self, notification: .valueChanged) } }
    var isEnabled = true { willSet { if !newValue { dropDialogFocus() } } didSet { needsDisplay = true } }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    /// The title above it, for VoiceOver
    weak var titleView: NSView?
    var dialogEnabled: Bool { isEnabled }
    var size: CGFloat = 14
    var rtl = false
    private var hover = false
    /// IsDropDownOpen: the toggle is drawn pressed
    private var open = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func mouseEntered(with e: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with e: NSEvent) { hover = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        MainActor.assumeIsolated {
            let top: Int, bottom: Int, border: Int
            if Theme.dark {
                if !isEnabled { (top, bottom, border) = (0x333333, 0x333333, 0x646464) }
                else if open { (top, bottom, border) = (0x666666, 0x666666, 0x9B9B9B) }
                else if hover { (top, bottom, border) = (0x454545, 0x454545, 0x9B9B9B) }
                else { (top, bottom, border) = (0x383838, 0x383838, 0x9B9B9B) }
            } else {
                if !isEnabled { (top, bottom, border) = (0xF0F0F0, 0xF0F0F0, 0xD9D9D9) }
                else if open { (top, bottom, border) = (0xDAECFC, 0xC4E0FC, 0x569DE5) }
                else if hover { (top, bottom, border) = (0xECF4FC, 0xDCECFC, 0x7EB4EA) }
                else { (top, bottom, border) = (0xF0F0F0, 0xE5E5E5, 0xACACAC) }
            }
            NSGradient(starting: Win.rgb(top), ending: Win.rgb(bottom))?.draw(in: bounds, angle: 90)
            Win.rgb(border).setStroke()
            let p = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1; p.stroke()
            // The toggle's chevron, in a scroll bar wide column
            let aw: CGFloat = 17
            let ax = rtl ? aw / 2 : bounds.width - aw / 2, ay = floor(bounds.height / 2)
            let a = NSBezierPath()
            a.move(to: NSPoint(x: ax - 3.5, y: ay - 1.5)); a.line(to: NSPoint(x: ax, y: ay + 2)); a.line(to: NSPoint(x: ax + 3.5, y: ay - 1.5))
            a.lineWidth = 1.5
            // ComboBox.Static.Glyph #606060, MouseOver / Pressed.Glyph #000000
            (Theme.dark ? (isEnabled ? Wpf.text : Wpf.disabledText) : Win.rgb(!isEnabled ? 0xBFBFBF : (hover || open) ? 0x000000 : 0x606060)).setStroke(); a.stroke()
            // Padding 6,3,5,3
            let text = items.indices.contains(selectedIndex) ? items[selectedIndex] : ""
            let r = rtl ? NSRect(x: aw, y: 3, width: bounds.width - aw - 6, height: bounds.height - 6)
                : NSRect(x: 6, y: 3, width: bounds.width - aw - 6, height: bounds.height - 6)
            Wpf.drawText(text, size: size, color: isEnabled ? Wpf.text : Wpf.disabledText, in: r, align: rtl ? .right : .left, vcenter: true)
            // FocusVisualStyle after keyboard navigation
            if window?.firstResponder === self && isEnabled && KeyboardCues.visible(in: window) {
                Wpf.text.setStroke()
                let f = NSBezierPath(rect: bounds.insetBy(dx: 2.5, dy: 2.5)); f.setLineDash([1, 2], count: 2, phase: 0); f.stroke()
            }
        }
    }
    /// The toggle has ClickMode="Press": the list opens on the button press (and the ComboBox takes the focus)
    override func mouseDown(with e: NSEvent) {
        if isEnabled && window?.firstResponder !== self { window?.makeFirstResponder(self) }
        dropDown()
    }

    /// ComboBox.KeyDownHandler while closed: F4 and Alt+Up/Down open it, the arrow keys, Home and End change the
    /// selection (no wrap-around).
    override func keyDown(with e: NSEvent) {
        guard isEnabled else { return super.keyDown(with: e) }
        let alt = e.modifierFlags.contains(.option)
        let last = items.count - 1
        func select(_ i: Int) { if last >= 0 { selectedIndex = min(max(i, 0), last) } }
        switch Int(e.keyCode) {
        case 118: dropDown()                                            // F4
        case 125 where alt, 126 where alt: dropDown()                   // Alt+Down / Alt+Up
        case 125, 124: select(selectedIndex + 1)                        // Down, Right
        case 126, 123: select(selectedIndex - 1)                        // Up, Left
        case 115: select(0)                                             // Home
        case 119: select(last)                                          // End
        default: super.keyDown(with: e)
        }
    }

    /// ComboBox.OnMouseWheel: only while it has the keyboard focus, one item per notch (SelectNext / SelectPrev, no
    /// wrap-around); without the focus the wheel does nothing.
    private var wheel = DropList.Wheel()
    override func scrollWheel(with e: NSEvent) {
        guard isEnabled, window?.firstResponder === self else { return super.scrollWheel(with: e) }
        let n = wheel.steps(e)
        if n != 0, !items.isEmpty { selectedIndex = min(max(selectedIndex - n, 0), items.count - 1) }
    }

    func dropDown() {
        guard isEnabled, !items.isEmpty else { return }
        open = true
        let d = WpfDropDown(items: items, selected: selectedIndex, size: size, rtl: rtl)
        let chosen = d.track(below: self)
        open = false
        hover = bounds.contains(convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil))
        if let chosen { selectedIndex = chosen }
        if let back = d.tabbed { DialogKeys.of(window)?.tab(previous: back) }
    }

    // A pop-up button for VoiceOver: its value is the selected item, pressing it opens the list
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .popUpButton }
    override func accessibilityValue() -> Any? { items.indices.contains(selectedIndex) ? items[selectedIndex] : "" }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityTitleUIElement() -> Any? { titleView }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; dropDown(); return true }
    override func accessibilityPerformShowMenu() -> Bool { accessibilityPerformPress() }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
}

/// CheckBox (Aero2 OptionMark)
final class WpfCheck: NSView, DialogFocusable {
    var text = "" { didSet { needsDisplay = true } }
    var checked = false { didSet { needsDisplay = true; NSAccessibility.post(element: self, notification: .valueChanged) } }
    var dialogEnabled: Bool { true }
    override var isHidden: Bool { willSet { if newValue { dropDialogFocus() } } }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    var rtl = false
    var size: CGFloat = 14
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        MainActor.assumeIsolated {
            let b: CGFloat = 13
            let bx = rtl ? bounds.width - b : 0, by = floor((bounds.height - b) / 2)
            let box = NSRect(x: bx, y: by, width: b, height: b)
            Win.rgb(Theme.dark ? 0x383838 : 0xFFFFFF).setFill(); box.fill()
            Win.rgb(Theme.dark ? 0x9B9B9B : 0x707070).setStroke()
            let p = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1; p.stroke()
            if checked {
                let c = NSBezierPath()
                c.move(to: NSPoint(x: bx + 2.5, y: by + 6.5)); c.line(to: NSPoint(x: bx + 5.5, y: by + 9.5)); c.line(to: NSPoint(x: bx + 10.5, y: by + 3.5))
                c.lineWidth = 1.8
                (Theme.dark ? Wpf.text : Win.rgb(0x212121)).setStroke(); c.stroke()
            }
            // Padding 4,-1,0,0
            let r = rtl ? NSRect(x: 0, y: -1, width: bounds.width - b - 4, height: bounds.height)
                : NSRect(x: b + 4, y: -1, width: bounds.width - b - 4, height: bounds.height)
            Wpf.drawText(text, size: size, color: Wpf.text, in: r, align: rtl ? .right : .left, vcenter: true)
            // FocusVisualStyle (CheckRadioFocusVisual) around the content, after keyboard navigation
            if window?.firstResponder === self && KeyboardCues.visible(in: window) {
                let w = min(ceil((text as NSString).size(withAttributes: [.font: Wpf.font(size)]).width) + 2, r.width)
                let fr = NSRect(x: rtl ? r.maxX - w : r.minX - 1, y: 1, width: w, height: bounds.height - 2)
                Wpf.text.setStroke()
                let f = NSBezierPath(rect: fr.insetBy(dx: 0.5, dy: 0.5)); f.setLineDash([1, 2], count: 2, phase: 0); f.stroke()
            }
        }
    }
    override func mouseDown(with e: NSEvent) { if window?.firstResponder !== self { window?.makeFirstResponder(self) } }
    override func mouseUp(with e: NSEvent) {
        if bounds.contains(convert(e.locationInWindow, from: nil)) { checked.toggle() }
    }
    /// ToggleButton: Space toggles
    override func keyDown(with e: NSEvent) {
        if e.charactersIgnoringModifiers == " " { checked.toggle() } else { super.keyDown(with: e) }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilityTitle() -> String? { text }
    override func accessibilityValue() -> Any? { NSNumber(value: checked ? 1 : 0) }
    override func accessibilityPerformPress() -> Bool { checked.toggle(); return true }
    override func isAccessibilityFocused() -> Bool { window?.firstResponder === self }
}

/// Fido.ps1's form: Version, then one more title and combo per stage (Release, Edition, Language, Architecture),
/// Continue/Download and Close/Back below them, and "Download using a browser" with the architectures.
@MainActor
final class FidoDialog: RufusDialog {
    unowned let c: AppController
    let localized: [String]?
    let appTitle: String
    /// $Locale (the Rufus locale) and $QueryLocale (the one Microsoft's site accepts)
    let locale: String
    var queryLocale: String
    let platformArch: String
    /// The data of the Fido script (or the built-in Fido 1.72 data)
    let data: FidoScriptData
    /// Rufus always passes -PipeName: the URL goes back to it unless the browser is asked for
    let pipe = true

    // $XMLGrid's children: a title and a combo per stage, the buttons, the check box
    var titles: [WpfText] = []
    var combos: [WpfCombo] = []
    let cont: WpfButton
    let back: WpfButton
    let check = WpfCheck()
    var stage = 0
    var checkVisible = false
    var busy = false

    /// $ExitCode, and the message the pipe would carry
    var exitCode = 100
    var pipeMessage: String?

    // The entries behind the combos
    var editions: [RufusFido.Edition] = []
    var languages: [RufusFido.Language] = []
    var links: [RufusFido.Link] = []
    var sessionID = ["", ""]
    var selectedIndex = 0

    /// $dh
    static let dh: CGFloat = 58

    init(controller: AppController, data: FidoScriptData, locData: [String], appTitle: String, platformArch: String) {
        self.data = data
        c = controller
        localized = RufusFido.localized(locData)
        locale = localized?[0] ?? "en-US"
        queryLocale = locale
        self.appTitle = appTitle
        self.platformArch = platformArch
        cont = WpfButton(target: nil, action: nil)
        back = WpfButton(target: nil, action: nil)
        let rtl = locale.hasPrefix("ar") || locale.hasPrefix("fa") || locale.hasPrefix("he")
        super.init(title: appTitle, layout: Self.layout(stage: 0, check: false), closable: true, rtl: rtl)
        root.role = .window
        for i in 0...4 {
            let t = WpfText(); t.rtl = rtl
            let cb = WpfCombo(); cb.rtl = rtl
            titles.append(t); combos.append(cb)
            place(t, "T\(i)"); place(cb, "C\(i)")
        }
        cont.target = self; cont.action = #selector(continuePressed(_:))
        back.target = self; back.action = #selector(backPressed(_:))
        place(cont, "CONTINUE"); place(back, "BACK")
        check.rtl = rtl
        place(check, "CHECK")
        titles[0].text = tr("Version")
        cont.title = tr("Continue")
        back.title = tr("Close")
        for (t, cb) in zip(titles, combos) { cb.titleView = t }
        // WPF keyboard navigation: Continue, Back, the combos, the check box; no initial focus, no default or cancel
        // button (Fido sets neither IsDefault nor IsCancel)
        var ids: [String: [NSView]] = ["CONTINUE": [cont], "BACK": [back], "CHECK": [check]]
        for (i, cb) in combos.enumerated() { ids["C\(i)"] = [cb] }
        _ = DialogKeys(window: panel, template: FidoTabOrder.template, views: ids, wpf: true)
        // Populate the Windows versions
        combos[0].items = data.windowsVersions.map(\.name)
        relayout(Self.layout(stage: 0, check: false))
        #if DEBUG
        // MACRUFUS_DEBUG_FIDO=<n>[,<version>]: press Continue n times (at most 4: never Download), with the given
        // Windows version index, and leave the dialog open. With MACRUFUS_DEBUG_FIDO_DOWNLOAD=1, n = 5 also presses
        // Download (a multi-GB download from Microsoft: pair it with MACRUFUS_DEBUG_SAVEDIR)
        // MACRUFUS_DEBUG_FIDO_URL=<url>: the dialog returns this link at once, as if it had been picked (a local test
        // file instead of an ISO from Microsoft)
        if let u = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FIDO_URL"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.exitCode = 0; self?.pipeMessage = u; self?.finish(WinID.ok.rawValue)
            }
        }
        if let v = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FIDO"] {
            let parts = v.split(separator: ",").compactMap { Int($0) }
            if parts.count > 1, combos[0].items.indices.contains(parts[1]) { combos[0].selectedIndex = parts[1] }
            Task { @MainActor [weak self] in
                let maxPresses = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FIDO_DOWNLOAD"] == "1" ? 5 : 4
                for _ in 0..<min(parts.first ?? 0, maxPresses) {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self else { return }
                    let before = self.stage
                    self.continuePressed(nil)
                    while self.busy { try? await Task.sleep(nanoseconds: 200_000_000) }
                    if self.stage <= before { return }
                }
                // MACRUFUS_DEBUG_DROPDOWN=<n>: then open the drop-down list of combo n
                if let n = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_DROPDOWN"].flatMap(Int.init), let self,
                   self.combos.indices.contains(n) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self.combos[n].dropDown() } }
                }
            }
        }
        #endif
    }

    func tr(_ s: String) -> String { RufusFido.translate(s, localized) }

    /// The XAML (Width 384, Height 162, so a 368 × 123 client area) plus $dh per added entry and $dh/2 for the
    /// check box.
    static func layout(stage: Int, check: Bool) -> DialogLayout {
        let s = CGFloat(stage)
        let extra: CGFloat = check ? dh / 2 : 0
        var f: [String: CGRect] = [:]
        for i in 0...4 {
            f["T\(i)"] = CGRect(x: 16, y: 8 + CGFloat(i) * dh, width: 340, height: 22)
            f["C\(i)"] = CGRect(x: 14, y: 34 + CGFloat(i) * dh, width: 340, height: 24)
        }
        f["CONTINUE"] = CGRect(x: 14, y: 78 + s * dh + extra, width: 160, height: 26)
        f["BACK"] = CGRect(x: 194, y: 78 + s * dh + extra, width: 160, height: 26)
        f["CHECK"] = CGRect(x: 14, y: 78 + s * dh - 2, width: 340, height: 20)
        var l = DialogLayout(client: CGSize(width: 368, height: 123 + s * dh + extra), frames: f)
        l.hidden = Set((stage + 1...5).flatMap { ["T\($0)", "C\($0)"] })
        if !check { l.hidden.insert("CHECK") }
        return l
    }

    func update() { relayout(Self.layout(stage: stage, check: checkVisible)) }

    func setTitle(_ s: String) { panel.title = s }

    var version: RufusFido.WindowsVersion { data.windowsVersions[combos[0].selectedIndex] }

    /// Add-Entry
    func addEntry(_ pos: Int, _ name: String, _ items: [String]) {
        titles[pos].text = tr(name)
        combos[pos].items = items
        combos[pos].selectedIndex = 0
        combos[pos].isEnabled = true
        update()
    }

    /// Error(): the title says it, the last combo is usable again, and a message box repeats it
    func error(_ message: String) {
        c.uprintf("Error: \(message)")
        setTitle(tr("Error") + ": " + message)
        if stage >= 1 { combos[stage - 1].isEnabled = true }
        // MacRufus deviation: Rufus' notification dialog stands in for the system MessageBox
        _ = NotificationDialog(type: [.ok, .iconError], title: tr("Error"), text: panel.title, loc: c.loc).runModal(parent: panel)
        exitCode = stage
        stage -= 1
    }

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !busy { finish(WinID.cancel.rawValue) }
        return false
    }

    @objc func continuePressed(_ s: Any?) {
        guard !busy else { return }
        stage += 1
        combos[stage - 1].isEnabled = false
        // WPF keeps the keyboard focus of a button that is disabled while its Click handler runs: once enabled again
        // it has it back (Fido 1.72 in Windows 11: Return, Return, ... walks the stages), where AppKit drops it
        let focused = panel.firstResponder === cont
        cont.isEnabled = false
        back.isEnabled = false
        busy = true
        Task { @MainActor in
            await runStage()
            busy = false
            cont.isEnabled = true
            if stage >= 0 { back.isEnabled = true }
            if focused && panel.isVisible && (panel.firstResponder === panel || panel.firstResponder == nil) { panel.makeFirstResponder(cont) }
        }
    }

    func runStage() async {
        switch stage {
        case 1:    // Windows Version selection
            setTitle(tr(RufusFido.english[12]))
            if version.name.hasPrefix("Windows") { await checkLocale() }
            addEntry(stage, "Release", RufusFido.releases(version))
            back.title = tr(RufusFido.english[8])
            setTitle(appTitle)
        case 2:    // Windows Release selection => Populate Product Edition
            editions = RufusFido.editions(version.releases[combos[1].selectedIndex], locale: locale)
            addEntry(stage, "Edition", editions.map(\.name))
        case 3:    // Product Edition selection => Request and populate languages
            setTitle(tr(RufusFido.english[12]))
            languages = await getWindowsLanguages(editions[combos[2].selectedIndex])
            if languages.isEmpty { break }
            addEntry(stage, "Language", languages.map(\.displayName))
            combos[3].selectedIndex = selectedIndex
            setTitle(appTitle)
        case 4:    // Language selection => Request and populate Arch download links
            setTitle(tr(RufusFido.english[12]))
            links = await getDownloadLinks(release: combos[1].selectedIndex, edition: editions[combos[2].selectedIndex],
                                           language: languages[combos[3].selectedIndex])
            if links.isEmpty { break }
            addEntry(stage, "Architecture", links.map(\.arch))
            if pipe {
                checkVisible = true
                check.text = tr(RufusFido.english[13])
                update()
            }
            combos[4].selectedIndex = selectedIndex
            cont.title = tr("Download")
            setTitle(appTitle)
        case 5:    // Arch selection => Return selected download link
            exitCode = processDownloadLink(links[combos[4].selectedIndex].url)
            finish(WinID.ok.rawValue)
        default:
            break
        }
    }

    @objc func backPressed(_ s: Any?) {
        guard !busy else { return }
        if stage == 0 { finish(WinID.cancel.rawValue); return }
        combos[stage].items = []
        if stage >= 1 { combos[stage - 1].isEnabled = true }
        if stage == 4 && pipe { checkVisible = false }
        stage -= 1
        setTitle(appTitle)
        if stage == 0 { back.title = tr("Close") } else { cont.title = tr("Continue") }
        update()
    }

    /// Process-Download-Link: the URL goes through the pipe, or to the browser when that box is checked
    func processDownloadLink(_ url: String) -> Int {
        if pipe && !check.checked {
            pipeMessage = url
        } else {
            c.uprintf("Download Link: \(url)")
            guard let u = URL(string: url), NSWorkspace.shared.open(u) else { error("Could not open \(url)"); return 404 }
        }
        return 0
    }

    /// Check-Locale: fall back to en-US when Microsoft's site has no page for the locale
    func checkLocale() async {
        do { _ = try await FidoClient.get(data.localePageURL(queryLocale), redirects: false) }
        catch {
            if (error as? FidoClient.Failure)?.message == "The operation has timed out." { c.uprintf("Operation Timed out") }
            queryLocale = "en-US"
        }
    }

    /// Get-Windows-Languages
    func getWindowsLanguages(_ edition: RufusFido.Edition) async -> [RufusFido.Language] {
        if version.isUEFIShell {
            selectedIndex = 0
            return [RufusFido.Language(name: "en-us", displayName: "English (US)", data: [])]
        }
        var langs: [RufusFido.Language] = []
        do {
            for (sessionIndex, editionID) in edition.ids.enumerated() {
                let session = UUID().uuidString.lowercased()
                sessionID[sessionIndex] = session
                // Microsoft download "protection" requires the sessionId to be whitelisted through vlscppe.microsoft.com/tags
                _ = try await FidoClient.get(data.tagsURL(session: session), redirects: false)
                // Microsoft download "protection" also requires an ov-df.microsoft.com request/reply
                // 1) Request mdt.js to get w and rticks. InstanceId is (currently) constant.
                let js = try await FidoClient.get(data.mdtURL(session: session), redirects: false)
                if js.isEmpty { throw FidoClient.Failure(message: "Could not retrieve ov-df data") }
                guard let (w, rticks) = data.parseMdt(String(decoding: js, as: UTF8.self)) else {
                    throw FidoClient.Failure(message: "Could not extract ov-df data")
                }
                // 2) Send a reply with session ID, current epoch and previously retrieved w and rticks
                let mdt = Int64(Date().timeIntervalSince1970 * 1000)
                _ = try await FidoClient.get(data.ovdfReplyURL(session: session, w: w, mdt: mdt, rticks: rticks), redirects: false)
                // May require a few attempts.
                var attempt = 0
                while true {
                    if attempt != 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                    let data = try await FidoClient.get(self.data.skuInfoURL(edition: editionID, locale: queryLocale, session: session))
                    guard !data.isEmpty else {
                        attempt += 1
                        if attempt <= 2 { continue }
                        throw FidoClient.Failure(message: "Could not retrieve languages from server")
                    }
                    let r = RufusFido.parseSkuInfo(data) ?? RufusFido.SkuInfo()
                    if let e = r.errors.first {
                        attempt += 1
                        if attempt <= 2 { continue }
                        throw FidoClient.Failure(message: e.value)
                    }
                    RufusFido.merge(r.skus, session: sessionIndex, into: &langs)
                    if langs.isEmpty {
                        attempt += 1
                        if attempt <= 2 { continue }
                        throw FidoClient.Failure(message: "Could not parse languages")
                    }
                    break
                }
            }
        } catch {
            self.error((error as? FidoClient.Failure)?.message ?? error.localizedDescription)
            return []
        }
        selectedIndex = RufusFido.defaultLanguage(langs, sysLocale: Self.systemLocale, locale: locale)
        return langs
    }

    /// [CultureInfo]::CurrentUICulture.Name: the first preferred language, as a .NET culture name
    static var systemLocale: String {
        let id = Locale.preferredLanguages.first ?? "en-US"
        if id.hasPrefix("zh-Hans") { return "zh-CN" }
        if id.hasPrefix("zh-Hant") { return "zh-TW" }
        return id
    }

    /// Get-Windows-Download-Links
    func getDownloadLinks(release: Int, edition: RufusFido.Edition, language: RufusFido.Language) async -> [RufusFido.Link] {
        var links: [RufusFido.Link] = []
        do {
            if version.isUEFIShell {
                let (iso, xmlURL) = RufusFido.uefiShell(version, release: release, edition: edition.ids[0])
                // Read the supported archs from the release URL
                let xml = try await FidoClient.get(xmlURL)
                guard let archs = RufusFido.parseSupportedArchs(xml) else {
                    throw FidoClient.Failure(message: "Data at the root level is invalid. Line 1, position 1.")
                }
                links.append(RufusFido.Link(arch: archs, url: iso))
                selectedIndex = 0
                return links
            }
            for entry in language.data {
                // Must add a referer for this request, else Microsoft's servers may deny it
                let data = try await FidoClient.get(self.data.downloadLinksURL(sku: entry.sku, locale: queryLocale, session: sessionID[entry.session]),
                                                    headers: ["Referer": self.data.referer])
                guard !data.isEmpty, let r = RufusFido.parseDownloadLinks(data) else {
                    throw FidoClient.Failure(message: "Could not retrieve architectures from server")
                }
                if let e = r.errors.first {
                    if e.type == self.data.banErrorType {
                        let msg = await code715Message()
                        throw FidoClient.Failure(message: msg + sessionID[entry.session] + ".")
                    }
                    throw FidoClient.Failure(message: e.value)
                }
                links += r.options.map { RufusFido.Link(arch: RufusFido.archName($0.type), url: $0.uri) }
                if links.isEmpty { throw FidoClient.Failure(message: "Could not retrieve ISO download links") }
            }
        } catch {
            self.error((error as? FidoClient.Failure)?.message ?? error.localizedDescription)
            return []
        }
        selectedIndex = RufusFido.defaultLink(links, platformArch: platformArch)
        return links
    }

    /// Get-Code-715-123130-Message
    func code715Message() async -> String {
        if let d = try? await FidoClient.get(data.localePageURL(queryLocale), redirects: false),
           let m = RufusFido.parse715Message(String(decoding: d, as: UTF8.self)) { return m }
        return RufusFido.banMessage
    }
}
