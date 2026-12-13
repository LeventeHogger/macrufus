import Foundation
import CoreGraphics

// Geometry of the Rufus secondary dialogs, computed like stdlg.c / hash.c / rufus.c do at WM_INITDIALOG time.
// Templates are those of rufus.rc (dialog units); GetDialogTemplate() switches every dialog to Segoe UI 9 pt, so
// MapDialogRect uses its base units (7 × 15). The text extents come from WinFontMetrics (GDI metrics at 96 DPI).
// Frames are in client pixels, top-left origin, left-to-right; mirror them for RTL dialogs.

public struct DialogLayout: Sendable {
    public var client: CGSize
    public var frames: [String: CGRect]
    public var hidden: Set<String> = []
    public subscript(_ id: String) -> CGRect { frames[id] ?? .zero }

    public init(client: CGSize, frames: [String: CGRect], hidden: Set<String> = []) {
        self.client = client; self.frames = frames; self.hidden = hidden
    }

    mutating func move(_ id: String, dx: CGFloat = 0, dy: CGFloat = 0, dw: CGFloat = 0, dh: CGFloat = 0) {
        guard var r = frames[id] else { return }
        r.origin.x += dx; r.origin.y += dy; r.size.width += dw; r.size.height += dh
        frames[id] = r
    }

    /// The frame of a control in an RTL (WS_EX_LAYOUTRTL) dialog.
    public func mirrored(_ id: String) -> CGRect {
        let r = self[id]
        return CGRect(x: client.width - r.maxX, y: r.minY, width: r.width, height: r.height)
    }
}

public enum RufusDialogLayout {
    static let font = WinFontMetrics.segoeUI9
    static var cx: Int { font.baseUnits.cx }
    static var cy: Int { font.baseUnits.cy }

