import Foundation
import CoreGraphics

// Geometry of the Rufus main dialog, computed exactly like ui.c does at run time:
// GetBasicControlsWidth, GetMainButtonsWidth, GetHalfDropwdownWidth, GetFullWidth, PositionMainControls,
// AdjustForLowDPI (100 % scale), SetSectionHeaders, ToggleAdvancedDeviceOptions/FormatOptions, ToggleImageOptions.
//
// Units: Windows pixels at 100 % DPI = macOS points. The dialog template is IDD_DIALOG (rufus.rc:33-83) in dialog
// units; Segoe UI 9 pt at 96 DPI has dialog base units 7 × 15, so x px = MulDiv(x, 7, 4), y px = MulDiv(y, 15, 8).

public enum MainControl: String, CaseIterable, Sendable {
    case driveHeader, deviceLabel, deviceCombo, saveButton
    case bootLabel, bootCombo, hashButton, selectButton
    case imageOptionLabel, imageOptionCombo, persistenceSlider, persistenceSize, persistenceUnits
    case partitionLabel, partitionCombo, targetLabel, targetCombo, csmHelp
    case advDeviceToggle, listUSBHDD, oldBIOSFixes, uefiValidation
    case formatHeader, labelLabel, labelEdit, fsLabel, fsCombo, clusterLabel, clusterCombo
    case advFormatToggle, quickFormat, extendedLabel, badBlocks, passesCombo
    case statusHeader, progress, multiToolbar, startButton, closeButton, statusBar
}

public enum LayoutFont: Sendable { case normal, header, status }

/// The texts whose extents drive the widths (already localized, buttons upper-cased).
public struct LayoutTexts: Sendable {
    public var select = "SELECT", start = "START", close = "CLOSE"
    public var cancel = "Cancel"                 // lmprintf(MSG_007), measured as is (not upper-cased)
    public var downloadUpper = "DOWNLOAD"        // MSG_040 upper-cased
    public var sfd = RufusConst.sfdName
    public var clusterDefaultLabels: [String] = []   // MSG_030 around every ClusterSizeLabel[1…17]
    public var targets: [String] = []                // MSG_031…MSG_033
    public var passes: [String] = []                 // the 5 pass labels
    public var badBlocks = ""                        // IDC_BAD_BLOCKS
    public var nonBootable = ""                      // MSG_279
    public var imageChoose = ""                      // MSG_281(MSG_280)
    public var imageOptions: [String] = []           // MSG_117, MSG_118
    public var fullWidthCheckboxes: [String] = []    // list USB HDD, old BIOS, UEFI validation, quick, extended label
    public var headers: [String] = ["", "", ""]      // with the two trailing spaces
    public var advDeviceToggle = ""                  // current toggle texts
    public var advFormatToggle = ""
    public init() {}
}

public struct LayoutMetrics: Sendable {
    public var cx: Int = 7, cy: Int = 15             // dialog base units
    public var ddh: CGFloat = 23                     // combo box height
    public var sbw: CGFloat = 23                     // 1-icon toolbar ideal width (16 px icon + 7 px padding)
    public var multiToolbarWidth: CGFloat = 4 * 23 + 3 * 8
    public var statusBarHeight: CGFloat = 22
    public var toggleIconWidth: CGFloat = 16
    public var toggleExtra: CGFloat = 7 + 6          // toolbar padding + text spacing of a TBSTYLE_LIST button
    public var lowDPI = true                         // AdjustForLowDPI applies below 130 % scale
    public init() {}
}

public struct MainLayout: Sendable {
    public var frames: [MainControl: CGRect] = [:]
    public var clientSize = CGSize.zero
    /// y of the separator line of each section header (section_vpos)
    public var sectionLineY: [CGFloat] = [0, 0, 0]
    public var fw: CGFloat = 0, hw: CGFloat = 0, bw: CGFloat = 0, bsw: CGFloat = 0, mw: CGFloat = 0
    public var sw: CGFloat = 0, ssw: CGFloat = 0, cbw: CGFloat = 0, ddw: CGFloat = 0, sbw: CGFloat = 0
    public var advancedDeviceSectionHeight: CGFloat = 0, advancedFormatSectionHeight: CGFloat = 0, rowHeight: CGFloat = 0

    static func mulDiv(_ a: Int, _ b: Int, _ c: Int) -> Int { WinFontMetrics.mulDiv(a, b, c) }

    public init() {}

    /// TogglePersistenceControls (ui.c:682-711): with the units dropdown shown, the size edit makes room for it.
    public func persistenceSizeFrame(display: Bool) -> CGRect {
        guard var r = frames[.persistenceSize] else { return .zero }
        if display, let u = frames[.persistenceUnits] { r.size.width -= u.width + ssw }
        return r
    }

