import Foundation

/// How a run of the privileged helper ended, for the GUI's UM_FORMAT_COMPLETED.
public enum HelperExit: Sendable, Equatable {
    /// The helper reported its Rufus error code (0 on success) in its `done` message.
    case done(UInt32)
    /// The user cancelled the administrator prompt: the helper never started.
    case authorizationCancelled
    /// The helper ended without a code: its exit status and standard error.
    case failed(status: Int32, stderr: String)
}
