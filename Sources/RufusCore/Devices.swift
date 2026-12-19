import Foundation
import IOKit
import DiskArbitration

// Port of dev.c GetDevices() (device enumeration, elimination, naming, ordering) for macOS.
//
// Windows → macOS mapping used here:
// * SetupDi disk interfaces → whole, physical IOMedia objects (synthesized APFS containers are skipped).
// * USBSTOR/UASPSTOR enumerator → DA device protocol "USB"; SD/card-reader enumerators → "Secure Digital".
// * is_VHD → hdiutil disk images (protocol "Disk Image" / location "File").
// * Friendly name → "<SCSI vendor> <SCSI product> USB Device" (the USBSTOR friendly-name convention;
//   "UAS Device" when the UAS driver is in the chain), MSG_045 when unknown.
// * Drive letters → mounted volumes of the disk, named by their BSD identifier: "(disk4s1)" plays the role of "(E:)".
// * PhysicalDriveN → the BSD disk number N of /dev/diskN (MSG_046 "%s (Disk %d) [%s]").
// * "disk holding the app or the system" → the physical disk(s) backing "/" and the app bundle's volume.

/// One mounted or unmounted partition of a disk.
public struct RawPartition: Sendable, Hashable {
    public var bsdName: String
    public var volumeName: String          // file-system label ("" when none)
    public var mountPoint: String?         // nil when not mounted
    public var fsName: String              // Rufus FileSystemLabel spelling: "FAT", "FAT32", "NTFS", "exFAT", "UDF", "ext4"…; "" unknown
    public var autorunLabel: String?       // label= token of an autorun.inf at the root of the volume
    public var isUEFINTFS: Bool            // contains \EFI\Rufus\ntfs_x64.efi
    /// False for the partitions GetDrivePartitionData() leaves out of SelectedDrive.nPartitions (drive.c:2039-2041,
    /// 2075-2078): Rufus' own extra partition (0xEA), UEFI:NTFS, and on GPT the MSR and the ESP
    public var counted = true
    public init(bsdName: String, volumeName: String, mountPoint: String?, fsName: String, autorunLabel: String? = nil, isUEFINTFS: Bool = false) {
        self.bsdName = bsdName; self.volumeName = volumeName; self.mountPoint = mountPoint; self.fsName = fsName
        self.autorunLabel = autorunLabel; self.isUEFINTFS = isUEFINTFS
    }
}

/// What the OS tells us about a whole disk (the input of the pure GetDevices logic).
public struct RawDisk: Sendable, Hashable {
    public var bsdName: String             // "disk4"
    public var number: Int                 // 4
    public var vendor: String
    public var model: String
    public var size: UInt64
    public var blockSize: UInt32
    public var removable: Bool             // media removable (DRIVE_REMOVABLE)
    /// props.is_Removable (dev.c:841): the device's removal policy is surprise or orderly removal. On macOS: the media
    /// is removable, or the device is external (not internal) and ejectable, e.g. an NVMe or SATA drive over
    /// Thunderbolt, USB4 or PCIe.
    public var removalPolicyRemovable: Bool
    public var isUSB: Bool
    public var isUAS: Bool
    public var isCard: Bool
    public var isVHD: Bool
    public var vid: Int                    // -1 when unknown
    public var pid: Int
    public var writable: Bool
    public var partitionStyle: Int         // 0 MBR, 1 GPT, 2 RAW
    public var partitions: [RawPartition]
    public var mediaName = ""              // DA media name (DeviceIdentity, checked by the helper before any I/O)
    public var registryID: UInt64 = 0      // IORegistry entry ID of the whole IOMedia (DeviceIdentity)
    public var isSystemImage = false       // a disk image macOS attached itself (DiskImageBacking.attachedBySystem)
    public init(bsdName: String, number: Int, vendor: String, model: String, size: UInt64, blockSize: UInt32 = 512,
                removable: Bool, isUSB: Bool, isUAS: Bool = false, isCard: Bool = false, isVHD: Bool = false,
                vid: Int = -1, pid: Int = -1, writable: Bool = true, partitionStyle: Int = 0, partitions: [RawPartition] = [],
                removalPolicyRemovable: Bool? = nil) {
        self.bsdName = bsdName; self.number = number; self.vendor = vendor; self.model = model; self.size = size
        self.blockSize = blockSize; self.removable = removable; self.removalPolicyRemovable = removalPolicyRemovable ?? removable; self.isUSB = isUSB; self.isUAS = isUAS; self.isCard = isCard
        self.isVHD = isVHD; self.vid = vid; self.pid = pid; self.writable = writable; self.partitionStyle = partitionStyle
        self.partitions = partitions
    }
}

