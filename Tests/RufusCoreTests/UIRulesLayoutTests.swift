import Foundation
import CoreGraphics
import Testing
@testable import RufusCore

@Suite struct UIRulesLayoutTests {
    // 6 px per character, 15 px line height: short texts never widen the template
    static func measure(_ s: String, _ f: LayoutFont) -> CGSize {
        CGSize(width: CGFloat(s.count) * (f == .header ? 9 : 6), height: f == .header ? 25 : 15)
    }

    @Test func templateSizeWithShortTexts() {
        var t = LayoutTexts()
        t.headers = ["Drive Properties  ", "Format Options  ", "Status  "]
        let l = MainLayout.compute(texts: t, metrics: LayoutMetrics(), advancedDevice: false, advancedFormat: false,
                                   imageOptionRow: false, measure: Self.measure)
        #expect(l.mw == 14)
        // template fw = X(224) - X(8) = 378, but bw >= (bsw + sbw - sw) / 3 = 80 → hw = 2bw + ssw = 171 → fw = 2hw + sw = 384
        #expect(l.bw == 80 && l.hw == 171)
        #expect(l.fw == 384)
        #expect(l.clientSize.width == 412)
        #expect(abs(l.frames[.closeButton]!.maxX - 398) < 0.001, "\(l.frames[.closeButton]!.maxX - 398)")
        #expect(l.frames[.startButton]!.maxX + l.ssw == l.frames[.closeButton]!.minX)
        // Collapsed sections move the status block up by exactly the section heights
        let open = MainLayout.compute(texts: t, metrics: LayoutMetrics(), advancedDevice: true, advancedFormat: true,
                                      imageOptionRow: true, measure: Self.measure)
        let dy = open.frames[.progress]!.minY - l.frames[.progress]!.minY
        #expect(dy == l.advancedDeviceSectionHeight + l.advancedFormatSectionHeight + l.rowHeight)
        #expect(open.clientSize.height - l.clientSize.height == dy)
        // The device combo shrinks to make room for the save button when advanced device options are shown
        #expect(open.frames[.deviceCombo]!.width == open.fw - open.ssw - open.sbw)
        // Persistence row (ui.c:429-448, 682-711): slider under the boot combo, edit beside it, 42 px units at the right
        let f = open.frames
        #expect(f[.persistenceSlider]! == CGRect(x: open.mw, y: f[.imageOptionCombo]!.minY + 4, width: open.bsw, height: 15))
        #expect(f[.persistenceUnits]!.width == 42 && f[.persistenceUnits]!.maxX == open.mw + open.fw)
        #expect(f[.persistenceSize]!.minX == open.mw + open.bsw + open.ssw && f[.persistenceSize]!.maxX == open.mw + open.fw)
        #expect(f[.persistenceSize]!.height == f[.deviceCombo]!.height)
        #expect(open.persistenceSizeFrame(display: true).maxX + open.ssw == f[.persistenceUnits]!.minX)
    }

    @Test func longTextsWidenTheWindow() {
        var t = LayoutTexts()
        t.headers = ["A  ", "B  ", "C  "]
        t.fullWidthCheckboxes = [String(repeating: "x", count: 80)]   // 480 px
        let l = MainLayout.compute(texts: t, metrics: LayoutMetrics(), advancedDevice: false, advancedFormat: false,
                                   imageOptionRow: false, measure: Self.measure)
        #expect(l.fw == 480 + l.ddw)
        #expect(l.hw * 2 + l.sw <= l.fw)
        #expect(l.frames[.targetCombo]!.maxX <= l.mw + l.fw)
    }
}
