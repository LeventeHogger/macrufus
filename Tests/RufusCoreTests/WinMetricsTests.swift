import Foundation
import CoreGraphics
import Testing
@testable import RufusCore

/// Geometry against the rufus.rc templates (dialog units) mapped with the Segoe UI 9 pt base units, and the
/// text-extent rules of ui.c / stdlg.c / hash.c evaluated with the GDI metrics of the Windows fonts.
@Suite struct WinMetricsTests {
    static let file = Localization.loadFile()

    @Test func segoeMetrics() {
        let m = WinFontMetrics.segoeUI9
        // GdiGetCharDimensions: "A…Za…z" = 347 px → (347 / 26 + 1) / 2 = 7; tmHeight = VDMX 12 + 3
        #expect(m.baseUnits.cx == 7 && m.baseUnits.cy == 15)
        #expect(m.ascent == 12 && m.descent == 3)
        #expect(m.width("DOWNLOAD") == 68)
        #expect(m.width("SELECT") == 39)
        #expect(WinFontMetrics.segoeUISemibold14.width("Drive Properties  ") == 148)
        #expect(WinFontMetrics.segoeUISemibold14.height == 25)
        // Courier New 9 pt: 7 px per character
        #expect(WinFontMetrics.courierNew9.width(String(repeating: "f", count: 32)) == 224)
        // Thai keeps Segoe UI Symbol, everything else Segoe UI; both have the same Latin metrics
        #expect(WinFontMetrics.dialogFont(locale: "th-TH") == .segoeUISymbol9)
        #expect(WinFontMetrics.segoeUISymbol9.baseUnits.cx == 7)
        // Characters outside the Segoe UI cmap come from the linked fonts or are one em wide
        #expect(m.width("中文") == 24)
        #expect(m.width("ő") > 0 && m.width("ש") > 0)
    }

    @Test func arabicShaping() {
        let m = WinFontMetrics.segoeUI9
        let word = "\u{0628}\u{0628}\u{0628}"     // beh beh beh: initial, medial, final forms
        let isolated = 3 * m.advance(Unicode.Scalar(0xFE8F)!)
        let shaped = m.advance(Unicode.Scalar(0xFE91)!) + m.advance(Unicode.Scalar(0xFE92)!) + m.advance(Unicode.Scalar(0xFE90)!)
        #expect(m.width(word) == shaped)
        #expect(shaped != isolated)
        // lam + alef ligature replaces two letters
        #expect(m.width("\u{0644}\u{0627}") == m.advance(Unicode.Scalar(0xFEFB)!))
    }

    @Test func mapDialogRect() {
        // MapDialogRect rounds each edge (MulDiv), so widths come from the mapped edges
        #expect(RufusDialogLayout.map(148, 53, 50, 14) == CGRect(x: 259, y: 99, width: 88, height: 27))
        #expect(RufusDialogLayout.size(232, 326) == CGSize(width: 406, height: 611))
        #expect(RufusDialogLayout.cbw == 18 && RufusDialogLayout.ddw == 23)
        // bh = max(Y(12) of IDC_SAVE = 23, ddbh = 23 + 2)
        #expect(RufusDialogLayout.bh == 25)
    }

    @Test func wordWrap() {
        let m = WinFontMetrics.segoeUI9
        let lines = m.wrap("aaa bbb ccc", width: m.width("aaa bbb"))
        #expect(lines == ["aaa bbb", "ccc"])
        #expect(m.wrap("x\ny", width: 100).count == 2)
        #expect(m.wrap("&Abort", width: 100) == ["Abort"])
        #expect(m.calcRect("one\ntwo\nthree", width: 300).height == 45)
    }

    func layout(_ code: String, device: Bool = false, format: Bool = false, image: Bool = false) -> MainLayout {
        let loc = Localization(file: Self.file, code: code)
        var ui = RufusUI(loc: loc)
        ui.advancedModeDevice = device; ui.advancedModeFormat = format
        return MainLayout.compute(texts: LayoutTexts.make(loc: loc, ui: ui), metrics: LayoutMetrics(), advancedDevice: device,
                                  advancedFormat: format, imageOptionRow: image,
                                  measure: LayoutTexts.winMeasure(dialogFont: WinFontMetrics.dialogFont(locale: code)))
    }