/// rufus_drive[] entry: what the device combo shows.
public struct RufusDrive: Sendable, Hashable, Identifiable {
    public var id: String { bsdName }
    public var bsdName: String
    public var number: Int
    public var name: String                // friendly name (tooltip)
    public var displayName: String         // combo text
    public var label: String
    public var size: UInt64
    public var raw: RawDisk

    public var identity: DeviceIdentity {
        DeviceIdentity(bsdName: bsdName, size: size, mediaName: raw.mediaName.isEmpty ? name : raw.mediaName,
                       registryID: raw.registryID == 0 ? nil : raw.registryID)
    }

    /// The lines GetDrivePartitionData() logs when a drive is selected (drive.c:1962-2086).
    /// MacRufus deviation: only what macOS tells without reading the drive. The geometry, the disk ID or GUID, the
    /// boot record and the details of each partition need raw access, which only the helper has.
    public func partitionDataLog(loc: Localization) -> [String] {
        var l = ["Disk type: \(raw.removable ? "Removable" : "FIXED"), Disk size: "
                 + "\(loc.sizeToHumanReadable(size, copyToLog: false, fakeUnits: false)), Sector size: \(raw.blockSize) bytes"]
        switch raw.partitionStyle {
        case 0 where raw.partitions.isEmpty: break
        case 0: l.append("Partition type: MBR, NB Partitions: \(raw.partitions.count)")
        case 1: l.append("Partition type: GPT, NB Partitions: \(raw.partitions.count)")
        default: l.append("Partition type: RAW")
        }
        return l
    }

    /// GetDrivePartitionData() subset the UI rules need.
    public var selectedDriveInfo: SelectedDriveInfo {
        var d = SelectedDriveInfo()
        d.deviceNumber = 0x80 + number
        d.diskSize = size
        d.sectorSize = raw.blockSize
        d.partitionStyle = raw.partitionStyle
        d.nPartitions = raw.partitions.filter(\.counted).count
        d.fixedMedia = !raw.removable
        d.fsName = raw.partitions.first?.fsName ?? ""
        d.label = label
        return d
    }
}

public struct DeviceListOptions: Sendable {
    public var enableHDDs = false                  // "List USB Hard Drives" / Alt-F
    public var listNonUSBRemovable = false         // Ctrl-Alt-F
    public var enableVHDs = true                   // Alt-G (SETTING_DISABLE_VHDS)
    public var useFakeUnits = true                 // !UseProperSizeUnits (Alt-U)
    public var excludedDisks: Set<String> = []     // physical disks of "/" and of the app
    public var ignoreVidPid: [UInt32] = []         // IgnoreUsb01…08: (VID << 16) | PID (dev.c:726-730)
    public var usbDebug = false                    // Alt-. : the uuprintf() lines
    public init() {}
}

public enum RufusDevices {
    public static let minDriveSize: UInt64 = 8 * 1024 * 1024
    public static let maxDefaultListCardSize: UInt64 = 500 * (1 << 30)
    public static let maxDrives = 64

    /// The device friendly name (SPDRP_FRIENDLYNAME equivalent).
    public static func friendlyName(_ d: RawDisk, loc: Localization) -> String {
        let base = [d.vendor, d.model].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        if base.isEmpty { return loc.msg(45) }
        if d.isUSB { return base + (d.isUAS ? " UAS Device" : " USB Device") }
        return base
    }

