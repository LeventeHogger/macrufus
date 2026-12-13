import Foundation
import Testing
@testable import RufusCore

/// Expected values are derived by hand from rufus.c (4.16) for each case (see the comments).
@Suite struct UIRulesTests {
    static let file = LocalizationTests.file
    static let en = Localization(file: file, code: "en-US")
    static let hu = Localization(file: file, code: "hu-HU")

    static func drive(_ size: UInt64, fs: String = "FAT32", label: String = "NO_LABEL") -> SelectedDriveInfo {
        var d = SelectedDriveInfo()
        d.deviceNumber = 0x81
        d.diskSize = size
        d.sectorSize = 512
        d.partitionStyle = 0
        d.nPartitions = 1
        d.fsName = fs
        d.label = label
        return d
    }

    /// A Windows 11 ISO: bootmgr (BIOS + EFI), x64 EFI, install.wim
    static func win11(has4GB: UInt8 = 0) -> ImgReport {
        var r = ImgReport()
        r.label = "CCCOMA_X64FRE_EN-US_DV9"
        r.isISO = true
        r.hasBootmgr = true
        r.hasBootmgrEFI = true
        r.hasEFI = 0x0004
        r.wininstIndex = 1
        r.wininstPath = ["/sources/install.wim"]
        r.has4GBFile = has4GB
        r.winVersion = WinVersion(major: 11, minor: 0, build: 26100)
        r.imageSize = 5 * (1 << 30)
        r.projectedSize = r.imageSize
        return r
    }

    static func ui(_ loc: Localization = en, size: UInt64 = 16_008_609_792) -> RufusUI {
        var u = RufusUI(loc: loc)
        u.setBootOptions(shortImagePath: nil)
        u.enableControls(true, remove: false)
        u.deviceChanged(deviceIndex: 0, drive: drive(size))
        return u
    }

    static func withImage(_ r: ImgReport, size: UInt64 = 16_008_609_792, dual: Bool = false) -> RufusUI {
        var u = ui(size: size)
        u.allowDualUEFIBIOS = dual
        u.imagePath = "/tmp/win11.iso"
        u.img = r
        u.selectionDefault = .image
        u.imageScanned(shortImagePath: "win11.iso")
        return u
    }

    @Test func bootListDefaultAndAdvanced() {
        var u = RufusUI(loc: Self.hu)
        u.setBootOptions(shortImagePath: nil)
        #expect(u.bootCombo.items.map(\.text) == ["Nem bootolható", "Lemez vagy ISO képfájl (Kérlek, válassz!)", "MS-DOS", "FreeDOS"])
        #expect(u.bootCombo.selected == 1)
        u.advancedModeDevice = true
        u.setBootOptions(shortImagePath: nil)
        #expect(u.bootCombo.items.map(\.text).suffix(6) == ["Syslinux 4.07", "Syslinux 6.04", "ReactOS", "Grub 2.16", "Grub4DOS 0.4.6a", "UEFI:NTFS"])
        // An advanced boot type falls back to the image entry when advanced mode is turned off
        u.selectionDefault = .grub2
        u.advancedModeDevice = false
        u.setBootOptions(shortImagePath: nil)
        #expect(u.selectionDefault == .image && u.bootCombo.selected == 1)
    }

    @Test func noImageStartDisabledButCombosPopulated() {
        let u = Self.ui()
        #expect(!u.startEnabled)
        #expect(u.partitionCombo.items.map(\.text) == ["MBR", "GPT"])
        #expect(u.targetCombo.items.map(\.text) == ["BIOS (or UEFI-CSM)", "UEFI (non CSM)"])
        #expect(!u.labelEnabled && !u.quickFormat.enabled)
        #expect(u.fsCombo.count > 0)
        #expect(!u.hashEnabled)
    }

