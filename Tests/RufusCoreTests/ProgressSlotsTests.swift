import Foundation
import Testing
@testable import RufusCore

/// Slot layouts computed by hand from ui.c InitProgress (see the spec table §3B.1).
@Suite struct ProgressSlotsTests {
    typealias O = RufusOp
    func ends(_ s: ProgressSlots) -> [Float] { s.slotEnd.map { ($0 * 100).rounded() / 100 } }

    func winISO(fs: FileSystemType, size: UInt64 = 16_000_000_000, quick: Bool = true, bad: Bool = false, wue: Bool = false) -> ProgressInit {
        var p = ProgressInit()
        p.bootType = .image; p.selectionDefault = .image; p.imgIsISO = true; p.imgHasWindows = true
        p.fileSystem = fs.rawValue; p.diskSize = size; p.quickFormat = quick; p.badBlocks = bad; p.hasUnattend = wue
        return p
    }

    @Test func windowsFAT32Quick() {
        let s = ProgressSlots(winISO(fs: .fat32))
        // ANALYZE 0–1, ZERO 1–2, PART 2–3, CREATE_FS 3–8, FIX_MBR 8–9, FILE_COPY 9–98, FINALIZE 98–100
        #expect(ends(s) == [0, 1, 1, 2, 3, 3, 8, 9, 98, 98, 100, 100])
    }

    @Test func windowsLargeFAT32UsesFormatSlot() {
        let s = ProgressSlots(winISO(fs: .fat32, size: 64_000_000_000))
        // FORMAT and FILE_COPY share the remainder: 3–50, 51–98
        #expect(ends(s) == [0, 1, 1, 2, 3, 50, 50, 51, 98, 98, 100, 100])
    }

    @Test func windowsWithWUEPatch() {
        let s = ProgressSlots(winISO(fs: .fat32, wue: true))
        #expect(ends(s) == [0, 1, 1, 2, 3, 3, 8, 9, 53.5, 98, 100, 100])
    }

    @Test func windowsNTFS() {
        let s = ProgressSlots(winISO(fs: .ntfs))
        #expect(ends(s) == [0, 1, 1, 2, 3, 3, 15, 16, 97, 97, 100, 100])
    }

    @Test func windowsBadBlocks() {
        let s = ProgressSlots(winISO(fs: .fat32, bad: true))
        #expect(ends(s) == [0, 1, 45.5, 46.5, 47.5, 47.5, 52.5, 53.5, 98, 98, 100, 100])
    }

    @Test func nonBootableScaled() {
        var p = ProgressInit()
        p.fileSystem = FileSystemType.fat32.rawValue; p.diskSize = 16_000_000_000
        let s = ProgressSlots(p)
        #expect(ends(s) == [0, 9.09, 9.09, 18.18, 27.27, 27.27, 72.73, 81.82, 81.82, 81.82, 100, 100])
        var e = ProgressInit(); e.fileSystem = FileSystemType.exfat.rawValue
        #expect(ends(ProgressSlots(e)) == [0, 6.25, 6.25, 12.5, 18.75, 18.75, 81.25, 87.5, 87.5, 87.5, 100, 100])
    }

    @Test func onlyFormatAndUpdate() {
        var p = ProgressInit(); p.onlyFormat = true
        var s = ProgressSlots(p)
        #expect(ends(s) == [0, 0, 0, 0, 0, 100, 100, 100, 100, 100, 100, 100])
        #expect(s.update(op: O.format.rawValue, percent: 50) == 32767)
        #expect(s.update(op: O.analyzeMBR.rawValue, percent: -1) == nil)   // 0 slots: ignored
        #expect(s.update(op: O.format.rawValue, percent: 100) == maxProgress)
    }