    /// IsHDD() (smart.c:441-520): > 0 means "hard drive".
    public static func hddScore(_ d: RawDisk, friendlyName: String) -> Int {
        var score = 0
        if !d.removable { score += 3 }
        let gb: UInt64 = 1 << 30
        if d.size > 800 * gb {
            score += 15
            if d.size > 1800 * gb { score += 15 }
        } else if d.size < 128 * gb {
            score -= 15
        }
        let s = Array(friendlyName.utf8)
        for (name, sc) in HDDTables.strScore {
            let n = Array(name.utf8)
            if n.count > s.count { break }
            let wc = n.last == UInt8(ascii: "#")
            let m = n.count - (wc ? 1 : 0)
            let prefixOK = String(decoding: s.prefix(m), as: UTF8.self).caseInsensitiveCompare(String(decoding: n.prefix(m), as: UTF8.self)) == .orderedSame
            // Quirk kept: Rufus tests strid[mlen], the character *after* the "#" position
            let digitOK = !wc || (n.count < s.count && s[n.count] >= 0x30 && s[n.count] <= 0x39)
            if prefixOK && digitOK { score += sc; break }
        }
        for (name, sc) in HDDTables.strAdjust where friendlyName.range(of: name, options: .caseInsensitive) != nil { score += sc }
        if let v = HDDTables.vidScore.first(where: { Int($0.0) == d.vid }) { score += v.1 }
        if let v = HDDTables.vidpidScore.first(where: { Int($0.0) == d.vid && Int($0.1) == d.pid }) { score += v.2 }
        return score
    }

    /// GetDriveLabel(): autorun.inf label of the first mounted volume, else its volume label, else the label of the
    /// first partition when nothing is mounted, else NO_LABEL.
    public static func label(_ d: RawDisk) -> String {
        let mounted = d.partitions.filter { $0.mountPoint != nil }
        if let first = mounted.first {
            // The autorun.inf of the first letter, however many there are (drive.c:1354-1367)
            if let a = first.autorunLabel, !a.isEmpty { return a }
            if !first.volumeName.isEmpty { return first.volumeName }
            return RufusConst.noLabel
        }
        if let p = d.partitions.first, !p.volumeName.isEmpty { return p.volumeName }
        return RufusConst.noLabel
    }