    @Test func mainDialogPerLanguage() {
        // Height: Y(326) = 611 + low-DPI fudge 4 * 18 + 1 + 2 * 4 = 692, minus the collapsed sections
        // (Y(149) - Y(119) + 12 = 68, Y(251) - Y(221) + 13 = 70, image row Y(43) - Y(21) = 42) = 512
        let expected: [String: CGFloat] = ["en-US": 472, "hu-HU": 492, "de-DE": 472, "ar-SA": 412]
        for (code, w) in expected {
            let l = layout(code)
            #expect(l.clientSize == CGSize(width: w, height: 512), "\(code): \(l.clientSize)")
            #expect(l.clientSize.width == l.fw + 2 * l.mw)
        }
        let open = layout("en-US", device: true, format: true, image: true)
        #expect(open.clientSize.height == 692)
        // Rows: Y(dlu) plus the 4 px per row fudge of AdjustForLowDPI
        #expect(open.frames[.deviceLabel]!.minY == CGFloat(39 + 4))        // Y(21) row 0
        #expect(open.frames[.deviceCombo]!.minY == CGFloat(56 + 4))        // Y(30)
        #expect(open.frames[.bootCombo]!.minY == CGFloat(98 + 8))          // Y(52) row 1
        #expect(open.frames[.listUSBHDD]!.minY == CGFloat(223 + 24))       // Y(119) row 5
        #expect(open.frames[.quickFormat]!.minY == CGFloat(414 + 52 + 1))  // Y(221) row 12 (+1 from row 12 on)
        #expect(open.mw == 14)
        // Main buttons: right aligned, ssw apart, ddbh high
        let c = open.frames[.closeButton]!, s = open.frames[.startButton]!
        #expect(c.maxX == open.mw + open.fw && s.maxX + open.ssw == c.minX && c.height == 25)
    }

    @Test func notificationDialog() {
        // One short line: no growth beyond the 8 px margin rule
        let one = RufusDialogLayout.notification(text: "Hello", buttons: .ok, moreInfo: nil, dontDisplayAgain: false)
        // 263 × 73 DLU = 460 × 137; the hidden check box (19 px) is taken out of the height
        #expect(one.client == CGSize(width: 460, height: 137 - 19))
        #expect(one["IDNO"] == CGRect(x: 359, y: 99 - 19, width: 87, height: 25))
        #expect(one.hidden.contains("IDYES") && one.hidden.contains("IDABORT") && one.hidden.contains("IDC_MORE_INFO"))
        // Four lines of text: the text box grows by (4 × 15 − 38 + 8)
        let four = RufusDialogLayout.notification(text: "a\nb\nc\nd", buttons: .yesNo, moreInfo: "More information", dontDisplayAgain: true)
        let dh: CGFloat = 60 - 38 + 8
        #expect(four.client.height == 137 + dh)
        #expect(four["IDC_NOTIFICATION_TEXT"].height == 38 + dh)
        #expect(four["IDC_STATIC"].height == 64 + dh)
        #expect(four["IDC_NOTIFICATION_LINE"] == RufusDialogLayout.map(0, 0, 263, 35))   // stdlg.c moves IDC_SELECTION_LINE
        #expect(four["IDC_MORE_INFO"].width == max(133, CGFloat(WinFontMetrics.segoeUI9.width("More information")) + 18))
        #expect(!four.hidden.contains("IDYES") && four.hidden.contains("IDABORT"))
    }

