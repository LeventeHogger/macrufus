import Foundation
import Testing
@testable import RufusCore

@Suite struct SleepAssertionTests {
    /// The helper holds a PreventUserIdleSystemSleep assertion for the length of a job, and drops it after.
    @Test func heldWhileTheOperationRuns() {
        let name = "MacRufus test \(UUID().uuidString)"
        do {
            let a = SleepAssertion(reason: name)
            #expect(a.held)
            #expect(SleepAssertion.heldByThisProcess().contains(name))
            a.release()
            #expect(!a.held)
            #expect(!SleepAssertion.heldByThisProcess().contains(name))
        }
        do {
            _ = SleepAssertion(reason: name)        // released when it goes away (a thrown error)
        }
        #expect(!SleepAssertion.heldByThisProcess().contains(name))
    }
}
