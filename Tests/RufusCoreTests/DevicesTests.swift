import Foundation
import Testing
import DiskArbitration
@testable import RufusCore

@Suite struct DevicesTests {
    static let hu = Localization(file: LocalizationTests.file, code: "hu-HU")
    static let en = Localization(file: LocalizationTests.file, code: "en-US")

    static func usb(_ n: Int, size: UInt64, parts: [RawPartition] = [], vid: Int = 0x0781, pid: Int = 0x5581,
                    vendor: String = "SanDisk", model: String = "Ultra", removable: Bool = true) -> RawDisk {
        RawDisk(bsdName: "disk\(n)", number: n, vendor: vendor, model: model, size: size, removable: removable,
                isUSB: true, vid: vid, pid: pid, partitions: parts)
    }

    static func vol(_ bsd: String, _ name: String, mounted: Bool = true, fs: String = "FAT32") -> RawPartition {
        RawPartition(bsdName: bsd, volumeName: name, mountPoint: mounted ? "/Volumes/\(name)" : nil, fsName: fs)
    }

    @Test func namingFormats() {
        var o = DeviceListOptions()
        let disks = [
            Self.usb(4, size: 16_008_609_792, parts: [Self.vol("disk4s1", "KINGSTON")]),
            Self.usb(5, size: 31_004_295_168, parts: [Self.vol("disk5s1", "A"), Self.vol("disk5s2", "B")]),
            Self.usb(6, size: 4_000_000_000, parts: [Self.vol("disk6s1", "", mounted: false)]),
        ]
        let l = RufusDevices.build(disks, options: o, loc: Self.hu)
        // ascending size order
        #expect(l.map(\.bsdName) == ["disk6", "disk4", "disk5"])
        #expect(l[0].displayName == "NO_LABEL (Lemez 6) [4GB]")
        #expect(l[1].displayName == "KINGSTON (disk4s1) [16 GB]")
        #expect(l[2].displayName == "Több partíció (disk5s1) (disk5s2) [32 GB]")
        #expect(l[1].name == "SanDisk Ultra USB Device")
        #expect(RufusDevices.tooltip(l[1], loc: Self.hu) == "SanDisk Ultra USB Device (14.9 GB)")
    }

    @Test func eliminations() {
        var o = DeviceListOptions()
        let internalSSD = RawDisk(bsdName: "disk0", number: 0, vendor: "APPLE", model: "SSD", size: 500_000_000_000,
                                  removable: false, isUSB: false)
        let tiny = Self.usb(7, size: 4 * 1024 * 1024)
        let empty = Self.usb(8, size: 0)
        let usbHDD = Self.usb(9, size: 2_000_000_000_000, vendor: "WD", model: "Elements", removable: false)
        let image = RawDisk(bsdName: "disk10", number: 10, vendor: "Apple", model: "Disk Image", size: 4 * (1 << 30),
                            removable: false, isUSB: false, isVHD: true)
        let stick = Self.usb(11, size: 16_000_000_000)
        let sd = RawDisk(bsdName: "disk12", number: 12, vendor: "", model: "SDXC Reader", size: 64_000_000_000,
                         removable: true, isUSB: false, isCard: true)
        var systemImage = image
        systemImage.bsdName = "disk13"; systemImage.number = 13; systemImage.isSystemImage = true
        let all = [internalSSD, tiny, empty, usbHDD, image, stick, sd, systemImage]
        // Disk images are listed by default, as Rufus lists VHDs (enable_VHDs = TRUE, rufus.c:129); never the ones
        // macOS attached itself
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk10", "disk11", "disk12"])
        o.enableHDDs = true
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk10", "disk11", "disk12", "disk9"])
        // Alt-G
        o.enableVHDs = false
        #expect(!RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName).contains("disk10"))
        o.excludedDisks = ["disk11"]
        #expect(!RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName).contains("disk11"))
    }

    @Test func hddScore() {
        // fixed (+3), > 800 GB (+15), > 1800 GB (+15)
        let d = Self.usb(1, size: 2_000_000_000_000, vid: 0x1234, pid: 0x1, vendor: "", model: "x", removable: false)
        #expect(RufusDevices.hddScore(d, friendlyName: "x USB Device") == 33)
        // small removable stick: -15
        let s = Self.usb(2, size: 16_000_000_000, vid: 0x1234, pid: 0x1, vendor: "", model: "x")
        #expect(RufusDevices.hddScore(s, friendlyName: "x USB Device") == -15)
    }

    @Test func properUnits() {
        var o = DeviceListOptions()
        o.useFakeUnits = false
        let l = RufusDevices.build([Self.usb(4, size: 16_008_609_792, parts: [Self.vol("disk4s1", "K")])], options: o, loc: Self.en)
        #expect(l[0].displayName == "K (disk4s1) [14.9 GB]")
        #expect(l[0].selectedDriveInfo.fsName == "FAT32")
        #expect(l[0].selectedDriveInfo.deviceNumber == 0x84)
    }

