import Foundation
import DiskArbitration

/// DiskArbitration caches the file system kind of a partition node. When the partition table is rewritten with
/// the same layout, the node is kept and DA keeps the kind of the *previous* file system, so `diskutil mount`
/// fails (e.g. a new UDF volume is still "ExFAT"). Windows has no such cache. After formatting we ask DA to
/// probe the partition again (DADiskProbeWithBlock: exported by DiskArbitration, not in its public headers;
/// root only, which the helper is).
enum DiskProbe {
    private typealias ProbeBlock = @convention(block) (DAReturn) -> Void
    private typealias ProbeFn = @convention(c) (DADisk, ProbeBlock) -> Void

    @discardableResult
    static func reprobe(_ device: String, timeout: TimeInterval = 15) -> Bool {
        var bsd = (device as NSString).lastPathComponent
        if bsd.hasPrefix("r") { bsd.removeFirst() }
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "DADiskProbeWithBlock"),
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd) else { return false }
        let queue = DispatchQueue(label: "macrufus.probe")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }
        let fn = unsafeBitCast(sym, to: ProbeFn.self)
        let sem = DispatchSemaphore(value: 0)
        var status = DAReturn(kDAReturnError)
        fn(disk) { st in status = st; sem.signal() }
        guard sem.wait(timeout: .now() + timeout) == .success else { return false }
        return status == DAReturn(kDAReturnSuccess)
    }
}