    @Test func nonBootable16GB() {
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "FAT32")
        #expect(u.partitionCombo.items.map(\.text) == ["MBR", "GPT", "Super Floppy Disk"])
        #expect(u.targetCombo.items.map(\.text) == ["BIOS or UEFI"])
        #expect(u.fsCombo.items.map(\.text) == ["FAT32 (Default)", "NTFS", "UDF", "exFAT"])
        #expect(u.fsCombo.curText == "FAT32 (Default)")
        // 16 GB (decimal) < 16 GiB * 1.011 → 8 KB default
        #expect(u.clusterCombo.curText == "8192 bytes (Default)")
        #expect(u.startEnabled)
        #expect(u.label == "16 GB")
        // CSM "?" hidden: no BIOS (or UEFI-CSM) entry and target is not UEFI
        #expect(!u.csmHelpVisible)
    }

    @Test func nonBootable64GBLargeFAT32QuickForced() {
        var u = Self.ui(size: 62_008_590_336)
        u.bootSelectionChanged(index: 0, driveFSName: "exFAT")
        #expect(u.fsCombo.items.map(\.text) == ["Large FAT32 (Default)", "NTFS", "UDF", "exFAT"])
        #expect(u.fsCombo.curText == "exFAT")     // drive's current FS preselected until the user picks one
        u.selectFileSystem(index: 0)
        #expect(u.quickFormat.checked && !u.quickFormat.enabled)
        #expect(u.clusterCombo.items.map(\.text) == ["16 kilobytes", "32 kilobytes (Default)", "64 kilobytes"])
        #expect(u.label == "64 GB")
    }

    /// IsRefsAvailable(): fixed media and VDS (Alt-V); 4 KB or 64 KB clusters, quick format only
    @Test func refsOnFixedDrivesWithVDS() {
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "FAT32")
        u.useVDS = true
        u.setFileSystemAndClusterSize(nil)
        #expect(!u.fsCombo.items.map(\.text).contains("ReFS"))      // removable
        var d = u.drive
        d.fixedMedia = true
        u.deviceChanged(deviceIndex: 0, drive: d)
        #expect(u.fsCombo.items.map(\.text) == ["FAT32 (Default)", "NTFS", "UDF", "exFAT", "ReFS"])
        u.selectFileSystem(index: 4)
        #expect(u.clusterCombo.items.map(\.text) == ["4096 bytes (Default)", "64 kilobytes"])
        #expect(u.quickFormat.checked && !u.quickFormat.enabled)
        u.useVDS = false
        u.setFileSystemAndClusterSize(nil)
        #expect(!u.fsCombo.items.map(\.text).contains("ReFS"))
        // 512 MB and up (rufus.c:570); from 16 TB, 64 KB only
        #expect(RufusUI.computeClusterSizes(diskSize: 511 << 20, advancedFormat: false, refs: true)[5].allowed == 0)
        let big = RufusUI.computeClusterSizes(diskSize: 16 << 40, advancedFormat: false, refs: true)[5]
        #expect(big.allowed == 0x10000 && big.def == 0x10000)
    }

    @Test func nonBootable2GBHasFAT16() {
        var u = Self.ui(size: 2_000_000_000)
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.fsCombo.items.map(\.text) == ["FAT (Default)", "FAT32", "NTFS", "UDF", "exFAT"])
        #expect(u.label == "2GB")
    }

    @Test func advancedFormatAddsExt() {
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "")
        u.advancedFormatToggled()
        #expect(u.fsCombo.items.map(\.text) == ["FAT32 (Default)", "NTFS", "UDF", "exFAT", "ext2", "ext3"])
    }

    @Test func windows11ISONoLargeFile() {
        let u = Self.withImage(Self.win11())
        #expect(u.partitionCombo.curText == "GPT")
        #expect(u.targetCombo.items.map(\.text) == ["UEFI (non CSM)"])
        #expect(u.fsCombo.items.map(\.data) == [1, 2])
        #expect(u.fsCombo.curText == "FAT32 (Default)")
        #expect(u.label == "CCCOMA_X64FRE_EN-US_DV9")
        #expect(u.startEnabled && u.hashEnabled)
        #expect(u.imageOptionRowVisible)
        #expect(u.imageOptionCombo.items.map(\.text) == ["Standard Windows installation", "Windows To Go"])
        #expect(u.csmHelpVisible)
    }

    @Test func windows11ISOWith4GBInstallWim() {
        let u = Self.withImage(Self.win11(has4GB: 0x11))
        // Not FAT32 compatible without dual mode → NTFS only, no "(Default)" marker
        #expect(u.fsCombo.items.map(\.text) == ["NTFS"])
        let d = Self.withImage(Self.win11(has4GB: 0x11), dual: true)
        #expect(d.partitionCombo.curText == "MBR")
        #expect(d.targetCombo.items.map(\.text) == ["BIOS or UEFI"])
        #expect(d.fsCombo.items.map(\.text) == ["FAT32 (Default)", "NTFS"])
        #expect(d.fsCombo.curText == "NTFS")       // SetFSFromISO: has_4GB_file → NTFS
    }

    @Test func windowsMBRSwitchesToBIOS() {
        var u = Self.withImage(Self.win11())
        u.partitionChanged(index: 0)
        #expect(u.partitionCombo.curText == "MBR")
        #expect(u.targetCombo.items.map(\.text) == ["BIOS (or UEFI-CSM)"])
        // Windows + BIOS target, no dual mode → FAT not allowed
        #expect(u.fsCombo.items.map(\.text) == ["NTFS"])
        #expect(u.oldBIOSFixes.enabled)
        #expect(!u.uefiValidation.enabled)
    }

    @Test func pureDDImageDisablesCombosButNotBadBlocks() {
        var r = ImgReport()
        r.isBootableImg = 1
        r.imageSize = 1 << 30
        var u = Self.ui()
        u.imagePath = "/tmp/x.img"
        u.img = r
        u.imageScanned(shortImagePath: "x.img")
        #expect(!u.partitionCombo.enabled && !u.fsCombo.enabled && !u.labelEnabled)
        #expect(u.badBlocks.enabled)
        // The passes combo follows actual_enable_bb, whether the box is checked or not (rufus.c:857)
        #expect(!u.badBlocks.checked && u.passesCombo.enabled)
        #expect(!u.quickFormat.enabled && !u.quickFormat.checked)
        #expect(u.startEnabled)
        #expect(u.bootCombo.items[1].text == "x.img")
    }

    /// selection_default becomes BT_IMAGE for DD images too (rufus.c:1402): Non bootable → .img → Non bootable
    /// again is a real boot selection change
    @Test func ddImageAfterNonBootableSetsSelectionDefault() {
        var r = ImgReport()
        r.isBootableImg = 1
        r.imageSize = 1 << 30
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.selectionDefault == .nonBootable)
        u.imageScanSetsSelectionDefault(r)
        #expect(u.selectionDefault == .image)
        u.imagePath = "/tmp/x.img"
        u.img = r
        u.imageScanned(shortImagePath: "x.img")
        #expect(!u.fsCombo.enabled)
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.partitionCombo.enabled && u.fsCombo.enabled && u.labelEnabled)
        #expect(u.quickFormat.checked && u.quickFormat.enabled)
        #expect(u.fsCombo.items.map(\.text) == ["FAT32 (Default)", "NTFS", "UDF", "exFAT"])
    }

    /// A .wim after Non bootable: selection_default = BT_IMAGE (rufus.c:1367), Windows To Go only → NTFS only
    @Test func wimAfterNonBootableIsNTFSOnly() {
        var r = ImgReport()
        r.isWindowsImg = true
        r.hasEFI = 0x0005
        r.hasBootmgrEFI = true
        r.wininstIndex = 1
        r.winVersion = WinVersion(major: 11, minor: 0, build: 26100)
        r.imageSize = 5 * (1 << 30)
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "")
        u.imageScanSetsSelectionDefault(r)
        u.imagePath = "/tmp/install.wim"
        u.img = r
        u.imageScanned(shortImagePath: "install.wim")
        #expect(u.imageOptionCombo.items.map(\.data) == [ImageOption.winToGo.rawValue])
        #expect(u.fsCombo.items.map(\.data) == [FileSystemType.ntfs.rawValue])
        // An image that is neither (scan failure paths) leaves selection_default alone
        var v = Self.ui()
        v.bootSelectionChanged(index: 0, driveFSName: "")
        v.imageScanSetsSelectionDefault(ImgReport())
        #expect(v.selectionDefault == .nonBootable)
    }

    /// Alt-I rescans the image with dont_display_image_name: UpdateImage(TRUE) leaves the boot selection as it was
    /// (rufus.c:1458-1468)
    @Test func altIRescanKeepsBootSelection() {
        var r = ImgReport()
        r.isBootableImg = 1
        r.imageSize = 1 << 30
        var u = Self.ui()
        u.imagePath = "/tmp/x.img"
        u.img = r
        u.imageScanned(shortImagePath: "x.img")
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.bootType == .nonBootable)
        u.imageScanned(shortImagePath: "x.img", dontDisplayImageName: true)
        #expect(u.bootCombo.selected == 0 && u.bootType == .nonBootable && u.bootCombo.items[1].text == "x.img")
        u.imageScanned(shortImagePath: "x.img")
        #expect(u.bootCombo.selected == 1 && u.bootType == .image)
    }

    @Test func userLabelPreservedUntilNewImage() {
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "")
        u.labelEditedByUser("MINE")
        u.deviceChanged(deviceIndex: 0, drive: Self.drive(32_000_000_000))
        #expect(u.label == "MINE")
        u.imagePath = "/tmp/w.iso"
        u.img = Self.win11()
        u.imageScanned(shortImagePath: "w.iso")
        #expect(u.label == "CCCOMA_X64FRE_EN-US_DV9")
    }

    @Test func noDeviceEmptiesCombos() {
        var u = RufusUI(loc: Self.en)
        u.setBootOptions(shortImagePath: nil)
        u.deviceChanged(deviceIndex: -1, drive: nil)
        #expect(u.partitionCombo.count == 0 && u.targetCombo.count == 0 && u.fsCombo.count == 0)
        #expect(u.label == "")
        u.enableControls(true, remove: false)
        #expect(!u.startEnabled && !u.saveEnabled && u.bootEnabled && u.deviceEnabled)
    }

    /// Unplugging the last drive: PopulateProperties() keeps the combos, the hot-plug handler empties them
    /// (rufus.c:2819-2824)
    @Test func hotplugLeftNoDeviceEmptiesCombos() {
        var u = Self.withImage(Self.win11())
        #expect(u.partitionCombo.count > 0 && u.fsCombo.count > 0 && u.clusterCombo.count > 0 && u.csmHelpVisible)
        u.persistenceUnitSelection = 1
        u.deviceChanged(deviceIndex: -1, drive: nil)
        #expect(u.partitionCombo.count > 0)      // stale until the hot-plug handler runs
        u.hotplugLeftNoDevice()
        #expect(u.partitionCombo.count == 0 && u.targetCombo.count == 0)
        #expect(u.fsCombo.count == 0 && u.clusterCombo.count == 0)
        #expect(!u.csmHelpVisible && u.persistenceUnitSelection == -1)
    }

    @Test func hungarianStrings() {
        var u = Self.ui(Self.hu)
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.passesCombo.items.map(\.text) == ["1 menet", "2 menet ", "4 menet SLC NAND típushoz",
                                                     "4 menet MLC NAND típushoz", "4 menet TLC NAND típushoz"])
        #expect(u.passesTooltip == "Teszt minta: 0x55")
        u.passesCombo.selected = 4
        #expect(u.passesTooltip == "Teszt minta: 0x00, 0xFF, 0x1C71C7, 0xE38E38")
        #expect(u.fsCombo.curText == "FAT32 (Alapértelmezett)")
        #expect(u.clusterCombo.curText == "8192 bájt (Alapértelmezett)")
        let labels = u.clusterSizeLabels()
        #expect(labels.count == 18)
        #expect(labels[5] == "8192 bájt" && labels[6] == "16 kilobájt" && labels[15] == "8192 kilobájt" && labels[16] == "16 megabájt")
        #expect(u.targetCombo.items.map(\.text) == ["BIOS vagy UEFI"])
    }

    @Test func checkboxMemoryRestoresState() {
        var u = Self.ui()
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.extendedLabel.checked && u.extendedLabel.enabled)
        u.advancedFormatToggled()
        // ext2 disables extended label (state saved, unchecked), back to FAT32 restores it
        u.selectFileSystem(index: u.fsCombo.items.firstIndex { $0.data == FileSystemType.ext2.rawValue }!)
        #expect(!u.extendedLabel.enabled && !u.extendedLabel.checked)
        u.selectFileSystem(index: 0)
        #expect(u.extendedLabel.enabled && u.extendedLabel.checked)
    }

    @Test func gptForcedAbove2TB() {
        var u = Self.ui(size: 3 * (1 << 40))
        u.bootSelectionChanged(index: 0, driveFSName: "")
        #expect(u.partitionCombo.curText == "GPT")
        #expect(u.fsCombo.items.first?.text == "NTFS (Default)")   // no FAT32 ≥ 2 TB
    }

    /// BootCheckThread's "Incompatible FS and ISO" check for a BIOS target (rufus.c:1686-1690, MSG_092/MSG_096)
    @Test func biosTargetIncompatible() {
        let w = Self.win11()
        // A Windows ISO on FAT is refused unless Alt-E (dual UEFI/BIOS) is on, EFI bootable or not
        #expect(w.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: false))
        #expect(!w.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: true))
        #expect(!w.biosTargetIncompatible(fileSystem: .ntfs, allowDualUEFIBIOS: false))
        // NTFS: refused without Windows, GRUB or a Syslinux 6+
        var sl = ImgReport()
        sl.slVersion = 0x0603
        #expect(!sl.biosTargetIncompatible(fileSystem: .ntfs, allowDualUEFIBIOS: false))
        sl.slVersion = 0x0410
        #expect(sl.biosTargetIncompatible(fileSystem: .ntfs, allowDualUEFIBIOS: false))
        #expect(!sl.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: false))
        var ros = ImgReport()
        ros.reactosPath = "/loader/setupldr.sys"
        #expect(ros.biosTargetIncompatible(fileSystem: .ntfs, allowDualUEFIBIOS: false))
        #expect(!ros.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: false))
        var grub = ImgReport()
        grub.hasGrub2 = 1
        #expect(!grub.biosTargetIncompatible(fileSystem: .ntfs, allowDualUEFIBIOS: false))
        // FAT: refused for an image with nothing to boot from, unless it is EFI bootable or Alt-E is on
        var none = ImgReport()
        #expect(none.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: false))
        #expect(!none.biosTargetIncompatible(fileSystem: .fat32, allowDualUEFIBIOS: true))
        none.hasEFI = 0x0004
        #expect(!none.biosTargetIncompatible(fileSystem: .fat16, allowDualUEFIBIOS: false))
        #expect(!none.biosTargetIncompatible(fileSystem: .exfat, allowDualUEFIBIOS: false))
    }

    /// The else-if after MSG_096 (rufus.c:1694-1697): KolibriOS on FAT16 is MSG_099/MSG_189
    @Test func biosTargetErrorKolibriOS() {
        var k = ImgReport()
        k.hasKolibrios = true
        #expect(k.biosTargetError(fileSystem: .fat16, allowDualUEFIBIOS: false)! == (99, 189))
        #expect(k.biosTargetError(fileSystem: .fat32, allowDualUEFIBIOS: false) == nil)
        // MSG_096 comes first
        #expect(k.biosTargetError(fileSystem: .ntfs, allowDualUEFIBIOS: false)! == (92, 96))
        #expect(ImgReport().biosTargetError(fileSystem: .fat16, allowDualUEFIBIOS: false)! == (92, 96))
        var sl = ImgReport()
        sl.slVersion = 0x0603
        #expect(sl.biosTargetError(fileSystem: .fat16, allowDualUEFIBIOS: false) == nil)
    }

    /// BootCheckThread's revoked bootloader alert (rufus.c:1544-1557)
    @Test func revokedBootloaderAlert() {
        var r = ImgReport()
        #expect(r.revokedBootloaderAlert == nil)
        r.hasSecurebootBootloader = 1                 // signed, not revoked
        #expect(r.revokedBootloaderAlert == nil)
        r.hasSecurebootBootloader = 1 | 1 << 2        // Windows SSP only: MSG_341 "Error code: 0xc0000428"
        #expect(r.revokedBootloaderAlert == .ssp)
        r.hasSecurebootBootloader = 1 << 1            // UEFI DBX
        #expect(r.revokedBootloaderAlert == .generic)
        r.hasSecurebootBootloader = 1 << 2 | 1 << 3   // SSP and SBAT
        #expect(r.revokedBootloaderAlert == .generic)
        r.hasSecurebootBootloader = 0x11              // SVN, signed
        #expect(r.revokedBootloaderAlert == .generic)
    }
}
