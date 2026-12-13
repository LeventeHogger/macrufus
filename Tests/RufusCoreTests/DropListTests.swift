import CoreGraphics
import Testing
@testable import RufusCore

@Suite struct DropListTests {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let control = CGRect(x: 100, y: 600, width: 201, height: 23)

    @Test func opensBelowAtControlWidth() {
        let p = DropList.place(control: control, droppedWidth: 0, count: 3, itemHeight: 15, workArea: screen, rtl: false)
        #expect(p.frame == CGRect(x: 100, y: 600 - 47, width: 201, height: 47))
        #expect(p.visible == 3 && !p.above)
    }

    @Test func droppedWidthOnlyWidens() {
        let wide = DropList.place(control: control, droppedWidth: 320, count: 2, itemHeight: 15, workArea: screen, rtl: false)
        #expect(wide.frame.minX == 100 && wide.frame.width == 320)
        let narrow = DropList.place(control: control, droppedWidth: 50, count: 2, itemHeight: 15, workArea: screen, rtl: false)
        #expect(narrow.frame.width == 201)
        // Mirrored: right edges aligned
        let right = control.offsetBy(dx: 400, dy: 0)
        let rtl = DropList.place(control: right, droppedWidth: 320, count: 2, itemHeight: 15, workArea: screen, rtl: true)
        #expect(rtl.frame.maxX == right.maxX && rtl.frame.width == 320)
    }

    @Test func atMostThirtyItems() {
        let p = DropList.place(control: CGRect(x: 0, y: 880, width: 100, height: 20), droppedWidth: 0, count: 40, itemHeight: 15,
                               workArea: CGRect(x: 0, y: 0, width: 1440, height: 2000), rtl: false)
        #expect(p.visible == 30 && p.frame.height == 452)
    }

    @Test func opensAboveWhenNoRoomBelow() {
        let low = CGRect(x: 100, y: 40, width: 201, height: 23)
        let p = DropList.place(control: low, droppedWidth: 0, count: 5, itemHeight: 15, workArea: screen, rtl: false)
        #expect(p.above && p.frame.minY == low.maxY && p.visible == 5)
        // Neither side fits: the larger one, whole items only
        let tiny = CGRect(x: 0, y: 0, width: 400, height: 200)
        let q = DropList.place(control: CGRect(x: 0, y: 60, width: 100, height: 20), droppedWidth: 0, count: 30, itemHeight: 15,
                               workArea: tiny, rtl: false)
        #expect(q.above && q.visible == 7 && q.frame.maxY <= tiny.maxY)
    }

    @Test func staysOnScreenHorizontally() {
        let p = DropList.place(control: CGRect(x: 1300, y: 600, width: 100, height: 23), droppedWidth: 300, count: 2, itemHeight: 15,
                               workArea: screen, rtl: false)
        #expect(p.frame.maxX == screen.maxX)
    }

    @Test func scrolling() {
        #expect(DropList.initialTop(selected: 35, count: 40, visible: 30) == 10)
        #expect(DropList.initialTop(selected: 2, count: 40, visible: 30) == 2)
        #expect(DropList.initialTop(selected: -1, count: 5, visible: 5) == 0)
        #expect(DropList.top(showing: 31, top: 0, count: 40, visible: 30) == 2)
        #expect(DropList.top(showing: 1, top: 5, count: 40, visible: 30) == 1)
        #expect(DropList.top(showing: 10, top: 5, count: 40, visible: 30) == 5)
    }

    @Test func keyboard() {
        #expect(DropList.move(.down, from: 0, count: 3, page: 3) == 1)
        #expect(DropList.move(.down, from: 2, count: 3, page: 3) == 2)
        #expect(DropList.move(.up, from: 0, count: 3, page: 3) == 0)
        #expect(DropList.move(.down, from: -1, count: 3, page: 3) == 0)
        #expect(DropList.move(.end, from: 0, count: 3, page: 3) == 2)
        #expect(DropList.move(.home, from: 2, count: 3, page: 3) == 0)
        #expect(DropList.move(.pageDown, from: 0, count: 40, page: 30) == 29)
        #expect(DropList.move(.pageUp, from: 35, count: 40, page: 30) == 6)
        #expect(DropList.move(.down, from: 0, count: 0, page: 1) == -1)
    }

    @Test func typeAheadCyclesFromTheCurrentItem() {
        let items = ["FAT", "FAT32", "NTFS", "UDF", "exFAT"]
        #expect(DropList.typeAhead("f", items: items, from: 0) == 1)
        #expect(DropList.typeAhead("F", items: items, from: 1) == 0)
        #expect(DropList.typeAhead("e", items: items, from: 2) == 4)
        #expect(DropList.typeAhead("x", items: items, from: 2) == nil)
    }

    @Test func hitTestAndScrollBar() {
        #expect(DropList.item(atY: 16, top: 3, count: 40, visible: 30, itemHeight: 15) == 4)
        #expect(DropList.item(atY: 451, top: 0, count: 40, visible: 30, itemHeight: 15) == nil)
        let bar = DropList.scrollBar(in: CGRect(x: 0, y: 0, width: 17, height: 450), top: 10, count: 40, visible: 30)
        #expect(bar.upArrow.height == 17 && bar.track == CGRect(x: 0, y: 17, width: 17, height: 416))
        #expect(bar.thumb.height == 312 && bar.thumb.maxY == bar.track.maxY)
        #expect(DropList.top(forThumbAt: bar.thumb.minY, bar: bar, count: 40, visible: 30) == 10)
    }

    /// The wheel over a closed combo (Rufus 4.16 in Windows 11: one item per notch, focus unchanged)
    @Test func wheelNotches() {
        var w = DropList.Wheel()
        #expect(w.steps(deltaY: -0.3, precise: false, began: false, momentum: false) == -1)    // accelerated or not, one
        #expect(w.steps(deltaY: 4, precise: false, began: false, momentum: false) == 1)
        #expect(w.steps(deltaY: 0, precise: false, began: false, momentum: false) == 0)
        // Trackpad: 16 points a notch, the remainder kept until the next gesture
        #expect(w.steps(deltaY: 10, precise: true, began: true, momentum: false) == 0)
        #expect(w.steps(deltaY: 10, precise: true, began: false, momentum: false) == 1)
        #expect(w.steps(deltaY: 40, precise: true, began: false, momentum: false) == 2)
        #expect(w.steps(deltaY: 100, precise: true, began: false, momentum: true) == 0)
        #expect(w.steps(deltaY: -15, precise: true, began: true, momentum: false) == 0)
        #expect(w.steps(deltaY: -2, precise: true, began: false, momentum: false) == -1)
    }
}
