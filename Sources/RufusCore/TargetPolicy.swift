import Foundation

/// What the helper accepts as a target (macrufus-helper TargetCheck gathers the facts with DiskArbitration/IOKit).
public enum TargetPolicy {
    public struct Disk: Equatable, Sendable {
        public var whole = false
        public var synthesized = false     // has an IOMedia ancestor (APFS container…)
        public var isInternal = true
        public var removable = false
        public var isVirtual = false       // a disk image
        public var imageFile: String?      // a disk image: the file it was attached from (DiskImageBacking)
        public var imageFileDisk: String?  // the physical whole disk holding that file
        public var writable = false
        public var size: UInt64 = 0
        public var mediaName = ""
        public var registryID: UInt64 = 0  // IORegistry entry ID of the IOMedia (RufusDevices.registryID)
        public init() {}
    }

    /// A node of the target as IOKit shows it before the helper opens it by name (RufusDevices.node(bsd:)).
    public struct Node: Equatable, Sendable {
        public var whole = false
        public var wholeRegistryID: UInt64 = 0   // of the whole disk the node belongs to
        public var offset: UInt64 = 0             // IOMedia "Base"
        public var size: UInt64 = 0
        public var device: Int32?                 // dev_t from "BSD Major"/"BSD Minor"
        public init() {}
    }

    /// Why a node of the target must not be opened (nil: it is still the drive TargetCheck accepted). `expected`: the
    /// whole disk's registry entry ID at TargetCheck; `planned`: offset and size of a partition node in the plan;
    /// `opened`: the st_rdev of a descriptor already open on it.
    public static func nodeMismatch(_ n: Node?, bsd: String, expected: UInt64, planned: (offset: UInt64, size: UInt64)?,
                                    opened: Int32? = nil) -> Refusal? {
        func no(_ status: UInt32, _ why: String) -> Refusal { Refusal(status: RufusError.rufus(status), description: why) }
        guard let n else { return no(RufusError.deviceNotConnected, "/dev/\(bsd) is gone: the drive was removed") }
        guard n.wholeRegistryID == expected else {
            return no(RufusError.openFailed, "/dev/\(bsd) is no longer on the drive that was selected: it was replugged or replaced")
        }
        if let p = planned, !n.whole, n.offset != p.offset || n.size != p.size {
            return no(RufusError.openFailed, "/dev/\(bsd) is not the planned partition (offset \(n.offset), size \(n.size) "
                      + "instead of \(p.offset), \(p.size))")
        }
        if let o = opened, let d = n.device, o != d {
            return no(RufusError.openFailed, "/dev/\(bsd) changed while it was being opened")
        }
        return nil
    }

    public struct Refusal: Error, CustomStringConvertible, Equatable {
        public let status: UInt32
        public let description: String
    }

    /// ^disk[0-9]+$
    public static func isDiskName(_ s: String) -> Bool {
        s.count > 4 && s.hasPrefix("disk") && s.dropFirst(4).allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// The checks, in order; the first failure is returned (nil = target accepted). `protectedDisks`: the physical
    /// disks of "/" and of MacRufus; `imageDisk` / `saveDisk`: the disks holding the source image / the saved image;
    /// `imageHolders`: the disks holding the file of an attached disk image (DiskImageBacking).
    public static func refusal(job: FormatJob, disk d: Disk?, forWriting: Bool, isRoot: Bool,
                               protectedDisks: Set<String>, imageDisk: String?, saveDisk: String?,
                               imageHolders: Set<String> = [],
                               sameFile: (String, String) -> Bool = DiskImageBacking.sameFile) -> Refusal? {
        let bsd = job.device.bsdName
        func no(_ status: UInt32, _ why: String) -> Refusal { Refusal(status: RufusError.rufus(status), description: why) }
        guard isDiskName(bsd) else { return no(RufusError.openFailed, "'\(bsd)' is not a whole disk name") }
        guard let d else { return no(RufusError.openFailed, "the drive was not found") }
        guard d.whole, !d.synthesized else { return no(RufusError.accessDenied, "not a whole physical disk") }
        guard d.size == job.device.size, d.mediaName == job.device.mediaName,
              job.device.registryID.map({ $0 == d.registryID }) ?? true else {
            return no(RufusError.openFailed, "this is not the drive that was selected (\(d.size) bytes, '\(d.mediaName)' instead of "
                      + "\(job.device.size) bytes, '\(job.device.mediaName)'): it changed or was replugged")
        }
        if protectedDisks.contains(bsd) {
            return no(RufusError.accessDenied, "this is the system disk or the disk MacRufus runs from")
        }
        // Internal card readers hold removable media; internal fixed disks are never targets
        if d.isInternal && !d.removable { return no(RufusError.accessDenied, "this is an internal disk") }
        // A disk image is a target only when the GUI listed it as one (Rufus' VHDs, dev.c:944-945, 1112-1116)
        if d.isVirtual && !job.allowVirtual { return no(RufusError.accessDenied, "disk images are not accepted as targets") }
        if d.isVirtual {
            guard let f = d.imageFile else { return no(RufusError.accessDenied, "the file of this disk image was not found") }
            if d.imageFileDisk == bsd { return no(RufusError.accessDenied, "the file of this disk image is on the drive itself") }
            if let i = job.imagePath, sameFile(f, i) { return no(RufusError.accessDenied, "this disk image is the selected image") }
            if let s = job.saveImagePath, sameFile(f, s) {
                return no(RufusError.accessDenied, "the image would be saved over the file of this disk image")
            }
        }
        if imageHolders.contains(bsd) { return no(RufusError.accessDenied, "an attached disk image is stored on this drive") }
        if !isRoot && !(d.isVirtual && job.allowVirtual) { return no(RufusError.accessDenied, "the helper needs root") }
        if forWriting && !d.writable { return no(RufusError.writeProtect, "the drive is write protected") }
        if let i = imageDisk, i == bsd { return no(RufusError.accessDenied, "the image is on the target drive") }
        if let s = saveDisk, s == bsd { return no(RufusError.accessDenied, "the image would be saved on the drive itself") }
        return nil
    }
}
