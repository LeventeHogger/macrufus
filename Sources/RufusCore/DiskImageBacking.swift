import Foundation
import IOKit

/// What macOS records about an attached disk image (Rufus' VHDs, dev.c IsVHD()): the file it was attached from and the
/// user who attached it. DiskImages2 (`diskutil image attach`, DiskImageMounter) publishes "DiskImageURL" and
/// "owner-uid" on its AppleDiskImageDevice; the older IOHDIXHDDrive (`hdiutil attach` of some formats) "image-path".
public struct DiskImageBacking: Sendable, Equatable {
    public var path: String?       // nil: not a local file (or unknown)
    public var ownerUID: Int?

    public init(path: String?, ownerUID: Int?) { self.path = path; self.ownerUID = ownerUID }

    /// MacRufus deviation: macOS attaches disk images of its own (simulator runtimes, cryptexes, as root), as
    /// Windows mounts the Windows Sandbox VHD that Rufus leaves out (dev.c:1100-1104). Those are never listed.
    public var attachedBySystem: Bool { ownerUID == 0 }

    /// The backing file of the disk image whose IOMedia (or a descendant of its device) is `media`.
    public static func of(media: io_object_t) -> DiskImageBacking {
        func search(_ key: String) -> AnyObject? {
            IORegistryEntrySearchCFProperty(media, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        var path: String?
        if let u = search("DiskImageURL") as? String {
            path = URL(string: u).flatMap { $0.isFileURL ? $0.path : nil }
        } else if let d = search("image-path") as? Data {
            path = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
        } else if let s = search("image-path") as? String {
            path = s
        }
        if path?.isEmpty == true { path = nil }
        return DiskImageBacking(path: path, ownerUID: (search("owner-uid") as? NSNumber)?.intValue)
    }

    /// The backing file of /dev/<bsd> when it is a disk image.
    public static func of(bsd: String) -> DiskImageBacking? {
        let m = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard m != 0 else { return nil }
        defer { IOObjectRelease(m) }
        return of(media: m)
    }

    /// The physical whole disks holding the file of an attached disk image: writing one of them would pull a disk
    /// image (maybe the one MacRufus runs from) out from under macOS.
    public static func disksHoldingAttachedImages() -> Set<String> {
        var out = Set<String>()
        var iter: io_iterator_t = 0
        guard let match = IOServiceMatching("IOMedia") as NSMutableDictionary? else { return out }
        match["Whole"] = true
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(iter) }
        while case let media = IOIteratorNext(iter), media != 0 {
            defer { IOObjectRelease(media) }
            guard let p = of(media: media).path, let d = wholeDisk(holding: p) else { continue }
            out.insert(d)
        }
        return out
    }

    /// The physical whole disk holding `path` (the volume of its nearest existing ancestor).
    public static func wholeDisk(holding path: String) -> String? {
        var p = path
        while !FileManager.default.fileExists(atPath: p) {
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent.isEmpty { return nil }
            p = parent
        }
        guard let b = RufusDevices.bsdName(ofVolumeAt: p) else { return nil }
        return RufusDevices.physicalWholeDisk(ofBSD: b)
    }

    /// The same file: same device and inode when both exist, else the same standardized path.
    public static func sameFile(_ a: String, _ b: String) -> Bool {
        var sa = stat(), sb = stat()
        if stat(a, &sa) == 0, stat(b, &sb) == 0 { return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino }
        func norm(_ s: String) -> String { URL(fileURLWithPath: s).standardizedFileURL.resolvingSymlinksInPath().path }
        return norm(a) == norm(b)
    }
}