    @Test func discreteAdvance() {
        var s = ProgressSlots(winISO(fs: .fat32))
        #expect(s.update(op: O.analyzeMBR.rawValue, percent: -1) == Int(1.0 / 100 * Float(maxProgress)))
        // Create FS: 5 steps of 1 % each starting at 3 %
        _ = s.update(op: O.createFS.rawValue, percent: -1)
        #expect(s.update(op: O.createFS.rawValue, percent: -1) == Int(5.0 / 100 * Float(maxProgress)))
        // A negative percent on an analog slot is rejected
        #expect(s.update(op: O.fileCopy.rawValue, percent: -1) == nil)
    }

    @Test func progressInfoText() {
        var pi = ProgressInfo()
        pi.initialize(now: 1000, total: 1000, noAltMode: false)
        let size: (UInt64) -> String = { rufusSize($0, fakeUnits: false, units: ["bytes", "KB", "MB", "GB", "TB", "PB"]) }
        var o = pi.update(now: 1300, processed: 427, total: 1000, mode: .percent, hasMessage: true, sizeString: size)
        #expect(o.text == "42.7%")
        o = pi.update(now: 1600, processed: 500, total: 1000, mode: .speed, hasMessage: true, sizeString: size)
        #expect(o.text == "---")       // less than 1 s of samples
        o = pi.update(now: 1900, processed: 600, total: 1000, mode: .eta, hasMessage: true, sizeString: size)
        #expect(o.text == "-:--:--")   // first 3 s
        var na = ProgressInfo()
        na.initialize(now: 0, total: 100, noAltMode: true)
        #expect(na.update(now: 500, processed: 10, total: 100, mode: .eta, hasMessage: true, sizeString: size).text == "10.0%")
    }

    /// The 10:17:18 crash: ldlinux.sys (44646 bytes) then ldlinux.bss (512 bytes) in one session, the second one first
    /// reported with processed < the previous count. C wraps the uint64_t arithmetic; Swift trapped in barUpdate.
    @Test func progressInfoWrapsLikeC() {
        let size: (UInt64) -> String = { "\($0) B" }
        var pi = ProgressInfo()
        pi.initialize(now: 1000, total: 44646, noAltMode: false)
        _ = pi.update(now: 1200, processed: 20000, total: 44646, mode: .speed, hasMessage: true, sizeString: size)
        _ = pi.update(now: 1400, processed: 44646, total: 44646, mode: .speed, hasMessage: true, sizeString: size)
        // Second download, no OP_INIT: processed goes backwards (howmuch wraps)
        let o = pi.update(now: 1600, processed: 512, total: 512, mode: .speed, hasMessage: true, sizeString: size)
        #expect(o.percent == 100)
        _ = pi.update(now: 1800, processed: 512, total: 512, mode: .eta, hasMessage: true, sizeString: size)
        // ...and a long run of samples on top of the wrapped history (speed: dlquant * 1000 wraps too)
        for t in 0..<100 { _ = pi.update(now: 2000 + UInt64(t) * 200, processed: 512 + UInt64(t) * 1000, total: 0, mode: .speed,
                                         hasMessage: true, sizeString: size) }
        // Unknown length (Content-Length -1 → total 0): processed > total makes total follow the count
        var u = ProgressInfo()
        u.initialize(now: 0, total: 0, noAltMode: false)
        #expect(u.update(now: 300, processed: 4096, total: 0, mode: .eta, hasMessage: true, sizeString: size).percent == 100)
        // A zero time delta (start_time = now - 1, then the clock not moving or stepping back)
        var z = ProgressInfo()
        z.initialize(now: 5000, total: 100, noAltMode: false)
        _ = z.update(now: 4999, processed: 10, total: 100, mode: .speed, hasMessage: true, sizeString: size)
        _ = z.update(now: 4000, processed: 20, total: 100, mode: .eta, hasMessage: true, sizeString: size)
        _ = z.update(now: 4000, processed: 0, total: 100, mode: .speed, hasMessage: true, sizeString: size)
        // A second download after OP_INIT starts from scratch
        pi.initialize(now: 90000, total: 0, noAltMode: false)
        #expect(pi.update(now: 90300, processed: 256, total: 512, mode: .percent, hasMessage: true, force: true, sizeString: size).text == "50.0%")
    }
}
