import Foundation
import DiskArbitration
import os
import RufusCore

/// The equivalent of Rufus locking the drive, in two parts:
/// - a mount approval dissenter keeps macOS from auto-mounting the target's partitions while we work on it (our own
///   `diskutil mount` calls are let through by flipping `allow` around them); it also covers disks that macOS
///   synthesizes on top of the target (the APFS container of a DD image), whose BSD names are not the target's;
/// - a DiskArbitration claim on the whole disk keeps macOS from showing "The disk you attached was not readable by
///   this computer" each time the rewritten partitions appear without a file system yet (a claimed disk never counts
///   as unreadable). Windows shows nothing while Rufus works. The claim is Rufus' exclusive lock: when another process
///   holds the disk, it is retried like GetPhysicalHandle() retries (drive.c), and the operation fails if it never
///   comes.
final class MountGuard {
    nonisolated(unsafe) static var targetPrefix = ""
    nonisolated(unsafe) static var allow = false
    private let lock = NSLock()
    private var session: DASession?
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var disk: DADisk?
    private var approvalRegistered = false
    private var released = false
    private let control: HelperControl
    /// When a disk of the target last appeared, and when DiskArbitration last went idle (it decides whether a unit is
    /// unreadable on the same quiet pass that reports idle).
    private var lastAppeared: Date?
    private var lastIdle: Date?

    /// DARegisterIdleCallback(): exported by DiskArbitration (`diskutil activity` shows its events), not in its
    /// public headers. Without it `release()` waits its full timeout when partitions appeared.
    private typealias IdleCallback = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias RegisterIdle = @convention(c) (DASession, IdleCallback, UnsafeMutableRawPointer?) -> Void

    /// `log show --predicate 'subsystem == "io.github.leventehogger.macrufus"'`: system log only, Rufus' log is unchanged
    fileprivate static let log = Logger(subsystem: "io.github.leventehogger.macrufus", category: "MountGuard")

    /// rufus.h DRIVE_ACCESS_TIMEOUT / DRIVE_ACCESS_RETRIES
    static let accessTimeout: TimeInterval = 15
    static let accessRetries = 150
    /// Bound of every wait on the guard's run loop thread
    private static let runLoopTimeout: DispatchTimeInterval = .seconds(5)

