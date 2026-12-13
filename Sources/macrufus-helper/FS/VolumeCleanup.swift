import Foundation
import RufusCore

/// What a helper that stops early would leave behind on the target: hidden (nobrowse) macOS mounts of its partitions,
/// and UDF volumes whose Primary Volume Descriptors still name Apple's implementation (UDFVolume.claimForWriting()).
/// SIGTERM, SIGINT and SIGHUP run the open writers' own unmount and restore, and remove the helper's private
/// directory (HelperTemp), before the helper dies of the signal;
/// after a SIGKILL or a crash, recover() repairs the target, and removes the dead helper's directory with the
/// temporary files in it, when the next helper starts.
enum VolumeCleanup {
    /// Held while a MountedVolumeWriter mounts, unmounts or creates entries, so that a signal's cleanup never runs
    /// halfway through one of them, and nothing is created in an unmounted mount point afterwards.
    private static let lock = NSRecursiveLock()
    nonisolated(unsafe) private static var writers: [ObjectIdentifier: () -> Void] = [:]
    nonisolated(unsafe) private static var log: ((String) -> Void)?
    nonisolated(unsafe) private(set) static var terminating = false
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []

    /// Runs `body` while no signal cleanup can start; throws once one has.
    static func locked<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !terminating else { throw OperationCancelled() }
        return try body()
    }

    /// `abort` unmounts by force and restores what the writer changed; it runs on a signal only.
    static func register(_ w: AnyObject, log: ((String) -> Void)?, abort: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        writers[ObjectIdentifier(w)] = abort
        if let log { self.log = log }
    }

    static func unregister(_ w: AnyObject) {
        lock.lock(); defer { lock.unlock() }
        writers[ObjectIdentifier(w)] = nil
    }

    /// For exit(): a signal's cleanup that has started (the writes it cut short fail, and the helper would finish)
    /// ends with the signal, not with this exit, which could stop it halfway through a UDF restore.
    static func waitForSignalCleanup() {
        lock.lock()
        let t = terminating
        lock.unlock()
        while t { pause() }
    }

    static func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler {
                lock.lock()
                terminating = true
                let pending = Array(writers.values)
                writers = [:]
                if !pending.isEmpty { log?("Received signal \(sig): unmounting the target before exiting") }
                for abort in pending { abort() }
                // finish()'s cleanup: the helper's private directory (it never descends into a mount still there)
                HelperTemp.cleanup()
                // Die of the signal, as without a handler
                signal(sig, SIG_DFL)
                raise(sig)
            }
            s.resume()
            sources.append(s)
        }
    }

    /// At start, for the target disk (diskN): unmount what an earlier helper left mounted on one of our mount points
    /// (macrufus-<pid>.…, its helper gone) and give UDF volumes their Primary Volume Descriptors back.
    static func recover(disk: String, log: (String) -> Void) {
        for (from, on) in mounts() {
            let bsd = (from as NSString).lastPathComponent
            let name = (on as NSString).lastPathComponent
            guard isOnDisk(bsd, disk), name.hasPrefix("macrufus-") else { continue }
            if let pid = pid_t(name.dropFirst("macrufus-".count).prefix(while: \.isNumber)), pid != getpid(),
               kill(pid, 0) == 0 || errno == EPERM { continue }
            log("Unmounting \(bsd), left mounted at \(on) by an earlier run")
            forceUnmount(on)
            rmdir(on)
        }
        for node in [disk] + partitions(of: disk) {
            do {
                if try UDFVolume.restoreAfterAbort(device: "/dev/r" + node) {
                    log("Restored the UDF volume descriptors of \(node), left claimed for writing by an earlier run")
                }
            } catch {
                // Not readable or not UDF: nothing of ours to restore
            }
        }
        // The dead helpers' HelperTemp directories, with what they held
        HelperTemp.removeStale(log: log)
    }

    /// For a dead helper's directory: unmounts every volume still mounted below `dir`. True when none is left.
    static func unmountAll(under dir: String, log: (String) -> Void) -> Bool {
        let inside = { (on: String) in on.hasPrefix(dir + "/") }
        for (from, on) in mounts() where inside(on) {
            log("Unmounting \((from as NSString).lastPathComponent), left mounted at \(on) by an earlier run")
            forceUnmount(on)
        }
        return !mounts().contains { inside($0.1) }
    }

    private static func forceUnmount(_ on: String) {
        if (try? Shell.run("/usr/sbin/diskutil", ["unmount", "force", on])) == nil {
            _ = try? Shell.run("/sbin/umount", ["-f", on], allowFailure: true)
        }
    }

    /// recover() for the disk of a device node (/dev/rdiskNsM, /dev/diskN, diskNsM).
    static func recover(device: String, log: (String) -> Void) {
        var n = (device as NSString).lastPathComponent
        if n.hasPrefix("r") { n.removeFirst() }
        if let s = n.dropFirst(4).firstIndex(of: "s") { n = String(n[..<s]) }
        recover(disk: n, log: log)
    }

    static func isOnDisk(_ bsd: String, _ disk: String) -> Bool {
        bsd == disk || (bsd.hasPrefix(disk + "s") && bsd.dropFirst(disk.count + 1).allSatisfy(\.isNumber))
    }

    /// The first mounted node of `disk` (diskN or diskNsM), if any.
    static func mountedNode(onDisk disk: String) -> String? {
        mounts().map { ($0.0 as NSString).lastPathComponent }.filter { isOnDisk($0, disk) }.sorted().first
    }

    private static func partitions(of disk: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
            .filter { $0 != disk && isOnDisk($0, disk) }.sorted()
    }

    /// (f_mntfromname, f_mntonname) of every mounted file system.
    static func mounts() -> [(String, String)] {
        var p: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&p, MNT_NOWAIT)
        guard n > 0, let p else { return [] }
        return (0..<Int(n)).map { i in
            var s = p[i]
            let from = withUnsafePointer(to: &s.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let on = withUnsafePointer(to: &s.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return (from, on)
        }
    }
}