    /// MapDialogRect of (x, y, x + w, y + h).
    public static func map(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> CGRect {
        let l = WinFontMetrics.mulDiv(x, cx, 4), t = WinFontMetrics.mulDiv(y, cy, 8)
        let r = WinFontMetrics.mulDiv(x + w, cx, 4), b = WinFontMetrics.mulDiv(y + h, cy, 8)
        return CGRect(x: l, y: t, width: r - l, height: b - t)
    }
    public static func size(_ w: Int, _ h: Int) -> CGSize {
        CGSize(width: WinFontMetrics.mulDiv(w, cx, 4), height: WinFontMetrics.mulDiv(h, cy, 8))
    }

    /// Height of a CBS_DROPDOWNLIST combo box with this font (the system sizes it, not the template).
    public static let comboHeight: CGFloat = 23
    /// cbw / ddw of GetBasicControlsWidth (Windows 10 spacings 10 and 13 DLU).
    public static var cbw: CGFloat { CGFloat(WinFontMetrics.mulDiv(10, cx, 4)) }
    public static var ddw: CGFloat { CGFloat(WinFontMetrics.mulDiv(13, cx, 4)) }
    /// ddbh = ddh + button_fudge (PositionMainControls)
    public static var ddbh: CGFloat { comboHeight + 2 }
    /// bh = max(height of IDC_SAVE (12 DLU), ddbh)
    public static var bh: CGFloat { max(map(210, 30, 14, 12).height, ddbh) }
    /// SM_CXVSCROLL, SM_CXEDGE at 96 DPI
    public static let cxVScroll: CGFloat = 17, cxEdge: CGFloat = 2

    static func w(_ s: String) -> CGFloat { CGFloat(font.width(s)) }

    /// ResizeButtonHeight(): centre a button shorter than bh, then force its height to bh.
    static func resizeButtonHeight(_ L: inout DialogLayout, _ id: String) {
        guard var r = L.frames[id] else { return }
        if r.height < bh { r.origin.y -= floor((bh - r.height) / 2) }
        r.size.height = bh
        L.frames[id] = r
    }

    // MARK: IDD_NOTIFICATION (stdlg.c NotificationCallback)

    public enum NotificationButtons: Sendable { case ok, okCancel, yesNo, yesNoCancel, abortRetryIgnore, close }

    /// - Parameters: `moreInfo`: the localized "More information" text when that button is shown;
    ///   `dontDisplayAgain`: whether the "Do not show this message again" check box is shown.
    public static func notification(text: String, buttons: NotificationButtons, moreInfo: String?, dontDisplayAgain: Bool) -> DialogLayout {
        var L = DialogLayout(client: size(263, 73), frames: [
            "IDC_NOTIFICATION_LINE": map(0, 0, 263, 35), "IDC_STATIC": map(0, 0, 263, 34),
            "IDC_NOTIFICATION_ICON": CGRect(origin: map(6, 6, 20, 20).origin, size: CGSize(width: 32, height: 32)),
            "IDC_NOTIFICATION_TEXT": map(35, 6, 219, 20), "IDNO": map(205, 53, 50, 14),
            "IDC_MORE_INFO": map(8, 53, 76, 14), "IDYES": map(148, 53, 50, 14),
            "IDC_DONT_DISPLAY_AGAIN": map(8, 39, 248, 10), "IDABORT": map(91, 53, 50, 14)])
        for id in ["IDC_MORE_INFO", "IDABORT", "IDYES", "IDNO"] { resizeButtonHeight(&L, id) }
        switch buttons {
        case .ok, .close: L.hidden.formUnion(["IDYES", "IDABORT"])
        case .okCancel, .yesNo: L.hidden.insert("IDABORT")
        case .yesNoCancel, .abortRetryIgnore: break
        }
        var cbh: CGFloat = 0
        if !dontDisplayAgain {
            L.hidden.insert("IDC_DONT_DISPLAY_AGAIN")
            cbh = L["IDC_DONT_DISPLAY_AGAIN"].height
        }
        if let more = moreInfo {
            var r = L["IDC_MORE_INFO"]
            r.size.width = max(r.width, w(more) + cbw)
            L.frames["IDC_MORE_INFO"] = r
        } else {
            L.hidden.insert("IDC_MORE_INFO")
        }
        let t = L["IDC_NOTIFICATION_TEXT"]
        let calc = font.calcRect(text, width: Int(t.width))
        let dh = max(calc.height - t.height + 8, 0)
        L.move("IDC_NOTIFICATION_TEXT", dh: dh)
        L.client.height += dh - cbh
        L.move("IDC_STATIC", dh: dh)
        // stdlg.c moves IDC_SELECTION_LINE here, which this dialog does not have: the separator stays put.
        L.move("IDC_DONT_DISPLAY_AGAIN", dy: dh)
        for id in ["IDC_MORE_INFO", "IDABORT", "IDYES", "IDNO"] { L.move(id, dy: dh - cbh) }
        return L
    }

    // MARK: IDD_SELECTION (stdlg.c SelectionCallback)

    public struct SelectionInput: Sendable {
        public var text: String
        public var choices: [String]
        public var usernameIndex = 0            // 1-based, 0 = none
        public var editionIndex = 0             // 1-based, 0 = none
        public var editions: [String] = []
        public var silentShown = true           // ShowSilentOption(FALSE) when one of the prerequisites is unchecked
        public init(text: String, choices: [String]) { self.text = text; self.choices = choices }
    }
    static let baseUsername = "MOOOOOOOOOOO"

    /// GetComboBoxMinWidth(): widest item + SM_CXVSCROLL + 4 * SM_CXEDGE + 8.
    public static func comboBoxMinWidth(_ items: [String]) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        return (items.map { w($0) }.max() ?? 0) + cxVScroll + cxEdge * 4 + 8
    }

    public static func choiceID(_ i: Int) -> String { "IDC_SELECTION_CHOICE\(i + 1)" }

