import Foundation
import DiskArbitration
import IOKit
import RufusCore

/// MacRufus deviation: Rufus' FormatThread trusts the drive its own GUI selected. The helper is a separate root
/// process that gets the job from another process, so before any I/O it checks the target itself, with
/// DiskArbitration and IOKit (TargetPolicy has the rules): a whole physical disk (diskN), the one the user selected
/// (same size and media name), not the system disk or the disk MacRufus runs from, not an internal fixed disk, not
/// holding the image or the saved image, writable when we write. A disk image is accepted when the GUI listed it
/// (`allowVirtual`, Rufus' VHDs) and it is not backed by the selected or the saved image; no drive holding the file
/// of an attached disk image is written. Disk images are also the only targets accepted without root (debug GUIs and
/// tests); the flag never lifts any other check.
struct TargetCheck {
    let job: FormatJob
    let e: RufusEmitter
    /// false for Save to image (the drive is only read)
    var forWriting = true

    /// DiskArbitration description + IOKit ancestry of /dev/<bsd>.
    static func describe(_ bsd: String) -> TargetPolicy.Disk? {
        guard TargetPolicy.isDiskName(bsd), let s = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, s, bsd),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        var d = TargetPolicy.Disk()
        d.whole = (desc[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? false
        d.isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? true
        d.removable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        d.writable = (desc[kDADiskDescriptionMediaWritableKey as String] as? Bool) ?? false
        d.size = (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
        d.mediaName = (desc[kDADiskDescriptionMediaNameKey as String] as? String) ?? ""
        let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? ""
        d.isVirtual = proto == "Disk Image" || model.contains("Disk Image")   // as RufusDevices.probe()
        // An IOMedia above the whole disk: APFS container or another synthesized disk
        let media = DADiskCopyIOMedia(disk)
        if media != 0 {
            d.synthesized = hasMediaAncestor(media)
            d.registryID = RufusDevices.registryID(media)
            if d.isVirtual {
                d.imageFile = DiskImageBacking.of(media: media).path
                d.imageFileDisk = d.imageFile.flatMap { DiskImageBacking.wholeDisk(holding: $0) }
            }
            IOObjectRelease(media)
        } else {
            d.synthesized = true
        }
        return d
    }

    private static func hasMediaAncestor(_ e: io_object_t) -> Bool {
        var cur = e
        IOObjectRetain(cur)
        while true {
            var parent: io_object_t = 0
            let r = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent)
            IOObjectRelease(cur)
            if r != KERN_SUCCESS || parent == 0 { return false }
            if IOObjectConformsTo(parent, "IOMedia") != 0 { IOObjectRelease(parent); return true }
            cur = parent
        }
    }

    /// The physical whole disk holding `path` (the volume of its nearest existing ancestor).
    static func wholeDisk(holding path: String) -> String? { DiskImageBacking.wholeDisk(holding: path) }

    func validate() throws {
        let bsd = job.device.bsdName
        let d = TargetCheck.describe(bsd)
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        let protected = RufusDevices.excludedDisks(appPath: Bundle.main.executablePath ?? helper)
            .union(RufusDevices.excludedDisks(appPath: helper))
        let imageDisk = job.imagePath.flatMap { TargetCheck.wholeDisk(holding: $0) }
        let saveDisk = job.saveImagePath.flatMap { TargetCheck.wholeDisk(holding: $0) }
        if let r = TargetPolicy.refusal(job: job, disk: d, forWriting: forWriting, isRoot: geteuid() == 0,
                                        protectedDisks: protected, imageDisk: imageDisk, saveDisk: saveDisk,
                                        imageHolders: DiskImageBacking.disksHoldingAttachedImages()) {
            e.log("Refusing to use \(bsd): \(r.description)")
            throw RufusFailure(r.status, r.description)
        }
        TargetIdentity.accept(disk: bsd, registryID: d?.registryID ?? 0)
    }
}

/// MacRufus deviation: Rufus keeps one handle on the drive it checked; the helper reopens the target by BSD name many
/// times, and macOS gives a drive plugged in next the diskN of one just removed. So TargetCheck's verdict is tied to
/// the whole disk's IORegistry entry ID (new for every plug-in): before a node of the target is opened by name, and
/// again on the descriptor once it is open, the node must still belong to that entry, and a partition must sit where
/// the plan put it. MountGuard reports the target's disappearance (markGone()), which ends the job with
/// ERROR_DEVICE_NOT_CONNECTED, what Windows' WriteFile() gives Rufus once the drive is unplugged.
enum TargetIdentity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var disk: String?
    nonisolated(unsafe) private static var expected: UInt64 = 0
    nonisolated(unsafe) private static var planned: [String: (offset: UInt64, size: UInt64)] = [:]
    nonisolated(unsafe) private static var isGone = false

    /// TargetCheck accepted `disk`, whose whole IOMedia has `registryID`.
    static func accept(disk d: String, registryID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        disk = d; expected = registryID; planned = [:]; isGone = false
    }

    /// CreatePartition(): where the partition nodes must be (none for a super floppy disk).
    static func setPlan(_ plan: RufusPartitionPlan?) {
        lock.lock(); defer { lock.unlock() }
        guard let d = disk else { return }
        planned = [:]
        guard let p = plan, p.style != .sfd else { return }
        for (i, part) in p.partitions.enumerated() { planned["\(d)s\(i + 1)"] = (part.offset, part.size) }
    }

    static var gone: Bool { lock.lock(); defer { lock.unlock() }; return isGone }

    /// The target disappeared (MountGuard's DiskArbitration callback).
    static func markGone() { lock.lock(); isGone = true; lock.unlock() }

    /// The whole disk TargetCheck accepted, nil before.
    static var target: String? { lock.lock(); defer { lock.unlock() }; return disk }

    /// "diskN" / "diskNsM" of a device path of the target (/dev/rdiskNsM, /dev/diskN, diskNsM), nil for anything else.
    static func node(of path: String) -> String? {
        guard let d = target else { return nil }
        var n = (path as NSString).lastPathComponent
        if n.hasPrefix("rdisk") { n.removeFirst() }
        return VolumeCleanup.isOnDisk(n, d) ? n : nil
    }

    /// Throws (and logs) when `path`, a node of the target, is no longer on the drive TargetCheck accepted. `fd`: a
    /// descriptor just opened on it (its st_rdev must be the node's). Paths outside the target are not checked.
    static func verify(_ path: String, opened fd: Int32? = nil) throws {
        guard let bsd = node(of: path) else { return }
        lock.lock()
        let exp = expected, plan = planned[bsd], wasGone = isGone
        lock.unlock()
        var rdev: Int32?
        if let fd {
            var st = stat()
            if fstat(fd, &st) == 0 { rdev = st.st_rdev }
        }
        let refusal = wasGone
            ? TargetPolicy.nodeMismatch(nil, bsd: bsd, expected: exp, planned: nil)
            : TargetPolicy.nodeMismatch(RufusDevices.node(bsd: bsd), bsd: bsd, expected: exp, planned: plan, opened: rdev)
        guard let r = refusal else { return }
        if r.status == RufusError.rufus(RufusError.deviceNotConnected) { markGone() }
        RufusEmitter.current?.log("Refusing to open \(path): \(r.description)")
        throw RufusFailure(r.status, r.description)
    }

    /// verify() as a condition, for the steps that are only skipped (unmount, the final mount).
    static func stillTarget(_ path: String) -> Bool {
        node(of: path) == nil || (try? verify(path)) != nil
    }
}