    /// Computes the whole layout. `measure` returns GetTextExtentPoint32 of a string in the given font.
    public static func compute(texts t: LayoutTexts, metrics m: LayoutMetrics, advancedDevice: Bool, advancedFormat: Bool,
                               imageOptionRow: Bool, measure: (String, LayoutFont) -> CGSize) -> MainLayout {
        var L = MainLayout()
        func X(_ v: Int) -> CGFloat { CGFloat(mulDiv(v, m.cx, 4)) }
        func Y(_ v: Int) -> CGFloat { CGFloat(mulDiv(v, m.cy, 8)) }
        func w(_ s: String) -> CGFloat { ceil(measure(s, .normal).width) }

        // GetBasicControlsWidth
        let cbw = CGFloat(mulDiv(10, m.cx, 4)), ddw = CGFloat(mulDiv(13, m.cx, 4))
        let mw = X(8)
        let sw = X(128) - X(8 + 96)
        let ssw = X(210) - X(8 + 196)
        let tw = X(226) - X(128 + 96)
        let sbw = m.sbw
        // GetMainButtonsWidth
        var bw = X(180 + 45) - X(180)
        bw = max(bw, w(t.select) + floor(3 * cbw / 2))
        bw = max(bw, w(t.start) + cbw, w(t.close) + cbw)
        bw = max(bw, w(t.cancel) + cbw)
        bw = max(bw, w(t.downloadUpper) + floor(3 * cbw / 2))
        // GetHalfDropwdownWidth
        var hw = X(8 + 96) - X(8) - ddw
        hw = max(hw, w(t.sfd))
        for s in t.clusterDefaultLabels { hw = max(hw, w(s)) }
        for s in t.targets { hw = max(hw, w(s)) }
        for s in t.passes { hw = max(hw, w(s)) }
        hw = max(hw, w(t.badBlocks) - sw)
        hw += ddw
        // GetFullWidth
        var bsw = X(8 + 148) - X(8)
        bsw = max(bsw, w(t.nonBootable) + ddw, w(t.imageChoose) + ddw)
        var fw = X(8 + 216) - X(8) - ddw
        for s in t.imageOptions { fw = max(fw, w(s)) }
        for s in t.fullWidthCheckboxes { fw = max(fw, w(s)) }
        fw += ddw
        fw = max(fw, 2 * hw + sw)
        bw = max(bw, floor((fw - 2 * ssw - sw) / 4))
        bw = max(bw, floor((bsw + sbw - sw) / 3))
        bw = max(bw, floor(hw / 2) - ssw)
        hw = max(hw, 2 * bw + ssw)
        fw = max(fw, 2 * hw + sw)
        bsw = max(bsw, fw - bw - 2 * ssw - sbw)

        let ddh = m.ddh, ddbh = m.ddh + 2

        // Template rows (top, bottom in px) and low-DPI row offsets (adjust_dpi_ids)
        let ddy: CGFloat = m.lowDPI ? 4 : 0
        func fudge(_ row: Int) -> CGFloat {
            guard m.lowDPI, row >= 0 else { return 0 }
            return ddy * CGFloat(row + 1) + (row >= 12 ? 1 : 0)
        }
        // Sections and shifts
        let adh = (Y(139 + 10) - Y(119)) + (m.lowDPI ? 3 * ddy : 0)
        let afh = (Y(241 + 10) - Y(221)) + (m.lowDPI ? 3 * ddy + 1 : 0)
        let rh = Y(43) - Y(21)
        let shiftDev: CGFloat = advancedDevice ? 0 : -adh
        let shiftFmt: CGFloat = advancedFormat ? 0 : -afh
        let shiftImg: CGFloat = imageOptionRow ? 0 : -rh

        // Which shifts apply to a control (advanced_device_move_ids, advanced_format_move_ids, image_option_move_ids)
        func y(_ dlu: Int, row: Int, dev: Bool = false, fmt: Bool = false, img: Bool = false) -> CGFloat {
            Y(dlu) + fudge(row) + (dev ? shiftDev : 0) + (fmt ? shiftFmt : 0) + (img ? shiftImg : 0)
        }
        func h(_ dlu: Int, _ hd: Int) -> CGFloat { Y(dlu + hd) - Y(dlu) }
        var f: [MainControl: CGRect] = [:]

        // Section headers: resized to the text (+2 spaces) in the header font
        let hs = t.headers.map { measure($0, .header) }
        f[.driveHeader] = CGRect(x: mw, y: Y(6), width: ceil(hs[0].width), height: ceil(hs[0].height))
        // Drive properties
        f[.deviceLabel] = CGRect(x: mw, y: y(21, row: 0), width: fw, height: h(21, 8))
        f[.deviceCombo] = CGRect(x: mw, y: y(30, row: 0), width: advancedDevice ? fw - ssw - sbw : fw, height: ddh)
        f[.saveButton] = CGRect(x: mw + fw - sbw, y: y(30, row: 0), width: sbw, height: ddbh)
        f[.bootLabel] = CGRect(x: mw, y: y(43, row: 1), width: fw, height: h(43, 8))
        f[.bootCombo] = CGRect(x: mw, y: y(52, row: 1), width: bsw, height: ddh)
        f[.hashButton] = CGRect(x: mw + bsw + ssw, y: y(52, row: 1), width: sbw, height: ddbh)
        f[.selectButton] = CGRect(x: mw + fw - bw, y: y(52, row: 1), width: bw, height: ddbh)
        f[.imageOptionLabel] = CGRect(x: mw, y: y(65, row: 2), width: fw, height: h(65, 8))
        f[.imageOptionCombo] = CGRect(x: mw, y: y(74, row: 2), width: fw, height: ddh)
        // ui.c:429-448 (the size edit got the dropdown height at ui.c:331-334; the units dropdown keeps its width)
        f[.persistenceSlider] = CGRect(x: mw, y: y(76, row: 2), width: bsw, height: h(76, 8))
        let unitsW = X(200 + 24) - X(200)
        f[.persistenceUnits] = CGRect(x: mw + fw - unitsW, y: y(74, row: 2), width: unitsW, height: ddh)
        f[.persistenceSize] = CGRect(x: mw + bsw + ssw, y: y(74, row: 2), width: fw - bsw - ssw, height: ddh)
        f[.partitionLabel] = CGRect(x: mw, y: y(87, row: 3, img: true), width: hw + sw, height: h(87, 8))
        f[.partitionCombo] = CGRect(x: mw, y: y(96, row: 3, img: true), width: hw, height: ddh)
        f[.targetLabel] = CGRect(x: mw + hw + sw, y: y(87, row: 3, img: true), width: hw, height: h(87, 8))
        f[.targetCombo] = CGRect(x: mw + hw + sw, y: y(96, row: 3, img: true), width: hw, height: ddh)
        f[.csmHelp] = CGRect(x: mw + fw + tw, y: y(97, row: 3, img: true), width: sbw, height: h(97, 15))
        let toggleDX: CGFloat = -4
        f[.advDeviceToggle] = CGRect(x: mw + toggleDX, y: y(109, row: 4, img: true),
                                     width: m.toggleIconWidth + m.toggleExtra + w(t.advDeviceToggle), height: h(109, 10))
        f[.listUSBHDD] = CGRect(x: mw, y: y(119, row: 5, dev: true, img: true), width: fw, height: h(119, 10))
        f[.oldBIOSFixes] = CGRect(x: mw, y: y(129, row: 6, dev: true, img: true), width: fw, height: h(129, 10))
        f[.uefiValidation] = CGRect(x: mw, y: y(139, row: 7, dev: true, img: true), width: fw, height: h(139, 10))
        // Format options
        let fmtHeaderY = y(152, row: 8, dev: true, img: true)
        f[.formatHeader] = CGRect(x: mw, y: fmtHeaderY, width: ceil(hs[1].width), height: ceil(hs[1].height))
        f[.labelLabel] = CGRect(x: mw, y: y(167, row: 9, dev: true, img: true), width: fw, height: h(167, 8))
        f[.labelEdit] = CGRect(x: mw, y: y(176, row: 9, dev: true, img: true), width: fw, height: ddh)
        f[.fsLabel] = CGRect(x: mw, y: y(189, row: 10, dev: true, img: true), width: X(8 + 96) - X(8), height: h(189, 8))
        f[.fsCombo] = CGRect(x: mw, y: y(198, row: 10, dev: true, img: true), width: hw, height: ddh)
        f[.clusterLabel] = CGRect(x: mw + hw + sw, y: y(189, row: 10, dev: true, img: true), width: hw, height: h(189, 8))
        f[.clusterCombo] = CGRect(x: mw + hw + sw, y: y(198, row: 10, dev: true, img: true), width: hw, height: ddh)
        f[.advFormatToggle] = CGRect(x: mw + toggleDX, y: y(211, row: 11, dev: true, img: true),
                                     width: m.toggleIconWidth + m.toggleExtra + w(t.advFormatToggle), height: h(211, 10))
        f[.quickFormat] = CGRect(x: mw, y: y(221, row: 12, dev: true, img: true), width: fw, height: h(221, 10))
        f[.extendedLabel] = CGRect(x: mw, y: y(231, row: 13, dev: true, img: true), width: fw, height: h(231, 10))
        f[.badBlocks] = CGRect(x: mw, y: y(241, row: 14, dev: true, img: true), width: hw + sw, height: h(241, 10))
        f[.passesCombo] = CGRect(x: mw + hw + sw, y: y(241, row: 14, dev: true, img: true), width: hw, height: ddh)
        // Status
        let stHeaderY = y(254, row: 15, dev: true, fmt: true, img: true)
        f[.statusHeader] = CGRect(x: mw, y: stHeaderY, width: ceil(hs[2].width), height: ceil(hs[2].height))
        f[.progress] = CGRect(x: mw, y: y(273, row: 16, dev: true, fmt: true, img: true), width: fw, height: ddh)
        let btnY = y(294, row: 17, dev: true, fmt: true, img: true)
        f[.multiToolbar] = CGRect(x: mw, y: btnY, width: m.multiToolbarWidth, height: ddbh)
        f[.startButton] = CGRect(x: mw + fw - 2 * bw - ssw, y: btnY, width: bw, height: ddbh)
        f[.closeButton] = CGRect(x: mw + fw - bw, y: btnY, width: bw, height: ddbh)

        let clientH = Y(326) + (m.lowDPI ? fudge(17) + 2 * ddy : 0) + shiftDev + shiftFmt + shiftImg
        let clientW = fw + 2 * mw
        f[.statusBar] = CGRect(x: 0, y: clientH - m.statusBarHeight, width: clientW, height: m.statusBarHeight)

        L.frames = f
        L.clientSize = CGSize(width: clientW, height: clientH)
        L.sectionLineY = [Y(6) + floor(2 * ceil(hs[0].height) / 3),
                          fmtHeaderY + floor(2 * ceil(hs[1].height) / 3),
                          stHeaderY + floor(2 * ceil(hs[2].height) / 3)]
        L.fw = fw; L.hw = hw; L.bw = bw; L.bsw = bsw; L.mw = mw; L.sw = sw; L.ssw = ssw; L.cbw = cbw; L.ddw = ddw; L.sbw = sbw
        L.advancedDeviceSectionHeight = adh; L.advancedFormatSectionHeight = afh; L.rowHeight = rh
        return L
    }
}