    public static func selection(_ s: SelectionInput) -> DialogLayout {
        var L = DialogLayout(client: size(312, 71), frames: [
            "IDC_SELECTION_LINE": map(0, 0, 312, 47), "IDC_STATIC": map(0, 0, 312, 46),
            "IDC_SELECTION_ICON": CGRect(origin: map(6, 6, 20, 20).origin, size: CGSize(width: 32, height: 32)),
            "IDC_SELECTION_TEXT": map(35, 5, 269, 8), "IDOK": map(196, 53, 50, 12), "IDCANCEL": map(254, 53, 50, 12),
            "IDC_SELECTION_USERNAME": map(197, 57, 0, 9), "IDC_SELECTION_EDITION": map(197, 57, 0, 9)])
        let n = min(s.choices.count, 16)
        for i in 0..<16 { L.frames[choiceID(i)] = map(35, 18 + 13 * i, 269, 10) }
        for i in n..<16 { L.hidden.insert(choiceID(i)) }
        var mw = L["IDC_SELECTION_TEXT"].width - ddw
        var dw = mw
        for i in 0..<n {
            let c = s.choices[i]
            if i == s.usernameIndex - 1 {
                mw = max(mw, w("\(c) __\(baseUsername)__"))
            } else if i == s.editionIndex - 1 {
                mw = max(mw, w(c) + comboBoxMinWidth(s.editions))
            } else {
                mw = max(mw, w(c))
            }
        }
        dw = mw <= dw ? 0 : mw - dw
        L.move("IDC_SELECTION_TEXT", dw: dw)
        let t = L["IDC_SELECTION_TEXT"]
        var dh = font.calcRect(s.text, width: Int(t.width)).height - t.height
        L.move("IDC_SELECTION_TEXT", dh: dh)
        for i in 0..<n { L.move(choiceID(i), dy: dh, dw: dw) }
        if s.usernameIndex > 0 {
            let id = choiceID(s.usernameIndex - 1)
            var r = L[id]; r.size.width = w(s.choices[s.usernameIndex - 1]) + ddw; L.frames[id] = r
            // WS_BORDER edit: the window is the text extent plus its 1 px borders
            let u = L["IDC_SELECTION_USERNAME"]
            L.frames["IDC_SELECTION_USERNAME"] = CGRect(x: r.maxX, y: r.minY, width: w(baseUsername) + 2, height: u.height)
        } else {
            L.hidden.insert("IDC_SELECTION_USERNAME")
        }
        if s.editionIndex > 0 && !s.editions.isEmpty {
            let id = choiceID(s.editionIndex - 1)
            var r = L[id]; r.size.width = w(s.choices[s.editionIndex - 1]) + ddw; L.frames[id] = r
            L.frames["IDC_SELECTION_EDITION"] = CGRect(x: r.maxX, y: r.minY, width: comboBoxMinWidth(s.editions), height: comboHeight)
        }
        // Otherwise the edition combo stays where rufus.rc puts it: visible (its COMBOBOX line lacks NOT WS_VISIBLE)
        // but 0 DLU wide, so that it is an invisible tab stop at the end of the dialog
        if n > 2 { dh += L[choiceID(n - 1)].minY - L[choiceID(1)].minY }
        if dw != 0 { dw += ddw }
        L.client.width += dw; L.client.height += dh
        L.move("IDC_STATIC", dw: dw, dh: dh)
        L.move("IDC_SELECTION_LINE", dy: dh, dw: dw)
        L.move("IDOK", dx: dw, dy: dh)
        L.move("IDCANCEL", dx: dw, dy: dh)
        resizeButtonHeight(&L, "IDOK")
        resizeButtonHeight(&L, "IDCANCEL")
        if s.editionIndex > 0 && !s.silentShown { showSilentOption(&L, s, show: false) }
        return L
    }

    /// ShowSilentOption(): hide/show the edition row and move what follows it (the white panel is not resized).
    public static func showSilentOption(_ L: inout DialogLayout, _ s: SelectionInput, show: Bool) {
        let id = choiceID(s.editionIndex - 1)
        if show { L.hidden.remove(id); L.hidden.remove("IDC_SELECTION_EDITION") } else { L.hidden.formUnion([id, "IDC_SELECTION_EDITION"]) }
        let step = L[choiceID(1)].minY - L[choiceID(0)].minY
        let dh = show ? step : -step
        for i in s.editionIndex..<min(s.choices.count, 16) { L.move(choiceID(i), dy: dh) }
        L.move("IDOK", dy: dh)
        L.move("IDCANCEL", dy: dh)
        L.client.height += dh
    }