    @Test func selectionDialog() {
        var s = RufusDialogLayout.SelectionInput(text: "Question", choices: ["One", "Two", "Three", "Four"])
        let l = RufusDialogLayout.selection(s)
        // 4 choices: two more rows of 13 DLU than the 312 × 71 template
        let rows = RufusDialogLayout.map(35, 18 + 13 * 3, 269, 10).minY - RufusDialogLayout.map(35, 31, 269, 10).minY
        #expect(l.client == CGSize(width: 546, height: 133 + rows))
        #expect(l["IDOK"].height == 25 && l["IDOK"].minY == 99 - 1 + rows)
        // A long choice widens the dialog by (text − (TEXT width − ddw)) + ddw
        s.choices = [String(repeating: "W", count: 60)]
        let wide = RufusDialogLayout.selection(s)
        let mw = CGFloat(WinFontMetrics.segoeUI9.width(s.choices[0]))
        #expect(wide.client.width == 546 + (mw - (471 - 23)) + 23)
        // The silent option row folds away
        var w = RufusDialogLayout.SelectionInput(text: "Q", choices: ["a", "b", "c", "d"])
        w.editionIndex = 3; w.editions = ["Pro", "Home"]; w.silentShown = false
        let folded = RufusDialogLayout.selection(w)
        w.silentShown = true
        let shown = RufusDialogLayout.selection(w)
        #expect(shown.client.height - folded.client.height == 24)
        #expect(folded.hidden.contains("IDC_SELECTION_CHOICE3") && folded.hidden.contains("IDC_SELECTION_EDITION"))
        #expect(shown["IDC_SELECTION_EDITION"].width == CGFloat(WinFontMetrics.segoeUI9.width("Home")) + 17 + 8 + 8)
    }

    /// MSG_176 with RTF control words (hu-HU): two more lines; EN_REQUESTRESIZE grows the blurb and shrinks the
    /// copyrights box by the same amount; only the URLs are links.
    @Test func aboutBlurbRTF() {
        let loc = Localization(file: LocalizationTests.file, code: "hu-HU")
        let m176 = loc.msgRTF(176)
        #expect(m176.contains("\\line"))
        let args = [loc.msgRTF(174), loc.msgRTF(175, .i(4), .i(16), .i(2445)), RufusDialogLayout.aboutCopyright,
                    m176, loc.msgRTF(177), loc.msgRTF(178)]
        let lines = RufusDialogLayout.aboutBlurbLines(args)
        #expect(lines.count == 14)
        let text = lines.map { $0.runs.map(\.text).joined() }
        #expect(text[6] == "Magyar fordítás:")
        #expect(text[7].hasPrefix("• Csizmadia Gábor <mailto:"))
        #expect(!text.joined().contains("\\"))
        #expect(lines[0].runs.first?.bold == true && lines[13].runs.first?.bold == true && lines[1].runs.first?.bold == false)
        #expect(RufusDialogLayout.aboutBlurbHeight(args) == CGFloat(202))
        let a = RufusDialogLayout.about(licenseText: "Licenc", blurb: args)
        #expect(a["IDC_ABOUT_BLURB"].height == 202)
        #expect(a["IDC_ABOUT_COPYRIGHTS"].maxY == RufusDialogLayout.map(46, 115, 267, 91).maxY)
        let en = RufusDialogLayout.about(licenseText: "Licenc", blurb: ["a", "b", "c", "d", "e", "f"])
        #expect(a["IDC_ABOUT_COPYRIGHTS"].minY - en["IDC_ABOUT_COPYRIGHTS"].minY == 30)
        // Links: the URL only, not the brackets
        let s = text[7]
        let urls = RufusDialogLayout.autoURLRanges(s).map { String(s[$0]) }
        #expect(urls == ["mailto:gabor.csizmadia@hotmail.hu"])
        let t2 = "see https://rufus.ie. Or (www.x.org)"
        #expect(RufusDialogLayout.autoURLRanges(t2).map { String(t2[$0]) } == ["https://rufus.ie", "www.x.org"])
        // RTL: \rtlch … \ltrch around the translated text, dropped by the parser
        let ar = Localization(file: LocalizationTests.file, code: "ar-SA")
        #expect(ar.msgRTF(177).hasPrefix("\\rtlch") && ar.msgRTF(177).hasSuffix("\\ltrch"))
        let arLines = RufusDialogLayout.rtfLines(RufusDialogLayout.aboutBlurb([ar.msgRTF(174), "v", "c", ar.msgRTF(176), ar.msgRTF(177), ar.msgRTF(178)]))
        #expect(!arLines.flatMap { $0 }.map(\.text).joined().contains("rtlch"))
    }

