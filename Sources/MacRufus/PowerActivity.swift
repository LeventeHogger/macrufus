import AppKit
import RufusCore

/// MacRufus deviation (Rufus takes no power request): while a format, a drive image save or a hash runs, the app
/// declares a user-initiated activity that disables idle system sleep and App Nap, which would otherwise slow the
/// progress updates and the helper's pipe down to a crawl. The helper holds its own assertion (SleepAssertion).
extension AppController {
    func updatePowerActivity() {
        let running = busy == .format || busy == .save || busy == .hash
        if running && powerActivity == nil {
            powerActivity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                                  reason: "MacRufus operation in progress")
        } else if !running, let a = powerActivity {
            ProcessInfo.processInfo.endActivity(a)
            powerActivity = nil
        }
    }

    /// Logs a sleep or a wake that still happens during an operation (the lid closed, a forced sleep).
    func installSleepWakeLog() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let c = AppController.shared, c.powerActivity != nil else { return }
                c.uprintf("WARNING: The Mac is going to sleep while an operation is in progress")
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard let c = AppController.shared, c.powerActivity != nil else { return }
                c.uprintf("The Mac woke up from sleep during the operation")
            }
        }
    }
}