    // MARK: IDD_LIST (stdlg.c ListCallback)

    public static func list(text: String, items: [String]) -> DialogLayout {
        var L = DialogLayout(client: size(312, 59), frames: [
            "IDC_LIST_LINE": map(0, 0, 312, 32), "IDC_STATIC": map(0, 0, 312, 31),
            "IDC_LIST_ICON": CGRect(origin: map(6, 6, 20, 20).origin, size: CGSize(width: 32, height: 32)),
            "IDC_LIST_TEXT": map(35, 5, 269, 8), "IDOK": map(254, 40, 50, 12)])
        // rufus.rc: ITEM7 sits at 73, one unit below the regular 11 DLU step
        let ys = [17, 28, 39, 50, 61, 72, 73, 84, 95, 106, 117, 128, 139, 150, 161, 172]
        let n = min(items.count, 16)
        for i in 0..<16 {
            L.frames["IDC_LIST_ITEM\(i + 1)"] = map(35, ys[i], 269, 10)
            if i >= n { L.hidden.insert("IDC_LIST_ITEM\(i + 1)") }
        }
        let t = L["IDC_LIST_TEXT"]
        var dh = font.calcRect(text, width: Int(t.width)).height - t.height
        L.move("IDC_LIST_TEXT", dh: dh)
        for i in 0..<n { L.move("IDC_LIST_ITEM\(i + 1)", dy: dh) }
        if n > 1 { dh += L["IDC_LIST_ITEM\(n)"].minY - L["IDC_LIST_ITEM1"].minY }
        L.client.height += dh
        L.move("IDC_STATIC", dh: dh)
        L.move("IDC_LIST_LINE", dy: dh)
        L.move("IDOK", dy: dh)
        resizeButtonHeight(&L, "IDOK")
        return L
    }

    // MARK: IDD_ABOUTBOX (stdlg.c AboutCallback)

    /// about_blurb_format (license.h:20); MacRufus deviation: bug reports go to MacRufus' issue tracker (Rufus' own
    /// repository is credited in the copyrights box). The six %s are lmprintf(MSG_174 | MSG_RTF), MSG_175 (version), the copyright
    /// line, MSG_176, MSG_177 and MSG_178 (all MSG_RTF, so their \line and \b take effect).
    public static let aboutBlurbFormat = "{\\rtf1\\ansi\n"
        + "\\b\\fs20%s\\b0\\line\n"
        + "\\fs18%s\\line\n"
        + "\\line\n"
        + "%s\\line\n"
        + "https://rufus.ie\\line\n"
        + "\\fs3 \\line\n"
        + "\\fs18%s\\line\n"
        + "\\line\n"
        + "%s\\line\n"
        + "https://github.com/LeventeHogger/macrufus/issues\\line\n"
        + "\\line\n"
        + "\\b\\fs19 %s\\b0}"
    public static let aboutCopyright = "Copyright \u{00A9} 2011-2026 Pete Batard"

    /// static_sprintf(about_blurb, about_blurb_format, …)
    public static func aboutBlurb(_ args: [String]) -> String {
        var rtf = aboutBlurbFormat
        for m in args.prefix(6) {
            if let r = rtf.range(of: "%s") { rtf.replaceSubrange(r, with: m) }
        }
        return rtf
    }

    /// The blurb's lines (no word wrap: ES_AUTOHSCROLL), each as high as the tallest font on it, the font of its
    /// line break included (Segoe UI, the control's font, as the RTF has no font table).
    public static func aboutBlurbLines(_ args: [String]) -> [RichLine] {
        rtfHardLines(aboutBlurb(args)).map { l in
            func h(_ bold: Bool, _ fs: Int) -> Int { WinFontMetrics.lineHeight(bold ? .segoeUIBold : .segoeUI, ppem: WinFontMetrics.ppem(halfPoints: fs)) }
            let hh = ([h(l.endBold, l.endFS)] + l.runs.map { h($0.bold, $0.fs) }).max() ?? 0
            return RichLine(runs: l.runs, height: hh)
        }
    }