    /// GetDevices(): eliminations, display names, ascending size order (dev.c:575-1230).
    public static func build(_ disks: [RawDisk], options o: DeviceListOptions, loc: Localization,
                             log: (String) -> Void = { _ in }) -> [RufusDrive] {
        var out: [RufusDrive] = []
        for d in disks {
            if out.count >= maxDrives { break }
            let name = friendlyName(d, loc: loc)
            if d.isVHD {
                // MacRufus deviation: disk images macOS attached itself (simulator runtimes, cryptexes) are left
                // out without a word, as there are dozens of them; Rufus leaves out Windows' Sandbox VHD
                if d.isSystemImage { continue }
                log("Found VHD device '\(name)'")
            } else if d.isCard && (!d.isUSB || (d.vid == 0 && d.pid == 0)) {
                log("Found card reader device '\(name)'")
            } else if !d.isUSB && !d.isUAS && d.removalPolicyRemovable {
                // dev.c:948-955: SCSI/NVMe drives set for surprise removal (external Thunderbolt/PCIe drives here) are
                // listed with Ctrl-Alt-F only; the HDD rule below still applies to them
                if !o.listNonUSBRemovable {
                    log("Found non-USB removable device '\(name)' => Eliminated")
                    if o.usbDebug { log("If you *REALLY* need, you can enable listing of this device with <Ctrl><Alt><F>") }
                    continue
                }
                log("Found non-USB removable device '\(name)'")
            } else {
                var str = "????:????"       // Couldn't figure VID:PID
                if d.vid == -1 || d.pid == -1 {
                    if !d.isUSB {
                        // most likely a system drive
                        if o.usbDebug { log("Found non-USB non-removable device '\(name)' => Eliminated") }
                        continue
                    }
                } else {
                    str = String(format: "%04X:%04X", d.vid, d.pid)
                    // Also ignore USB devices that have been specifically flagged by the user
                    if o.ignoreVidPid.contains(where: { $0 != 0 && d.vid == Int($0 >> 16) && d.pid == Int($0 & 0xffff) }) {
                        log("Ignoring '\(name)' (\(str)), per user settings")
                        continue
                    }
                }
                // MacRufus deviation: neither the USB speed (usb_version[0] is "USB") nor the way the VID:PID was
                // found (method_str) exist here
                log("Found \(d.isUAS ? "UAS (" : "")USB\(d.isUAS ? ")" : "") device '\(name)' (\(str))")
            }
            if d.size == 0 {
                log("Device eliminated because it appears to contain no media")
                continue
            }
            if d.size < minDriveSize {
                log("Device eliminated because it is smaller than \(loc.sizeToHumanReadable(minDriveSize, copyToLog: false, fakeUnits: false))")
                continue
            }
            let lbl = label(d)
            if !o.enableHDDs && !d.isVHD && !d.isCard, case let score = hddScore(d, friendlyName: name), score > 0 {
                log("Device eliminated because it was detected as a Hard Drive or SSD (score \(score) > 0)")
                if !o.listNonUSBRemovable {
                    log("If this device is not a Hard Drive or SSD, please e-mail the author of this application")
                }
                log("NOTE: You can enable the listing of Hard Drives under 'advanced drive properties'")
                continue
            }
            if !o.enableHDDs && d.isCard && d.size > maxDefaultListCardSize {
                log("Device eliminated because it was detected as a card larger than \(loc.sizeToHumanReadable(maxDefaultListCardSize, copyToLog: false, fakeUnits: false))")
                log("To use such a card, check 'List USB Hard Drives' under 'advanced drive properties'")
                continue
            }
            if d.isVHD && lbl.lowercased().hasPrefix("bitdefender") && d.size <= 32 * 1024 * 1024 {
                log("Device eliminated because it is a Bitdefender VHD")
                continue
            }
            if d.isVHD && !o.enableVHDs {
                log("Device eliminated because listing of VHDs is disabled (Alt-G)")
                continue
            }
            if o.excludedDisks.contains(d.bsdName) {
                // "Removing %c: from the list: This is the %s!" (dev.c:1146-1150)
                log("Removing \(d.bsdName) from the list: This is the system disk or the disk from which MacRufus is running!")
                continue
            }
            let size = loc.sizeToHumanReadable(d.size, copyToLog: false, fakeUnits: o.useFakeUnits)
            let rtlMark = loc.rtl ? "\u{200F}" : ""
            // MSG_046 is decided on the letters before those of UEFI:NTFS are removed (dev.c:1121-1133)
            let mounted = d.partitions.filter { $0.mountPoint != nil }
            let letters = mounted.filter { !$0.isUEFINTFS }
            let display: String
            if mounted.isEmpty {
                display = loc.msg(46, .s(lbl), .i(Int64(d.number)), .s(size))
            } else {
                var s = letters.count >= 2 ? loc.msg(47) : lbl
                for l in letters { s += rtlMark + " (\(l.bsdName))" }
                display = s + "\(rtlMark) [\(size)]"
            }
            out.append(RufusDrive(bsdName: d.bsdName, number: d.number, name: name, displayName: display, label: lbl, size: d.size, raw: d))
        }
        // Selection sort by ascending size (dev.c:1182-1198), not stable on purpose
        var a = out
        if a.count > 1 {
            for i in 0..<(a.count - 1) {
                var minIndex = i
                for j in (i + 1)..<a.count where a[j].size < a[minIndex].size { minIndex = j }
                if minIndex != i { a.swapAt(i, minIndex) }
            }
        }
        return a
    }

    /// Device combo tooltip: "<name> (<1024-based size>)", reversed in RTL mode (rufus.c:937-946).
    public static func tooltip(_ d: RufusDrive, loc: Localization) -> String {
        let s = loc.sizeToHumanReadable(d.size, copyToLog: false, fakeUnits: false)
        return loc.rtl ? "(\(s)) \(d.name)" : "\(d.name) (\(s))"
    }

    // MARK: - macOS probing