    private static let approval: DADiskMountApprovalCallback = { disk, _ in
        guard ours(disk), !MountGuard.allow else { return nil }
        return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnBusy),
                                                        "MacRufus: write in progress" as CFString))
    }

    /// The target, its partitions, and the disks macOS synthesizes on them (an APFS container's physical store is a
    /// partition of the target).
    private static func ours(_ disk: DADisk) -> Bool {
        guard let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }) else { return false }
        let p = MountGuard.targetPrefix
        if VolumeCleanup.isOnDisk(bsd, p) { return true }
        return !p.isEmpty && RufusDevices.physicalWholeDisk(ofBSD: bsd) == p
    }

    /// The outcome of one DADiskClaim(): nil while DiskArbitration has not answered.
    private final class ClaimResult: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var refusal: UInt32?
    }

    /// Starts the guard and claims the disk. Throws RUFUS_ERROR(ERROR_OPEN_FAILED) when the claim is refused or not
    /// granted within DRIVE_ACCESS_TIMEOUT (another process holds the disk), RUFUS_ERROR(ERROR_CANCELLED) when the
    /// user cancels while it waits.
    init(wholeDisk: String, e: RufusEmitter) throws {
        MountGuard.targetPrefix = wholeDisk
        control = e.control
        let ready = DispatchSemaphore(value: 0)
        thread = Thread { [weak self] in
            guard let self, let s = DASessionCreate(kCFAllocatorDefault) else { ready.signal(); return }
            let me = Unmanaged.passUnretained(self).toOpaque()
            self.lock.lock()
            self.session = s
            self.runLoop = CFRunLoopGetCurrent()
            self.approvalRegistered = true
            self.disk = DADiskCreateFromBSDName(kCFAllocatorDefault, s, wholeDisk)
            self.lock.unlock()
            DARegisterDiskMountApprovalCallback(s, nil, MountGuard.approval, nil)
            DARegisterDiskAppearedCallback(s, nil, { disk, ctx in
                guard MountGuard.ours(disk), let ctx else { return }
                let g = Unmanaged<MountGuard>.fromOpaque(ctx).takeUnretainedValue()
                g.lock.lock(); g.lastAppeared = Date(); g.lock.unlock()
            }, me)
            // The target itself going away (unplugged, ejected): the job ends with ERROR_DEVICE_NOT_CONNECTED
            DARegisterDiskDisappearedCallback(s, nil, { disk, ctx in
                guard let ctx, DADiskGetBSDName(disk).map({ String(cString: $0) }) == MountGuard.targetPrefix else { return }
                let g = Unmanaged<MountGuard>.fromOpaque(ctx).takeUnretainedValue()
                MountGuard.log.error("the target disappeared")
                TargetIdentity.markGone()
                g.control.requestCancel()
            }, me)
            if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "DARegisterIdleCallback") {
                unsafeBitCast(sym, to: RegisterIdle.self)(s, { ctx in
                    guard let ctx else { return }
                    let g = Unmanaged<MountGuard>.fromOpaque(ctx).takeUnretainedValue()
                    g.lock.lock(); g.lastIdle = Date(); g.lock.unlock()
                }, me)
            }
            DASessionScheduleWithRunLoop(s, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            ready.signal()
            CFRunLoopRun()
        }
        thread?.start()
        guard ready.wait(timeout: .now() + MountGuard.runLoopTimeout) == .success, disk != nil else {
            e.log("Could not open /dev/\(wholeDisk): DiskArbitration is not available")
            release(settle: false)
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "DiskArbitration")
        }
        do { try claim(wholeDisk, e: e) } catch {
            release(settle: false)
            throw error
        }
    }

    /// GetPhysicalHandle() (drive.c:155-206): DRIVE_ACCESS_RETRIES attempts over DRIVE_ACCESS_TIMEOUT, then
    /// "Could not lock access" and ERROR_OPEN_FAILED (format.c:1508). A refused claim means that another process
    /// holds the disk (the sharing violation of CreateFile/FSCTL_LOCK_VOLUME).
    private func claim(_ wholeDisk: String, e: RufusEmitter) throws {
        let deadline = Date().addingTimeInterval(MountGuard.accessTimeout)
        let pause = UInt32(MountGuard.accessTimeout / Double(MountGuard.accessRetries) * 1_000_000)
        var first = true
        var why = "the claim was not granted in time"
        while true {
            let r = ClaimResult()
            let ctx = Unmanaged.passRetained(r).toOpaque()
            onRunLoop { [self] in
                guard let d = self.disk else { Unmanaged<ClaimResult>.fromOpaque(ctx).release(); r.done.signal(); return }
                // Another process asking for the disk is refused while we write; the callback says when we hold it
                DADiskClaim(d, DADiskClaimOptions(kDADiskClaimOptionDefault), { _, _ in
                    Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(kDAReturnBusy),
                                                             "MacRufus: write in progress" as CFString))
                }, nil, { disk, dissenter, ctx in
                    guard let ctx else { return }
                    let r = Unmanaged<ClaimResult>.fromOpaque(ctx).takeRetainedValue()
                    let bsd = DADiskGetBSDName(disk).map { String(cString: $0) } ?? "?"
                    if let dissenter {
                        r.refusal = UInt32(bitPattern: DADissenterGetStatus(dissenter))
                        MountGuard.log.error("claim of \(bsd, privacy: .public) refused: 0x\(String(r.refusal!, radix: 16), privacy: .public)")
                    } else {
                        MountGuard.log.notice("claimed \(bsd, privacy: .public)")
                    }
                    r.done.signal()
                }, ctx)
            }
            // The answer, until the deadline (the user may cancel meanwhile)
            var answered = false
            while !answered && Date() < deadline && !e.cancelled {
                answered = r.done.wait(timeout: .now() + .milliseconds(100)) == .success
            }
            if answered && r.refusal == nil {
                return
            }
            if let code = r.refusal {
                why = "it is in use by another process (0x\(String(code, radix: 16)))"
            }
            if e.cancelled || Date() >= deadline {
                if !answered {
                    // A claim granted after we gave up must not stay behind
                    onRunLoop { [self] in if let d = self.disk { DADiskUnclaim(d) } }
                }
                break
            }
            if first {
                e.log("Waiting for access on /dev/\(wholeDisk)...")
                first = false
            }
            usleep(pause)
        }
        if e.cancelled { throw OperationCancelled() }
        e.log("Could not lock access to /dev/\(wholeDisk): \(why)")
        throw RufusFailure(RufusError.rufus(RufusError.openFailed), "drive lock")
    }

    /// Runs `body` on the guard's run loop and waits for it, at most runLoopTimeout. False when it did not run in time.
    @discardableResult
    private func onRunLoop(_ body: @escaping () -> Void) -> Bool {
        lock.lock(); let r = runLoop; lock.unlock()
        guard let rl = r else { return false }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { body(); done.signal() }
        CFRunLoopWakeUp(rl)
        if done.wait(timeout: .now() + MountGuard.runLoopTimeout) == .timedOut {
            MountGuard.log.error("the DiskArbitration run loop did not answer")
            return false
        }
        return true
    }

    /// Withdraws the mount dissenter (unregistered, so DiskArbitration does not wait for an answer) before the final
    /// mount. The claim stays until `release()`. Idempotent.
    func stop() {
        // The lock is not held while waiting for the run loop: its callbacks take it
        lock.lock()
        guard approvalRegistered, let s = session else { lock.unlock(); return }
        approvalRegistered = false
        lock.unlock()
        onRunLoop {
            DAUnregisterCallback(s, unsafeBitCast(MountGuard.approval, to: UnsafeMutableRawPointer.self), nil)
        }
    }

    /// Ends the guard: once DiskArbitration has looked at the final layout (an idle pass after the last partition
    /// appeared, at most 10 s), the claim is given up, so the alert is not shown for the finished drive either.
    /// Idempotent: only the first call waits.
    func release() { release(settle: true) }

    private func release(settle: Bool) {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        lock.unlock()
        stop()
        let deadline = Date().addingTimeInterval(settle ? 10 : 0)
        while Date() < deadline {
            lock.lock()
            let settled = lastAppeared.map { a in lastIdle.map { $0 > a } ?? false } ?? true
            lock.unlock()
            if settled { break }
            usleep(50_000)
        }
        lock.lock()
        guard let rl = runLoop, let s = session else { lock.unlock(); return }
        let d = disk
        lock.unlock()
        let ran = onRunLoop {
            if let d { DADiskUnclaim(d); MountGuard.log.notice("unclaimed") }
            DASessionUnscheduleFromRunLoop(s, rl, CFRunLoopMode.defaultMode.rawValue)
            CFRunLoopStop(rl)
        }
        if !ran { CFRunLoopStop(rl) }
        lock.lock()
        runLoop = nil
        session = nil
        disk = nil
        lock.unlock()
    }

    deinit { release() }
}
