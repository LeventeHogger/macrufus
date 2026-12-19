import Foundation
import IOKit
import IOKit.storage
import DiskArbitration

/// Alt-O: dev.c GetOpticalMedia() and the parts of iso.c OpticalDiscSaveImage() that do not touch the disc.
public enum OpticalDisc {
    public struct Media: Sendable {
        public var bsdName: String
        public var size: UInt64
        public var label: String
        public var mediaName: String
        public var registryID: UInt64
    }

    /// OpticalDiscSaveImage(): 32 MB, halved while over 8 MB and the disc is at most 64 buffers
    public static func bufferSize(deviceSize: UInt64) -> Int {
        var b: UInt64 = 32 << 20
        while b > 8 << 20 && deviceSize <= b * 64 { b /= 2 }
        return Int(b)
    }

    /// "disc_image.iso", or "<label>.iso"
    public static func fileName(label: String) -> String { label.isEmpty ? "disc_image.iso" : label + ".iso" }

    /// GetOpticalMedia(): logs "Found '<name>' optical device" for every optical drive, and returns the first one
    /// holding media larger than 4 KB (rewritable media usually has one sector). MacRufus deviation: Rufus reads the
    /// label from the primary volume descriptor (0x8028); here it comes from DiskArbitration, since the user cannot
    /// read the disc's device node. For an ISO 9660 disc without Joliet it is the same volume identifier.
    public static func find(log: (String) -> Void) -> Media? {
        var it: io_iterator_t = 0
        // IODVDBlockStorageDevice and IOBDBlockStorageDevice derive from IOCDBlockStorageDevice
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOCDBlockStorageDevice"), &it) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(it) }
        while case let dev = IOIteratorNext(it), dev != 0 {
            defer { IOObjectRelease(dev) }
            log("Found '\(friendlyName(dev))' optical device")
            // The first drive with media ends the search (dev.c:540-547)
            if let m = media(under: dev) { return m }
        }
        return nil
    }

    static func friendlyName(_ dev: io_object_t) -> String {
        let chars = IORegistryEntryCreateCFProperty(dev, "Device Characteristics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        let parts = [chars?["Vendor Name"], chars?["Product Name"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? "Generic Optical Drive" : parts.joined(separator: " ")
    }

    /// The whole IOMedia below the drive, if a disc is in
    static func media(under dev: io_object_t) -> Media? {
        var it: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(dev, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(it) }
        while case let m = IOIteratorNext(it), m != 0 {
            defer { IOObjectRelease(m) }
            guard IOObjectConformsTo(m, kIOMediaClass) != 0 else { continue }
            func prop(_ k: String) -> Any? { IORegistryEntryCreateCFProperty(m, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            guard (prop(kIOMediaWholeKey) as? Bool) == true, let bsd = prop(kIOBSDNameKey) as? String,
                  let size = (prop(kIOMediaSizeKey) as? NSNumber)?.uint64Value, size > 4096 else { continue }
            var label = "", name = ""
            if let s = DASessionCreate(kCFAllocatorDefault), let d = DADiskCreateFromIOMedia(kCFAllocatorDefault, s, m),
               let desc = DADiskCopyDescription(d) as? [String: Any] {
                label = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? ""
                name = (desc[kDADiskDescriptionMediaNameKey as String] as? String) ?? ""
            }
            return Media(bsdName: bsd, size: size, label: String(label.prefix(32)), mediaName: name,
                         registryID: RufusDevices.registryID(m))
        }
        return nil
    }
}