    /// Every whole, physical disk known to IOKit, with its DiskArbitration description.
    public static func probe() -> [RawDisk] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        var result: [RawDisk] = []
        var iter: io_iterator_t = 0
        guard let match = IOServiceMatching("IOMedia") as NSMutableDictionary? else { return [] }
        match["Whole"] = true
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        while case let media = IOIteratorNext(iter), media != 0 {
            defer { IOObjectRelease(media) }
            if hasMediaAncestor(media) { continue }      // synthesized (APFS container, partition-backed)
            guard let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, media),
                  let desc = DADiskCopyDescription(disk) as? [String: Any],
                  let bsd = desc[kDADiskDescriptionMediaBSDNameKey as String] as? String else { continue }
            let usb = ((desc[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? "") == "USB"
            let vid = (searchParents(media, "idVendor") as? NSNumber)?.intValue ?? -1
            let pid = (searchParents(media, "idProduct") as? NSNumber)?.intValue ?? -1
            let uas = usb && hasAncestor(media, className: "IOUSBMassStorageUASDriver")
            var d = rawDisk(bsdName: bsd, description: desc, vid: vid, pid: pid, isUAS: uas)
            d.registryID = registryID(media)
            if d.isVHD { d.isSystemImage = DiskImageBacking.of(media: media).attachedBySystem }
            d.partitions = partitions(of: media, session: session)
            if d.partitionStyle == 2, d.partitions.isEmpty, let p = partitionInfo(disk: disk, bsd: bsd) { d.partitions = [p] }
            result.append(d)
        }
        return result
    }

    /// Bus protocols (DADeviceProtocol) of drives behind a PCIe link: Thunderbolt and USB4 enclosures tunnel an NVMe,
    /// SATA or SAS controller over PCIe. Windows puts these under the SCSI enumerator (stornvme, storahci).
    static let pcieProtocols: Set<String> = ["PCI-Express", "PCI", "Thunderbolt", "NVMe", "NVMExpress", "SATA", "ATA", "SAS", "SCSI"]

