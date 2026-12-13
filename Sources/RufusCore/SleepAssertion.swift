import Foundation
import IOKit.pwr_mgt

/// MacRufus deviation: Rufus takes no power request (there is no SetThreadExecutionState in its sources). macOS
/// idle sleep, which does not count disk I/O as activity, would otherwise suspend a write, a bad blocks check or a
/// hash that runs for longer than the sleep timer, and leave the drive half written. While an operation runs, a
/// PreventUserIdleSystemSleep assertion keeps the Mac awake; the display may still sleep.
public final class SleepAssertion {
    private var id: IOPMAssertionID = 0
    public private(set) var held = false

    public init(reason: String) {
        held = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess
    }

    public func release() {
        guard held else { return }
        IOPMAssertionRelease(id)
        held = false
    }

    deinit { release() }

    /// The names of the assertions this process holds (for tests and `pmset -g assertions`)
    public static func heldByThisProcess() -> [String] {
        var dict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&dict) == kIOReturnSuccess, let d = dict?.takeRetainedValue() as? [NSNumber: [[String: Any]]],
              let mine = d[NSNumber(value: getpid())] else { return [] }
        return mine.compactMap { $0[kIOPMAssertionNameKey] as? String }
    }
}