    /// EN_REQUESTRESIZE of the blurb (AboutCallback): the height its text needs.
    public static func aboutBlurbHeight(_ args: [String]) -> CGFloat {
        CGFloat(aboutBlurbLines(args).reduce(0) { $0 + $1.height })
    }

    /// EM_AUTOURLDETECT: the URLs RichEdit turns into links (a scheme or www. up to a blank, quote or angle
    /// bracket, without trailing punctuation). The text around them, brackets included, stays plain.
    public static func autoURLRanges(_ s: String) -> [Range<String.Index>] {
        let pattern = "(?i)\\b(?:(?:https?|ftp|file|mailto|news|nntp|telnet|gopher|wais|prospero|notes|callto|tel|sip|sips|onenote):|www\\.)[^\\s<>\"]+"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            guard var r = Range(m.range, in: s) else { return nil }
            while r.upperBound > r.lowerBound, ".,;:!?)'".contains(s[s.index(before: r.upperBound)]) {
                r = r.lowerBound..<s.index(before: r.upperBound)
            }
            return r
        }
    }

    /// `blurb`: the six arguments of the blurb (aboutBlurb).
    public static func about(licenseText: String, blurb: [String]) -> DialogLayout {
        var L = DialogLayout(client: size(319, 237), frames: [
            "IDC_ABOUT_ICON": CGRect(origin: map(11, 8, 20, 20).origin, size: CGSize(width: 32, height: 32)),
            "IDC_ABOUT_BLURB": map(45, 7, 268, 107), "IDC_ABOUT_COPYRIGHTS": map(46, 115, 267, 91),
            "IDC_ABOUT_LICENSE": map(46, 216, 50, 12), "IDOK": map(253, 216, 50, 12)])
        var r = L["IDC_ABOUT_LICENSE"]
        if r.height < bh { r.origin.y -= floor((bh - r.height) / 2) }
        r.size = CGSize(width: max(r.width, w(licenseText) + cbw), height: bh)
        L.frames["IDC_ABOUT_LICENSE"] = r
        resizeButtonHeight(&L, "IDOK")
        // EN_REQUESTRESIZE: the blurb gets the height of its text, the copyrights box moves and resizes by the same dy
        let dy = L["IDC_ABOUT_BLURB"].height - aboutBlurbHeight(blurb)
        L.move("IDC_ABOUT_BLURB", dh: -dy)
        L.move("IDC_ABOUT_COPYRIGHTS", dy: -dy, dh: dy)
        return L
    }

    // MARK: IDD_LICENSE, IDD_LOG (fixed templates)

    public static func license() -> DialogLayout {
        var L = DialogLayout(client: size(335, 213), frames: ["IDCANCEL": map(278, 192, 50, 12), "IDC_LICENSE_TEXT": map(7, 7, 321, 176)])
        resizeButtonHeight(&L, "IDCANCEL")
        return L
    }

    /// `shift`: ResizeDialogs() moves the log by the same amount as the main dialog (its client height − Y(326)).
    public static func log(shift: CGFloat = 0) -> DialogLayout {
        var L = DialogLayout(client: size(366, 326), frames: [
            "IDC_LOG_EDIT": map(0, 0, 366, 296), "IDC_LOG_CLEAR": map(192, 305, 50, 12),
            "IDC_LOG_SAVE": map(249, 305, 50, 12), "IDCANCEL": map(306, 305, 50, 12)])
        for id in ["IDCANCEL", "IDC_LOG_SAVE", "IDC_LOG_CLEAR"] { resizeButtonHeight(&L, id) }
        L.client.height += shift
        L.move("IDC_LOG_EDIT", dh: shift)
        for id in ["IDCANCEL", "IDC_LOG_SAVE", "IDC_LOG_CLEAR"] { L.move(id, dy: shift) }
        return L
    }

    // MARK: IDD_HASH (hash.c HashCallback)

    public static func hash(md5: String, sha1: String) -> DialogLayout {
        var L = DialogLayout(client: size(301, 110), frames: [
            "IDS_MD5": map(9, 10, 18, 8), "IDC_MD5": map(40, 9, 197, 12),
            "IDS_SHA1": map(9, 26, 20, 8), "IDC_SHA1": map(40, 25, 197, 12),
            "IDS_SHA256": map(9, 42, 27, 8), "IDC_SHA256": map(40, 41, 197, 22),
            "IDOK": map(243, 86, 50, 12),
            "IDS_SHA512": map(9, 69, 27, 8), "IDC_SHA512": map(40, 67, 197, 35)])
        let mono = WinFontMetrics.courierNew9
        let m = L["IDC_MD5"]
        let dw1 = CGFloat(mono.width(md5)) - m.width + 12
        let dh1 = CGFloat(mono.height) - m.height + 6
        L.move("IDC_SHA256", dw: dw1, dh: dh1)
        L.move("IDC_SHA512", dw: dw1, dh: dh1)
        let dw2 = CGFloat(mono.width(sha1)) - L["IDC_SHA1"].width + 12
        L.move("IDC_MD5", dw: dw2)
        L.move("IDC_SHA1", dw: dw2)
        resizeButtonHeight(&L, "IDOK")
        return L
    }

    // MARK: IDD_NEW_VERSION (stdlg.c NewVersionCallback)

    /// The rufus.rc template as is: NewVersionCallback only applies ResizeButtonHeight() to IDCANCEL.
    public static func newVersion() -> DialogLayout {
        var L = DialogLayout(client: size(384, 268), frames: [
            "IDCANCEL": map(167, 245, 50, 12), "IDC_RELEASE_NOTES": map(15, 77, 352, 88),
            "IDS_NEW_VERSION_NOTES_GRP": map(8, 63, 367, 111), "IDS_NEW_VERSION_AVAIL_TXT": map(10, 32, 366, 8),
            "IDC_YOUR_VERSION": map(10, 8, 366, 8), "IDC_LATEST_VERSION": map(10, 19, 366, 8),
            "IDC_WEBSITE": map(10, 49, 366, 9), "IDS_NEW_VERSION_DOWNLOAD_GRP": map(8, 177, 367, 58),
            "IDC_DOWNLOAD_URL": map(15, 191, 351, 11), "IDC_PROGRESS": map(15, 212, 270, 11),
            "IDC_DOWNLOAD": map(293, 212, 74, 11)])
        resizeButtonHeight(&L, "IDCANCEL")
        return L
    }

    // MARK: IDD_UPDATE_POLICY (stdlg.c PositionControls + EN_REQUESTRESIZE)

    public struct PolicyTexts: Sendable {
        public var frequencyLabel = "", betaLabel = "", checkNow = "", close = ""
        public var comboItems: [String] = []      // MSG_013, MSG_030(MSG_014), MSG_015, MSG_016, MSG_008, MSG_009
        public var policy: [String] = []          // MSG_179 … MSG_186
        public init() {}
    }
    static let policyIDs = ["IDI_ICON", "IDC_POLICY", "IDS_UPDATE_SETTINGS_GRP", "IDS_UPDATE_FREQUENCY_TXT", "IDC_UPDATE_FREQUENCY",
                            "IDS_INCLUDE_BETAS_TXT", "IDC_INCLUDE_BETAS", "IDS_CHECK_NOW_GRP", "IDC_CHECK_NOW", "IDCANCEL"]

    public static func updatePolicy(_ t: PolicyTexts) -> DialogLayout {
        var L = DialogLayout(client: size(287, 198), frames: [
            "IDI_ICON": CGRect(origin: map(11, 8, 20, 20).origin, size: CGSize(width: 32, height: 32)),
            "IDC_POLICY": map(45, 8, 236, 132), "IDS_UPDATE_SETTINGS_GRP": map(45, 145, 165, 46),
            "IDS_UPDATE_FREQUENCY_TXT": map(51, 158, 80, 10),
            "IDC_UPDATE_FREQUENCY": CGRect(origin: map(133, 158, 66, 12).origin, size: CGSize(width: map(133, 158, 66, 12).width, height: comboHeight)),
            "IDS_INCLUDE_BETAS_TXT": map(51, 173, 80, 10),
            "IDC_INCLUDE_BETAS": CGRect(origin: map(133, 173, 66, 30).origin, size: CGSize(width: map(133, 173, 66, 30).width, height: comboHeight)),
            "IDS_CHECK_NOW_GRP": map(210, 145, 71, 46), "IDC_CHECK_NOW": map(221, 158, 50, 11), "IDCANCEL": map(221, 173, 50, 11)])
        let ids = policyIDs
        var ow = L["IDS_UPDATE_FREQUENCY_TXT"].width
        var dw = max(w(t.frequencyLabel), w(t.betaLabel)) - ow
        if dw > 0 {
            L.client.width += dw
            for i in 1..<ids.count {
                L.move(ids[i], dx: (i < 5 && i != 4) ? 0 : dw, dw: (i >= 5 || i == 4) ? 0 : dw)
            }
        }
        ow = L["IDC_UPDATE_FREQUENCY"].width
        dw = (t.comboItems.map { w($0) }.max() ?? 0) - (ow - ddw)
        if dw > 0 {
            L.client.width += dw
            for i in 1..<ids.count where i != 3 && i != 5 {
                L.move(ids[i], dx: i < 7 ? 0 : dw, dw: i >= 7 ? 0 : dw)
            }
        }
        ow = L["IDC_CHECK_NOW"].width
        dw = max(w(t.checkNow) - ow + cbw, w(t.close) - ow + cbw)
        if dw > 0 {
            L.client.width += dw
            for i in 1..<ids.count where !(2...6).contains(i) { L.move(ids[i], dw: dw) }
        }
        for id in ["IDC_CHECK_NOW", "IDCANCEL"] { var r = L[id]; r.size.height = ddbh; L.frames[id] = r }
        // EN_REQUESTRESIZE: the rich edit takes the height of its content plus its border
        let p = L["IDC_POLICY"]
        let content = policyTextHeight(t.policy, width: p.width - 2 - cxVScroll - 2)
        let dy = p.height - (content + 6)
        L.client.height -= dy
        L.move("IDC_POLICY", dh: -dy)
        for id in ids[2...] { L.move(id, dy: -dy) }
        return L
    }

    /// One displayed line of a rich edit: its runs and its height.
    public struct RichRun: Sendable, Equatable {
        public let text: String; public let bold: Bool
        public let fs: Int                       // \fsN, half points
        public var big: Bool { fs >= 20 }
        public init(text: String, bold: Bool, fs: Int) { self.text = text; self.bold = bold; self.fs = fs }
    }
    public struct RichLine: Sendable { public var runs: [RichRun]; public var height: Int }
    /// A hard line and the character format of its line break (or of the end of the text).
    public struct RichHardLine: Sendable { public var runs: [RichRun]; public var endBold: Bool; public var endFS: Int }

    /// Height of the update policy rich text (license.h update_policy).
    public static func policyTextHeight(_ msgs: [String], width: CGFloat) -> CGFloat {
        CGFloat(policyLines(msgs, width: width).reduce(0) { $0 + $1.height })
    }

    /// update_policy (license.h); the eight %s are lmprintf(MSG_179…MSG_186 | MSG_RTF).
    public static let updatePolicyRTF = "{\\rtf1\\ansi{\\fonttbl{\\f0\\fnil\\fcharset0 Microsoft Sans Serif;}}\n"
        + "\\fs16\\b %s\\b0\\line\n"
        + "%s\\par\n"
        + "\\fs20\u{2022}\\fs16  %s\\par\n"
        + "\\fs20\u{2022}\\fs16  %s\\par\n"
        + "\\fs20\u{2022}\\fs16  %s\\line\n"
        + "\\line\n"
        + "%s\\line\n\\line\n"
        + "\\b %s\\b0\\line\n"
        + "%s\\line\n"
        + "}"

    /// The hard lines (\line, \par) of a small RTF document as runs: \b, \b0, \fs16/\fs20; CR/LF ignored, a
    /// control word's delimiting space consumed, destination groups ({\fonttbl…}) skipped, bidi marks dropped.
    public static func rtfLines(_ rtf: String) -> [[RichRun]] { rtfHardLines(rtf).map(\.runs) }

    public static func rtfHardLines(_ rtf: String) -> [RichHardLine] {
        var lines: [RichHardLine] = [], cur: [RichRun] = []
        var bold = false, fs = 24, text = ""
        var skipDepth = 0, depth = 0
        func flushRun() {
            if !text.isEmpty { cur.append(RichRun(text: text, bold: bold, fs: fs)) }
            text = ""
        }
        let c = Array(rtf)
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == "{" {
                depth += 1
                if skipDepth == 0, i + 1 < c.count, c[i + 1] == "\\", String(c[(i + 2)...].prefix(7)) == "fonttbl" { skipDepth = depth }
                i += 1; continue
            }
            if ch == "}" { if skipDepth == depth { skipDepth = 0 }; depth -= 1; i += 1; continue }
            if skipDepth > 0 { i += 1; continue }
            if ch == "\n" || ch == "\r" { i += 1; continue }
            if ch == "\\", i + 1 < c.count {
                let n = c[i + 1]
                if !n.isLetter {
                    if n == "\\" || n == "{" || n == "}" { text.append(n) }
                    i += 2; continue
                }
                var j = i + 1, word = ""
                while j < c.count, c[j].isASCII, c[j].isLetter { word.append(c[j]); j += 1 }
                var num = ""
                if j < c.count, c[j] == "-" { num.append("-"); j += 1 }
                while j < c.count, c[j].isASCII, c[j].isNumber { num.append(c[j]); j += 1 }
                if j < c.count, c[j] == " " { j += 1 }
                i = j
                let param = Int(num)
                switch word {
                case "b": flushRun(); bold = (param ?? 1) != 0
                case "fs": flushRun(); fs = param ?? 24
                case "line", "par": flushRun(); lines.append(RichHardLine(runs: cur, endBold: bold, endFS: fs)); cur = []
                default: break
                }
                continue
            }
            if !("\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}".contains(ch)) { text.append(ch) }
            i += 1
        }
        // The text after the last break is a line too (an empty one after a trailing \line)
        flushRun()
        lines.append(RichHardLine(runs: cur, endBold: bold, endFS: fs))
        return lines
    }

    /// The update policy rich text laid out: Microsoft Sans Serif \fs16 with \fs20 bullets, bold runs synthesized
    /// (+1 px per character), word wrapped to `width`, each line as high as its tallest font.
    public static func policyLines(_ msgs: [String], width: CGFloat) -> [RichLine] {
        guard msgs.count >= 8 else { return [] }
        let m8 = WinFontMetrics.msSansSerif8, m10 = WinFontMetrics.msSansSerif10
        let h8 = WinFontMetrics.lineHeight(.msSansSerif, ppem: m8.ppem), h10 = WinFontMetrics.lineHeight(.msSansSerif, ppem: m10.ppem)
        typealias Run = RichRun
        func runWidth(_ r: Run) -> Int { (r.big ? m10 : m8).width(r.text) + (r.bold ? r.text.count : 0) }
        var rtf = updatePolicyRTF
        for m in msgs.prefix(8) { if let r = rtf.range(of: "%s") { rtf.replaceSubrange(r, with: m) } }
        let hard = rtfLines(rtf)
        var out: [RichLine] = []
        for line in hard {
            var words: [Run] = []
            for r in line {
                var cur = ""
                for ch in r.text {
                    cur.append(ch)
                    if ch == " " { words.append(Run(text: cur, bold: r.bold, fs: r.fs)); cur = "" }
                }
                if !cur.isEmpty { words.append(Run(text: cur, bold: r.bold, fs: r.fs)) }
            }
            if words.isEmpty { out.append(RichLine(runs: [], height: h8)); continue }
            var cur: [Run] = [], x = 0
            func flush() {
                let big = cur.contains { $0.big }
                out.append(RichLine(runs: cur, height: big ? h10 : h8))
                cur = []; x = 0
            }
            for wd in words {
                let visible = runWidth(Run(text: wd.text.trimmingCharacters(in: .whitespaces), bold: wd.bold, fs: wd.fs))
                if !cur.isEmpty && x + visible > Int(width) { flush() }
                cur.append(wd); x += runWidth(wd)
            }
            flush()
        }
        return out
    }
}