    /// A whole disk's DiskArbitration description → RawDisk (the property gathering of dev.c:700-842). `vid`/`pid`:
    /// the USB device's idVendor/idProduct (-1 when none); `isUAS`: the UAS driver is in the chain.
    public static func rawDisk(bsdName bsd: String, description desc: [String: Any], vid: Int, pid: Int, isUAS: Bool) -> RawDisk {
        let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
        let isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? true
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? ""
        let vendor = (desc[kDADiskDescriptionDeviceVendorKey as String] as? String) ?? ""
        let size = (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
        let block = (desc[kDADiskDescriptionMediaBlockSizeKey as String] as? NSNumber)?.uint32Value ?? 512
        let removable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        let ejectable = (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
        let writable = (desc[kDADiskDescriptionMediaWritableKey as String] as? Bool) ?? false
        let content = (desc[kDADiskDescriptionMediaContentKey as String] as? String) ?? ""
        let isVHD = proto == "Disk Image" || model.contains("Disk Image")
        let usb = proto == "USB"
        let card = proto == "Secure Digital" || proto == "SD"
        let number = Int(bsd.dropFirst(4)) ?? 0
        let style = content == "GUID_partition_scheme" ? 1 : (content == "FDisk_partition_scheme" ? 0 : 2)
        // MacRufus deviation: macOS has no removal policy (SPDRP_REMOVAL_POLICY). A drive that macOS reports as
        // external and ejectable, or as external on a hot-pluggable PCIe bus, is one Windows sets for surprise
        // removal; an internal drive is one it sets as not removable.
        let surprise = removable || (!isInternal && !usb && !isVHD && (ejectable || pcieProtocols.contains(proto)))
        var d = RawDisk(bsdName: bsd, number: number, vendor: vendor, model: model, size: size, blockSize: block,
                        removable: removable || (!isInternal && !usb && card), isUSB: usb, isUAS: isUAS, isCard: card,
                        isVHD: isVHD, vid: usb ? vid : -1, pid: usb ? pid : -1, writable: writable, partitionStyle: style,
                        removalPolicyRemovable: surprise)
        d.mediaName = (desc[kDADiskDescriptionMediaNameKey as String] as? String) ?? ""
        return d
    }

    static func partitions(of media: io_object_t, session: DASession) -> [RawPartition] {
        var it: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(media, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var parts: [(Int, RawPartition)] = []
        while case let child = IOIteratorNext(it), child != 0 {
            defer { IOObjectRelease(child) }
            guard IOObjectConformsTo(child, "IOMedia") != 0 else { continue }
            let whole = (IORegistryEntryCreateCFProperty(child, "Whole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) ?? false
            if whole { continue }
            // Only direct partitions of this disk (not partitions of synthesized children)
            var parent: io_object_t = 0
            guard IORegistryEntryGetParentEntry(child, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            var grand: io_object_t = 0
            IORegistryEntryGetParentEntry(parent, kIOServicePlane, &grand)
            IOObjectRelease(parent)
            let direct = grand != 0 && IOObjectIsEqualTo(grand, media) != 0
            if grand != 0 { IOObjectRelease(grand) }
            guard direct, let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, child),
                  let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }) else { continue }
            let partNo = (IORegistryEntryCreateCFProperty(child, "Partition ID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
            if let p = partitionInfo(disk: disk, bsd: bsd) { parts.append((partNo, p)) }
        }
        return parts.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Whether GetDrivePartitionData() counts a partition in SelectedDrive.nPartitions. `content` is IOMedia's
    /// Content (the GPT type GUID, or a name or "0xNN" for an MBR type), `mediaName` the GPT partition name and
    /// `volumeName` the FAT label, which Rufus reads from the boot sector at 0x2B.
    static func isCounted(content: String, mediaName: String, volumeName: String) -> Bool {
        let c = content.uppercased()
        if c == "0XEA" { return false }                                             // RUFUS_EXTRA_PARTITION_TYPE
        if c == "E3C9E316-0B5C-4DB8-817D-F92DF00215AE" { return false }             // PARTITION_MICROSOFT_RESERVED
        if c == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" { return false }             // PARTITION_GENERIC_ESP
        if mediaName == "UEFI:NTFS" { return false }
        if (c == "0XEF" || c == "EFI") && (volumeName.hasPrefix("UEFI_NTFS") || volumeName.hasPrefix("RUFUS_BOOT")) { return false }
        return true
    }

    static func partitionInfo(disk: DADisk, bsd: String) -> RawPartition? {
        guard let desc = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        var name = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? ""
        let path = (desc[kDADiskDescriptionVolumePathKey as String] as? URL)?.path
        let kind = (desc[kDADiskDescriptionVolumeKindKey as String] as? String) ?? ""
        // macOS names a FAT volume without a label "NO NAME" (the filler of the boot sector's label field), where
        // Windows' GetVolumeInformation() gives an empty label, which GetDriveLabel() turns into NO_LABEL
        if kind == "msdos" && name == "NO NAME" { name = "" }
        let type = (desc[kDADiskDescriptionVolumeTypeKey as String] as? String) ?? ""
        let content = (desc[kDADiskDescriptionMediaContentKey as String] as? String) ?? ""
        // Skip the hidden EFI system partition, as Windows never mounts it
        if content == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" && path == nil { return nil }
        var fs = ""
        switch kind {
        case "msdos": fs = type.contains("FAT32") ? "FAT32" : "FAT"
        case "exfat": fs = "exFAT"
        case "ntfs": fs = "NTFS"
        case "udf": fs = "UDF"
        case "ext2", "ext3", "ext4": fs = kind
        default: fs = ""
        }
        var autorun: String?
        var uefiNTFS = false
        if let p = path {
            autorun = autorunLabel(URL(fileURLWithPath: p).appendingPathComponent("autorun.inf"))
            uefiNTFS = FileManager.default.fileExists(atPath: p + "/EFI/Rufus/ntfs_x64.efi")
        }
        var p = RawPartition(bsdName: bsd, volumeName: name, mountPoint: path, fsName: fs, autorunLabel: autorun, isUEFINTFS: uefiNTFS)
        p.counted = isCounted(content: content, mediaName: (desc[kDADiskDescriptionMediaNameKey as String] as? String) ?? "",
                              volumeName: name)
        return p
    }

    /// get_token_data_file("label", autorun.inf)
    static func autorunLabel(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), d.count < 65536 else { return nil }
        let text = String(decoding: d, as: UTF8.self)
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            if t[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "label" {
                return t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    static func searchParents(_ e: io_object_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(e, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    }

    static func hasAncestor(_ e: io_object_t, className: String) -> Bool {
        var cur = e
        IOObjectRetain(cur)
        while true {
            var parent: io_object_t = 0
            let r = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent)
            IOObjectRelease(cur)
            if r != KERN_SUCCESS || parent == 0 { return false }
            if IOObjectConformsTo(parent, className) != 0 { IOObjectRelease(parent); return true }
            cur = parent
        }
    }

    static func hasMediaAncestor(_ e: io_object_t) -> Bool { hasAncestor(e, className: "IOMedia") }

    /// The physical whole disk (topmost whole IOMedia) that backs a BSD device, e.g. disk3s1s1 → disk0.
    public static func physicalWholeDisk(ofBSD bsd: String) -> String? {
        let m = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard m != 0 else { return nil }
        var found: String?
        var cur: io_object_t = m
        while true {
            if IOObjectConformsTo(cur, "IOMedia") != 0,
               (IORegistryEntryCreateCFProperty(cur, "Whole" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool) == true,
               let n = IORegistryEntryCreateCFProperty(cur, "BSD Name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                found = n
            }
            var parent: io_object_t = 0
            let r = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent)
            IOObjectRelease(cur)
            if r != KERN_SUCCESS || parent == 0 { break }
            cur = parent
        }
        return found
    }

    /// IORegistryEntryGetRegistryEntryID(): unique per IOMedia instance until the Mac restarts (0 on failure).
    public static func registryID(_ e: io_object_t) -> UInt64 {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(e, &id) == KERN_SUCCESS ? id : 0
    }

    /// What the helper checks before opening a node of the target by name: the IOMedia behind `bsd` (diskN or
    /// diskNsM) now, with the registry entry ID of the whole disk it belongs to. nil when there is no such node.
    public static func node(bsd: String) -> TargetPolicy.Node? {
        let m = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard m != 0 else { return nil }
        func prop<T>(_ e: io_object_t, _ k: String) -> T? {
            IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
        }
        var n = TargetPolicy.Node()
        n.whole = prop(m, "Whole") ?? false
        n.offset = (prop(m, "Base") as NSNumber?)?.uint64Value ?? 0
        n.size = (prop(m, "Size") as NSNumber?)?.uint64Value ?? 0
        let major = (prop(m, "BSD Major") as NSNumber?)?.int32Value ?? -1
        let minor = (prop(m, "BSD Minor") as NSNumber?)?.int32Value ?? -1
        n.device = major < 0 || minor < 0 ? nil : (major << 24) | minor
        // The nearest whole IOMedia, this one included
        var cur = m
        while true {
            if IOObjectConformsTo(cur, "IOMedia") != 0, prop(cur, "Whole") == true {
                n.wholeRegistryID = registryID(cur)
                IOObjectRelease(cur)
                break
            }
            var parent: io_object_t = 0
            let r = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent)
            IOObjectRelease(cur)
            if r != KERN_SUCCESS || parent == 0 { break }
            cur = parent
        }
        return n
    }

    /// BSD device of the volume holding `path` ("/" → disk3s1s1).
    public static func bsdName(ofVolumeAt path: String) -> String? {
        var st = statfs()
        guard statfs(path, &st) == 0 else { return nil }
        let dev = withUnsafePointer(to: &st.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
        guard dev.hasPrefix("/dev/") else { return nil }
        return String(dev.dropFirst(5))
    }

    /// The physical disks Rufus must never list: the system disk and the disk the app runs from.
    public static func excludedDisks(appPath: String = Bundle.main.bundlePath) -> Set<String> {
        var s = Set<String>()
        for p in ["/", "/System/Volumes/Data", appPath] {
            if let b = bsdName(ofVolumeAt: p), let w = physicalWholeDisk(ofBSD: b) { s.insert(w) }
        }
        return s
    }
}