    @Test func probeDoesNotListTheBootDisk() {
        let ex = RufusDevices.excludedDisks()
        #expect(!ex.isEmpty)
        let l = RufusDevices.build(RufusDevices.probe(), options: { var o = DeviceListOptions(); o.excludedDisks = ex; o.enableHDDs = true; return o }(), loc: Self.en)
        #expect(!l.contains { ex.contains($0.bsdName) })
    }

    /// DA descriptions as macOS reports them (keys from DADisk.h; values as `diskutil info -plist` shows them).
    static func desc(proto: String, isInternal: Bool, removable: Bool, ejectable: Bool, size: UInt64,
                     vendor: String = "Samsung", model: String = "SSD 990 PRO") -> [String: Any] {
        [(kDADiskDescriptionDeviceProtocolKey as String): proto, (kDADiskDescriptionDeviceInternalKey as String): isInternal,
         (kDADiskDescriptionMediaRemovableKey as String): removable, (kDADiskDescriptionMediaEjectableKey as String): ejectable,
         (kDADiskDescriptionMediaSizeKey as String): NSNumber(value: size), (kDADiskDescriptionMediaWritableKey as String): true,
         (kDADiskDescriptionDeviceVendorKey as String): vendor, (kDADiskDescriptionDeviceModelKey as String): model,
         (kDADiskDescriptionMediaContentKey as String): "GUID_partition_scheme", (kDADiskDescriptionMediaNameKey as String): model]
    }

    static func raw(_ bsd: String, _ desc: [String: Any], vid: Int = -1, pid: Int = -1) -> RawDisk {
        RufusDevices.rawDisk(bsdName: bsd, description: desc, vid: vid, pid: pid, isUAS: false)
    }

    /// dev.c:948-955: non-USB drives set for surprise removal are listed with Ctrl-Alt-F (which also turns on the
    /// HDD listing, rufus.c:4238-4256); internal ones never are.
    @Test func thunderboltAndPCIeDrives() {
        let tbNVMe = Self.raw("disk12", Self.desc(proto: "PCI-Express", isInternal: false, removable: false, ejectable: true,
                                                   size: 1_000_204_886_016))
        let tbSATA = Self.raw("disk13", Self.desc(proto: "SATA", isInternal: false, removable: false, ejectable: false,
                                                   size: 240_057_409_536, vendor: "", model: "KINGSTON SA400S37240G"))
        let tbSmall = Self.raw("disk14", Self.desc(proto: "Thunderbolt", isInternal: false, removable: false, ejectable: true,
                                                    size: 64_000_000_000, vendor: "", model: "Flash"))
        let internalSSD = Self.raw("disk0", Self.desc(proto: "Apple Fabric", isInternal: true, removable: false, ejectable: false,
                                                       size: 500_000_000_000, vendor: "", model: "APPLE SSD AP0512Z"))
        let internalPCIe = Self.raw("disk1", Self.desc(proto: "PCI-Express", isInternal: true, removable: false, ejectable: false,
                                                        size: 64_000_000_000))
        let usbStick = Self.raw("disk10", Self.desc(proto: "USB", isInternal: false, removable: true, ejectable: true,
                                                     size: 15_502_147_584, vendor: "Kingston", model: "DataTraveler 3.0"),
                                vid: 0x0951, pid: 0x1666)
        let image = Self.raw("disk4", Self.desc(proto: "Disk Image", isInternal: false, removable: true, ejectable: true,
                                                 size: 4 << 30, vendor: "Apple", model: "Disk Image"))
        #expect(tbNVMe.removalPolicyRemovable && !tbNVMe.removable && !tbNVMe.isUSB && tbNVMe.vid == -1)
        #expect(tbSATA.removalPolicyRemovable && tbSmall.removalPolicyRemovable)
        #expect(!internalSSD.removalPolicyRemovable && !internalPCIe.removalPolicyRemovable)
        #expect(usbStick.isUSB && usbStick.vid == 0x0951 && image.isVHD)
        #expect(tbNVMe.mediaName == "SSD 990 PRO" && tbNVMe.partitionStyle == 1)
        let all = [tbNVMe, tbSATA, tbSmall, internalSSD, internalPCIe, usbStick, image]
        var o = DeviceListOptions()
        // Disk images are listed by default, as Rufus lists VHDs (dev.c:944); Alt-G hides them
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk4", "disk10"])
        o.enableVHDs = false
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk10"])
        // Alt-F alone (List USB Hard Drives) does not list non-USB drives
        o.enableHDDs = true
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk10"])
        // Ctrl-Alt-F without the HDD listing: only the drives IsHDD() scores <= 0 (1 TB scores +3 fixed, +15 size)
        o.enableHDDs = false
        o.listNonUSBRemovable = true
        #expect(RufusDevices.build(all, options: o, loc: Self.en).map(\.bsdName) == ["disk10", "disk14", "disk13"])
        // Ctrl-Alt-F as the app applies it (HDDs on too): every external drive, never an internal one
        o.enableHDDs = true
        let l = RufusDevices.build(all, options: o, loc: Self.en)
        #expect(l.map(\.bsdName) == ["disk10", "disk14", "disk13", "disk12"])
        #expect(l.last?.name == "Samsung SSD 990 PRO" && l.last?.selectedDriveInfo.fixedMedia == true)
    }
}
