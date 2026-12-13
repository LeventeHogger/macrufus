import Foundation
import Testing
@testable import RufusCore

/// Expected values from the $LogFile of 1, 8 and 64 GB volumes that Windows 11 (build 26300) formatted with FormatEx,
/// mounted and dismounted cleanly.
@Suite struct FormatExNTFSLogFileTests {
    @Test func sequenceBits() {
        #expect(FormatExNTFS.logSequenceBits(logFileBytes: 5_013_504) == 44)
        #expect(FormatExNTFS.logSequenceBits(logFileBytes: 14_417_920) == 43)
        #expect(FormatExNTFS.logSequenceBits(logFileBytes: 67_108_864) == 40)
    }

    /// The restart pages are Windows' bytes but for the LSNs and the open count.
    @Test func restartPagesAreWindows() {
        let f = FormatExNTFS.logFileStart(logFileBytes: 5_013_504, openCount: 0xEE94_0C82)
        // Windows' restart area (current LSN 0x2027f0, oldest LSN 0x2027e3)
        var w = FormatExNTFS.hex("525354521e00090000000000000000000010000000100000300001000100070000000000000000000000000000000000f0272000000000000100ffff000002002c000000e000400000804c00000000007000000030004000820c94ee0000000000000000000000000000000000000000e327200000000000f027200000000000ffffffff0000000000000000080000004e005400460053")
        w += [UInt8](repeating: 0, count: 4096 - w.count)
        for k in 1...8 { w[k * 512 - 2] = 7 }
        let noop: UInt64 = 2 << 20 | UInt64(19 * 4096 + 0x40) >> 3, restart = noop + (0x30 + 0x38) / 8
        FormatEx.put64(&w, 0x30, restart); FormatEx.put64(&w, 0x70, noop); FormatEx.put64(&w, 0x78, restart)
        #expect(Array(f[0..<4096]) == w)
        w[0x1E] = 6
        for k in 1...8 { w[k * 512 - 2] = 6 }
        #expect(Array(f[4096..<8192]) == w)
    }

    /// The tail copies hold the Noop record and the checkpoint the restart area points at.
    @Test func tailCopiesHoldTheCheckpoint() {
        let size: UInt64 = 67_108_864
        let f = FormatExNTFS.logFileStart(logFileBytes: size, openCount: 1)
        #expect(f.count == 16384)
        func page(_ k: Int) -> [UInt8] {
            var p = Array(f[(k * 4096)..<((k + 1) * 4096)])
            #expect(Array(p.prefix(4)) == Array("RCRD".utf8))
            FormatExNTFS.unprotect(&p, usaOffset: 0x28)
            return p
        }
        let base: UInt64 = 2 << 24, noop = base | UInt64(19 * 4096 + 0x40) >> 3, restart = noop + 13
        let p2 = page(2), p3 = page(3)
        for p in [p2, p3] {
            #expect(FormatExNTFS.get64(p, 0x08) == 19 * 4096)
            #expect(FormatExNTFS.get64(p, 0x40) == noop && FormatExNTFS.get32(p, 0x60) == 1)
            #expect(FormatExNTFS.get64(p, 0x98) == base && FormatExNTFS.get64(p, 0xA0) == noop)
        }
        #expect(FormatExNTFS.get64(p2, 0x20) == restart && FormatExNTFS.get16(p2, 0x18) == 0x148)
        #expect(FormatExNTFS.get64(p2, 0xA8) == restart && FormatExNTFS.get32(p2, 0xC8) == 2)
        #expect(FormatExNTFS.get64(p2, 0xE0) == noop && FormatExNTFS.get64(p2, 0x120) == base)
        #expect(FormatExNTFS.get64(p3, 0x20) == noop && FormatExNTFS.get16(p3, 0x18) == 0xA8)
        #expect(p3[0xA8..<0x148].allSatisfy { $0 == 0 })
        var r = Array(f[0..<4096])
        FormatExNTFS.unprotect(&r, usaOffset: 0x1E)
        #expect(FormatExNTFS.get64(r, 0x30) == restart && FormatExNTFS.get64(r, 0x78) == restart)
        #expect(FormatExNTFS.get64(r, 0x70) == noop)
        #expect(FormatExNTFS.get32(r, 0x40) == 40 && FormatExNTFS.get64(r, 0x48) == size)
    }
}