extension LayoutTexts {
    /// The texts of the main dialog in the current language, as GetMainButtonsWidth / GetHalfDropwdownWidth /
    /// GetFullWidth / SetSectionHeaders measure them.
    public static func make(loc: Localization, ui: RufusUI) -> LayoutTexts {
        func t(_ id: String) -> String { loc.control("IDD_DIALOG", id) ?? id }
        var x = LayoutTexts()
        x.select = t("IDC_SELECT").uppercased()
        x.start = t("IDC_START").uppercased()
        x.close = t("IDCANCEL").uppercased()   // measured once, at init
        x.cancel = loc.msg(7)
        x.downloadUpper = loc.msg(40).uppercased()
        x.clusterDefaultLabels = ui.clusterSizeLabels().dropFirst().map { loc.msg(30, .s($0)) }
        x.targets = (31...33).map { loc.msg($0) }
        x.passes = ui.passesCombo.items.map(\.text)
        x.badBlocks = t("IDC_BAD_BLOCKS")
        x.nonBootable = loc.msg(279)
        x.imageChoose = loc.msg(281, .s(loc.msg(280)))
        x.imageOptions = [loc.msg(117), loc.msg(118)]
        x.fullWidthCheckboxes = ["IDC_LIST_USB_HDD", "IDC_OLD_BIOS_FIXES", "IDC_UEFI_MEDIA_VALIDATION", "IDC_QUICK_FORMAT",
                                 "IDC_EXTENDED_LABEL"].map(t)
        x.headers = ["IDS_DRIVE_PROPERTIES_TXT", "IDS_FORMAT_OPTIONS_TXT", "IDS_STATUS_TXT"].map { t($0) + "  " }
        x.advDeviceToggle = loc.msg(ui.advancedModeDevice ? 122 : 121, .s(loc.msg(119)))
        x.advFormatToggle = loc.msg(ui.advancedModeFormat ? 122 : 121, .s(loc.msg(120)))
        return x
    }

    /// GetTextExtentPoint32 with the Windows fonts of the main dialog.
    public static func winMeasure(dialogFont: WinFont) -> (String, LayoutFont) -> CGSize {
        { s, f in
            switch f {
            case .header: return WinFontMetrics.segoeUISemibold14.extent(s)
            case .status: return WinFontMetrics.segoeUI9.extent(s)
            case .normal: return WinFontMetrics.of(dialogFont).extent(s)
            }
        }
    }
}