    @Test func fixedDialogs() {
        let en = ["Rufus - The Reliable USB Formatting Utility", "Version 4.16 (Build 2445)", RufusDialogLayout.aboutCopyright,
                  "Translation:", "Report bugs or request enhancements at:", "Additional Copyrights:"]
        let a = RufusDialogLayout.about(licenseText: "License", blurb: en)
        #expect(a.client == CGSize(width: 558, height: 444))
        // Blurb: 17 + 9 × 15 + 3 + 17 = 172 px; the copyrights box takes the rest, its bottom stays
        #expect(RufusDialogLayout.aboutBlurbHeight(en) == 172)
        #expect(a["IDC_ABOUT_BLURB"].height == 172)
        #expect(a["IDC_ABOUT_COPYRIGHTS"].maxY == RufusDialogLayout.map(46, 115, 267, 91).maxY)
        #expect(RufusDialogLayout.license().client == CGSize(width: 586, height: 399))
        let log = RufusDialogLayout.log(shift: -99)
        #expect(log.client == CGSize(width: 641, height: 611 - 99))
        #expect(log["IDCANCEL"].maxX == RufusDialogLayout.map(306, 305, 50, 12).maxX)
    }

    @Test func hashDialog() {
        let h = RufusDialogLayout.hash(md5: String(repeating: "0", count: 32), sha1: String(repeating: "0", count: 40))
        #expect(h.client == CGSize(width: 527, height: 206))
        // MD5/SHA1 fields: 40 × 7 + 12; SHA256/SHA512: 32 × 7 + 12 wide, 15 − 22 + 6 shorter
        #expect(h["IDC_MD5"].width == 292 && h["IDC_SHA1"].width == 292)
        #expect(h["IDC_SHA256"].width == 236 && h["IDC_SHA256"].height == 41 - 1)
        #expect(h["IDC_SHA512"].height == 64)
    }

    @Test func policyRTF() {
        let lines = RufusDialogLayout.rtfLines("{\\rtf1{\\fonttbl{\\f0 X;}}\n\\fs16\\b A\\b0\\line\nb \\b c\\b0 . d\\line\n\\fs20\u{2022}\\fs16  e\\line\n}")
        #expect(lines.count == 4)
        #expect(lines[0] == [RufusDialogLayout.RichRun(text: "A", bold: true, fs: 16)])
        #expect(lines[1].map(\.text) == ["b ", "c", ". d"] && lines[1][1].bold)
        #expect(lines[2] == [RufusDialogLayout.RichRun(text: "\u{2022}", bold: false, fs: 20), RufusDialogLayout.RichRun(text: " e", bold: false, fs: 16)])
        #expect(lines[3].isEmpty)
    }

    @Test func updatePolicyDialog() {
        let loc = Localization(file: Self.file, code: "en-US")
        let t = { (id: String) in loc.control("IDD_UPDATE_POLICY", id) ?? id }
        var p = RufusDialogLayout.PolicyTexts()
        p.frequencyLabel = t("IDS_UPDATE_FREQUENCY_TXT"); p.betaLabel = t("IDS_INCLUDE_BETAS_TXT")
        p.checkNow = t("IDC_CHECK_NOW"); p.close = t("IDCANCEL")
        p.comboItems = [loc.msg(13), loc.msg(30, .s(loc.msg(14))), loc.msg(15), loc.msg(16), loc.msg(8), loc.msg(9)]
        p.policy = (179...186).map { loc.msg($0) }
        let l = RufusDialogLayout.updatePolicy(p)
        // Width: the template 287 DLU = 502 px unless a label or combo entry is wider
        #expect(l.client.width >= 502)
        #expect(l["IDC_POLICY"].height == RufusDialogLayout.policyTextHeight(p.policy, width: l["IDC_POLICY"].width - 21) + 6)
        #expect(l["IDCANCEL"].height == 25 && l["IDC_CHECK_NOW"].height == 25)
        #expect(l["IDS_UPDATE_SETTINGS_GRP"].maxY + RufusDialogLayout.map(0, 191, 0, 7).height == l.client.height)
    }
}
