import Foundation

// Pure port of the main-dialog population and enable rules of Rufus 4.16 (rufus.c):
// SetBootOptions, SetPartitionSchemeAndTargetSystem, SetAllowedFileSystems, SetClusterSizes,
// SetFileSystemAndClusterSize, SetFSFromISO, SetProposedLabel, Enable{OldBiosFixes,UefiValidation,
// ExtendedLabel,QuickFormat,BootOptions,Controls}, PopulateProperties, ToggleImageOptions (state part)
// and the WM_COMMAND handlers of the combos/toggles.
//
// The Win32 combo boxes and check boxes are modelled as value types so the rules can be tested; the GUI
// renders `RufusUI` and forwards user actions to the handler methods.

public struct ComboItem: Equatable, Sendable {
    public var text: String
    public var data: Int
    public init(_ text: String, _ data: Int) { self.text = text; self.data = data }
}

/// A Win32 dropdown list: items with item data, a current selection (-1 = none) and an enabled state.
public struct Combo: Equatable, Sendable {
    public var items: [ComboItem] = []
    public var selected = -1
    public var enabled = true
    public init() {}
    public var count: Int { items.count }
    public var curData: Int? { selected >= 0 && selected < items.count ? items[selected].data : nil }
    public var curText: String { selected >= 0 && selected < items.count ? items[selected].text : "" }
    public mutating func reset() { items = []; selected = -1 }
    public mutating func add(_ t: String, _ d: Int) { items.append(ComboItem(t, d)) }
    /// SetComboEntry (ui.c:88-105): select the item with `data`, else the first item.
    public mutating func setEntry(_ data: Int) {
        if let i = items.firstIndex(where: { $0.data == data }) { selected = i } else { selected = items.isEmpty ? -1 : 0 }
    }
    /// ComboBox_SetCurSel: an out of range index fails and selects nothing.
    public mutating func setCurSel(_ i: Int) { selected = (i >= 0 && i < items.count) ? i : -1 }
}

/// A msctls_trackbar32: TBM_SETRANGEMIN/MAX and TBM_SETPOS (which clamps to the range).
public struct Trackbar: Equatable, Sendable {
    public var min: Int64 = 0, max: Int64 = 0
    public private(set) var pos: Int64 = 0
    public var enabled = true
    public init() {}
    public mutating func setRange(_ lo: Int64, _ hi: Int64) { min = lo; max = hi; setPos(pos) }
    public mutating func setPos(_ p: Int64) { pos = Swift.min(Swift.max(p, min), max) }
}

public struct CheckBox: Equatable, Sendable {
    public var checked = false
    public var enabled = true
    public var visible = true
    public init(checked: Bool = false) { self.checked = checked }
}

/// The SelectedDrive fields the rules read (drive.c GetDrivePartitionData).
public struct SelectedDriveInfo: Equatable, Sendable {
    public var deviceNumber = 0
    public var diskSize: UInt64 = 0
    public var sectorSize: UInt32 = 512
    public var partitionStyle: Int = 0          // PARTITION_STYLE_MBR/GPT/RAW
    public var nPartitions = 0
    public var fixedMedia = false
    public var fsName = ""                      // current file system of the first partition ("FAT32", "NTFS", "exFAT"…)
    public var label = "NO_LABEL"               // rufus_drive[].label
    public init() {}
}

public enum RufusConst {
    public static let KBy: UInt64 = 1024, MBy: UInt64 = 1024 * 1024, GBy: UInt64 = 1 << 30, TBy: UInt64 = 1 << 40
    public static let fileSystemLabel = ["FAT", "FAT32", "NTFS", "UDF", "exFAT", "ReFS", "ext2", "ext3", "ext4"]
    public static let sfdName = "Super Floppy Disk"
    public static let maxClusterSizes = 18
    public static let singleClusterSizeDefault: UInt32 = 0x100
    public static let largeFAT32Size: UInt64 = 32 * GBy
    public static let maxFAT32Size: UInt64 = 2 * TBy
    public static let fat32ClusterThreshold: Float = 1.011
    public static let minExtSize: UInt64 = 256 * MBy
    public static let maxISOToESPSize: UInt64 = 1 * GBy
    public static let noLabel = "NO_LABEL"
    /// MAX_LABEL_SIZE (rufus.h:92): the longest label of any file system, in UTF-16 units
    public static let maxLabelSize = 32
    /// UTF16_TO_UTF8_SIZE(MAX_LABEL_SIZE) (rufus.h:160): the size of Rufus' UTF-8 label buffers (img_report.label,
    /// img_report.usb_label and FormatThread()'s label)
    public static let labelBufferSize = maxLabelSize * 3 + 1
    public static let fsUnknown = -1
    public static let imopWinToGoBit = 0x01, imopPersistenceBit = 0x02
    public static let flashType = ["SLC", "MLC", "TLC"]
    /// BADBLOCK_PATTERN_* (rufus.h:107-111)
    public static let badBlockPatterns: [[UInt32]] = [[0x55, 0, 0, 0], [0x55, 0xAA, 0, 0], [0x00, 0xFF, 0x55, 0xAA],
                                                      [0x00, 0xFF, 0x33, 0xCC], [0x00, 0xFF, 0x1C71C7, 0xE38E38]]
    /// Syslinux / GRUB versions shown in the boot list (res/syslinux, grub2_version.h, grub_version.h)
    public static let syslinuxVersions = ["4.07", "6.04"]
    public static let grub2Version = "2.16"
    public static let grub4dosVersion = "0.4.6a"
}

public struct ClusterSizeSpec: Equatable, Sendable { public var allowed: UInt32 = 0; public var def: UInt32 = 0 }

/// The Rufus main-dialog state.
public struct RufusUI: Sendable {
    public var loc: Localization

    // Device list (only what the rules need: whether one is selected and its properties)
    public var deviceIndex = -1
    public var drive = SelectedDriveInfo()

    // Image
    public var imagePath: String?
    public var img = ImgReport()

    // Globals (rufus.c:117-139)
    public var bootType: BootType = .image
    public var selectionDefault: BootType = .image
    public var partitionType = 0
    public var targetType = 0
    public var fsType = 0
    public var selectedFS = RufusConst.fsUnknown
    public var preselectedFS = RufusConst.fsUnknown     // -f on the command line (rufus.c preselected_fs)
    public var selectedPT = -1
    public var defaultFS = RufusConst.fsUnknown
    public var hasUEFICSM = false
    public var advancedModeDevice = false
    public var advancedModeFormat = false
    /// use_vds (Alt-V, SETTING_USE_VDS): Rufus formats through VDS, and offers ReFS only then
    public var useVDS = false
    public var allowDualUEFIBIOS = false
    public var forceLargeFAT32 = false
    public var validateMD5sum = false           // SETTING_ENABLE_RUNTIME_VALIDATION
    /// uprintf() lines of the rules, for the owner of the log to print and empty
    public var pendingLog: [String] = []
    public var opInProgress = false
    public var userChangedLabel = false
    public var imageOptions = RufusConst.imopWinToGoBit   // "We always launch with the image options displaying"
    public var imopWinSel = 0
    public var persistenceSize: UInt64 = 0
    public var clusterSize = [ClusterSizeSpec](repeating: ClusterSizeSpec(), count: 9)
    public var allowedFilesystem = [Bool](repeating: false, count: 9)

    // Controls
    public var bootCombo = Combo()
    public var partitionCombo = Combo()
    public var targetCombo = Combo()
    public var fsCombo = Combo()
    public var clusterCombo = Combo()
    public var imageOptionCombo = Combo()
    public var passesCombo = Combo()
    public var label = ""
    public var labelEnabled = true
    public var listUSBHDD = CheckBox()
    public var oldBIOSFixes = CheckBox()
    public var uefiValidation = CheckBox()
    public var quickFormat = CheckBox(checked: true)
    public var extendedLabel = CheckBox(checked: true)
    public var badBlocks = CheckBox()
    public var csmHelpVisible = false
    public var csmHelpEnabled = true
    public var startEnabled = false
    public var hashEnabled = false
    public var saveEnabled = false
    public var deviceEnabled = true, bootEnabled = true, selectEnabled = true, togglesEnabled = true, langAboutSettingsEnabled = true
    public var closeIsCancel = false
    public var imageOptionEnabled = true

    // IDC_PERSISTENCE_SLIDER / IDC_PERSISTENCE_SIZE / IDC_PERSISTENCE_UNITS (rufus.rc:49-51)
    public var persistenceUnitSelection = -1    // persistence_unit_selection (rufus.c:137)
    public var persistenceUnits = Combo()
    public var persistenceSlider = Trackbar()
    public var persistenceSizeText = ""
    public var persistenceSizeEnabled = false   // EnableWindow(IDC_PERSISTENCE_SIZE), initially FALSE (ui.c:448)
    /// TogglePersistenceControls: the units dropdown is shown and the size edit is right aligned and narrower.
    public var persistenceDisplay = false

    // The static tri-state memories of EnableOldBiosFixes/ExtendedLabel/QuickFormat
    var oldBiosMem = (checked: false, state: 0)
    var extLabelMem = (checked: false, state: 0)
    var quickMem = (checked: false, state: 0)

    public init(loc: Localization) {
        self.loc = loc
        // InitDialog: passes combo (rufus.c:2207-2213)
        for i in 1...5 {
            let msg = i == 1 ? loc.msg(34, 1) : loc.msg(35, .i(i == 2 ? 2 : 4), .s(i == 2 ? "" : loc.msg(87, .s(RufusConst.flashType[i - 3]))))
            passesCombo.add(msg, i - 1)
        }
        passesCombo.selected = 0
    }

    /// The state after a language change (rufus.c:2323-2336, 3854-3864): the process globals stay, the controls
    /// of the new main dialog start from the template, and image_options is reset ("We always launch with the image
    /// options displaying"). The caller then runs InitDialog and WM_INITDIALOG again.
    public func relaunched(loc: Localization) -> RufusUI {
        var n = RufusUI(loc: loc)
        n.drive = drive                      // SelectedDrive
        n.imagePath = imagePath
        n.img = img
        n.bootType = bootType
        n.selectionDefault = selectionDefault
        n.partitionType = partitionType
        n.targetType = targetType
        n.fsType = fsType
        n.selectedFS = selectedFS
        n.preselectedFS = preselectedFS
        n.selectedPT = selectedPT
        n.defaultFS = defaultFS
        n.hasUEFICSM = hasUEFICSM
        n.advancedModeDevice = advancedModeDevice
        n.advancedModeFormat = advancedModeFormat
        n.useVDS = useVDS
        n.allowDualUEFIBIOS = allowDualUEFIBIOS
        n.forceLargeFAT32 = forceLargeFAT32
        n.validateMD5sum = validateMD5sum
        n.opInProgress = opInProgress
        n.userChangedLabel = userChangedLabel
        n.imopWinSel = imopWinSel
        n.persistenceSize = persistenceSize
        n.persistenceUnitSelection = persistenceUnitSelection
        n.clusterSize = clusterSize
        n.allowedFilesystem = allowedFilesystem
        // The static locals of EnableOldBiosFixes / EnableExtendedLabel / EnableQuickFormat
        n.oldBiosMem = oldBiosMem
        n.extLabelMem = extLabelMem
        n.quickMem = quickMem
        return n
    }

    // MARK: Derived predicates

    var imgPresent: Bool { imagePath != nil }
    /// IS_FAT32_COMPAT
    public var isFAT32Compat: Bool {
        ((img.has4GBFile == 0 && !img.hasFatlessGrub) || (img.has4GBFile == 0x11 && allowDualUEFIBIOS)) && !img.needsNTFS
    }
    var isWindowsToGoSelected: Bool {
        bootType == .image && imgPresent && img.hasWinToGo && imageOptionCombo.curData == ImageOption.winToGo.rawValue
    }

    /// SizeToHumanReadable with the localized units (MSG_020…MSG_025).
    public func sizeToHumanReadable(_ size: UInt64, fakeUnits: Bool) -> String {
        loc.sizeToHumanReadable(size, copyToLog: false, fakeUnits: fakeUnits)
    }

    /// Text of the passes tooltip (SetPassesTooltip, ui.c:1574-1582): MSG_153 + (sel ≥ 2 ? 3 : sel).
    public var passesTooltip: String {
        let sel = max(0, passesCombo.selected)
        let p = RufusConst.badBlockPatterns[sel]
        return loc.msg(153 + (sel >= 2 ? 3 : sel), .i(Int64(p[0])), .i(Int64(p[1])), .i(Int64(p[2])), .i(Int64(p[3])))
    }

    /// The CSM help "?" tooltip (UM_UPDATE_CSM_TOOLTIP).
    public var csmTooltip: String { loc.msg(targetType == TargetType.uefi.rawValue ? 152 : 151) }

    // MARK: SetBootOptions (rufus.c:231-258)

    public mutating func setBootOptions(shortImagePath: String?) {
        bootCombo.reset()
        bootCombo.add(loc.msg(279), BootType.nonBootable.rawValue)
        bootCombo.add(imagePath == nil ? loc.msg(281, .s(loc.msg(280))) : (shortImagePath ?? ""), BootType.image.rawValue)
        bootCombo.add("MS-DOS", BootType.msdos.rawValue)
        bootCombo.add("FreeDOS", BootType.freedos.rawValue)
        if advancedModeDevice {
            bootCombo.add("Syslinux \(RufusConst.syslinuxVersions[0])", BootType.syslinuxV4.rawValue)
            bootCombo.add("Syslinux \(RufusConst.syslinuxVersions[1])", BootType.syslinuxV6.rawValue)
            bootCombo.add("ReactOS", BootType.reactos.rawValue)
            bootCombo.add("Grub \(RufusConst.grub2Version)", BootType.grub2.rawValue)
            bootCombo.add("Grub4DOS \(RufusConst.grub4dosVersion)", BootType.grub4dos.rawValue)
            bootCombo.add("UEFI:NTFS", BootType.uefiNTFS.rawValue)
        }
        if !advancedModeDevice && selectionDefault.rawValue >= BootType.syslinuxV4.rawValue { selectionDefault = .image }
        bootCombo.setEntry(selectionDefault.rawValue)
    }

    /// UpdateImage (rufus.c:1154-1176)
    public mutating func updateImage(shortImagePath: String?, imageOptionOnly: Bool = false) {
        if !imageOptionOnly {
            let text = imagePath == nil ? loc.msg(281, .s(loc.msg(280))) : (shortImagePath ?? "")
            if bootCombo.items.count > 1, bootCombo.items[1].data == BootType.image.rawValue { bootCombo.items.remove(at: 1) }
            bootCombo.items.insert(ComboItem(text, BootType.image.rawValue), at: min(1, bootCombo.items.count))
            bootCombo.setCurSel(1)
            bootType = BootType(rawValue: bootCombo.curData ?? 3) ?? .image
        }
        imageOptionCombo.reset()
        if !img.isWindowsImg { imageOptionCombo.add(loc.msg(117), ImageOption.winStandard.rawValue) }
        imageOptionCombo.add(loc.msg(118), ImageOption.winToGo.rawValue)
        imageOptionCombo.setCurSel(imopWinSel)
    }

    // MARK: SetPartitionSchemeAndTargetSystem (rufus.c:260-374)

    public mutating func setPartitionSchemeAndTargetSystem(onlyTarget: Bool) {
        var allowedPT = [true, true, false]
        var allowedTS = [true, true, false]
        if !onlyTarget { partitionCombo.reset() }
        targetCombo.reset()
        bootType = BootType(rawValue: bootCombo.curData ?? 0) ?? .nonBootable
        let wtg = isWindowsToGoSelected
        guard deviceIndex >= 0 else { return }
        switch bootType {
        case .nonBootable:
            allowedPT[2] = true
            allowedTS = [false, false, true]
        case .image:
            guard imgPresent else { break }
            if !img.isEFIBootable {
                allowedPT[1] = false
                allowedTS[1] = false
                break
            }
            if img.isBIOSBootable {
                if !img.hasWindows || allowDualUEFIBIOS || wtg { allowedTS = [false, true, true] }
                if img.hasSyslinux && (img.slVersion >> 8) < 5 && img.has4GBFile != 0 && !img.hasAnyBootmgr
                    && !img.hasWinPE && !img.hasGrub {
                    allowedPT[0] = false
                }
            } else {
                allowedTS[0] = false
            }
        case .msdos, .freedos, .syslinuxV4, .syslinuxV6, .reactos, .grub4dos, .grub2:
            allowedPT[1] = false
            allowedTS[1] = false
        case .uefiNTFS:
            allowedTS[0] = false
        }

        if !onlyTarget {
            if drive.diskSize > 2 * RufusConst.TBy { selectedPT = PartitionStyle.gpt.rawValue }
            var preferred = drive.partitionStyle
            if allowedPT[0] { partitionCombo.add("MBR", 0) }
            if allowedPT[1] { partitionCombo.add("GPT", 1) }
            if allowedPT[2] { partitionCombo.add(RufusConst.sfdName, 2) }
            if bootType == .nonBootable {
                preferred = selectedPT >= 0 ? selectedPT : 0
            } else if bootType == .uefiNTFS {
                preferred = selectedPT >= 0 ? selectedPT : 1
            } else if bootType == .image && imgPresent && (img.isISO || img.isWindowsImg) {
                if img.hasWindows && img.hasEFI != 0 {
                    preferred = allowDualUEFIBIOS ? 0 : (selectedPT >= 0 ? selectedPT : 1)
                }
                if img.isDDBootable { preferred = selectedPT >= 0 ? selectedPT : 0 }
            }
            partitionCombo.setEntry(preferred)
            partitionType = partitionCombo.curData ?? 0
        }

        hasUEFICSM = false
        if allowedTS[0] && partitionType != PartitionStyle.gpt.rawValue {
            targetCombo.add(loc.msg(31), TargetType.bios.rawValue)
            hasUEFICSM = true
        }
        if allowedTS[1] && !(partitionType == PartitionStyle.mbr.rawValue && bootType == .image && img.isBIOSBootable && img.isEFIBootable) {
            targetCombo.add(loc.msg(32), TargetType.uefi.rawValue)
        }
        if allowedTS[2] && (partitionType != PartitionStyle.gpt.rawValue || bootType == .nonBootable) {
            targetCombo.add(loc.msg(33), TargetType.bios.rawValue)
        }
        targetCombo.setCurSel(0)
        targetType = targetCombo.curData ?? 0
        updateCSMTooltip()
    }

    /// UM_UPDATE_CSM_TOOLTIP
    public mutating func updateCSMTooltip() {
        csmHelpVisible = targetType == TargetType.uefi.rawValue || hasUEFICSM
    }

    // MARK: SetAllowedFileSystems (rufus.c:173-229)

    mutating func setAllowedFileSystems() {
        allowedFilesystem = [Bool](repeating: false, count: 9)
        guard deviceIndex >= 0 else { return }
        let fat16 = FileSystemType.fat16.rawValue, fat32 = FileSystemType.fat32.rawValue, ntfs = FileSystemType.ntfs.rawValue
        switch selectionDefault {
        case .nonBootable:
            allowedFilesystem = [Bool](repeating: true, count: 9)
        case .msdos, .freedos:
            allowedFilesystem[fat16] = true; allowedFilesystem[fat32] = true
        case .image:
            if !imgPresent || !img.hasNtfslessGrub { allowedFilesystem[ntfs] = true }
            if imgPresent && !isFAT32Compat {
                if allowedFilesystem[ntfs] { break }
                // Else, print a warning
                pendingLog.append("WARNING: FAT32 has been forcefully enabled, but this image may not work with FAT32.")
            }
            if !img.hasWindows || targetType != TargetType.bios.rawValue || allowDualUEFIBIOS {
                if !img.hasWinToGo || imageOptionCombo.curData != ImageOption.winToGo.rawValue {
                    allowedFilesystem[fat16] = true; allowedFilesystem[fat32] = true
                }
            }
        case .grub2, .syslinuxV6, .grub4dos, .syslinuxV4, .reactos:
            if selectionDefault == .grub2 {
                allowedFilesystem[FileSystemType.ext2.rawValue] = true
                allowedFilesystem[FileSystemType.ext3.rawValue] = true
                allowedFilesystem[FileSystemType.ext4.rawValue] = true
            }
            if selectionDefault == .grub2 || selectionDefault == .syslinuxV6 || selectionDefault == .grub4dos {
                allowedFilesystem[ntfs] = true
            }
            allowedFilesystem[fat16] = true; allowedFilesystem[fat32] = true
        case .uefiNTFS:
            allowedFilesystem[ntfs] = true
            allowedFilesystem[FileSystemType.exfat.rawValue] = true
        }
    }

    // MARK: Cluster sizes

    /// ClusterSizeLabel[] (SetClusterSizeLabels, rufus.c:160-171)
    public func clusterSizeLabels() -> [String] {
        var labels = [loc.msg(29)]
        var i: UInt32 = 512
        var msg = 26
        for _ in 1..<RufusConst.maxClusterSizes {
            if i > 8192 { i /= 1024; msg += 1 }
            labels.append("\(i) \(loc.msg(msg))")
            i <<= 1
        }
        return labels
    }

    /// SetClusterSizes (rufus.c:376-408)
    @discardableResult
    public mutating func setClusterSizes(_ fs: Int) -> Bool {
        clusterCombo.reset()
        guard fs >= 0 && fs < 9 else { return false }
        let cs = clusterSize[fs]
        guard cs.allowed != 0, cs.def != 0 else { return false }
        let labels = clusterSizeLabels()
        var defIndex = 0, k = 0
        var j: UInt32 = 0x100, i = 0
        while j < 0x1000_0000 {
            if j & cs.allowed != 0 {
                if j == cs.def {
                    clusterCombo.add(loc.msg(30, .s(labels[i])), Int(j))
                    defIndex = k
                } else {
                    clusterCombo.add(labels[i], Int(j))
                }
                k += 1
            }
            i += 1
            j <<= 1
        }
        clusterCombo.setCurSel(defIndex)
        return true
    }

    /// Allowed/default cluster sizes per file system (first part of SetFileSystemAndClusterSize).
    public static func computeClusterSizes(diskSize: UInt64, advancedFormat: Bool, refs: Bool = false) -> [ClusterSizeSpec] {
        typealias C = RufusConst
        var cs = [ClusterSizeSpec](repeating: ClusterSizeSpec(), count: 9)
        let size = diskSize
        // FAT16
        if size < 4 * C.GBy {
            cs[0].allowed = 0x0000_1E00
            var i: UInt64 = 32
            while i <= 4096 {
                if size < i * C.MBy { cs[0].def = UInt32(16 * i); break }
                cs[0].allowed <<= 1
                i <<= 1
            }
            cs[0].allowed &= 0x0001_FE00
        }
        // FAT32
        if size >= 32 * C.MBy && size < C.maxFAT32Size {
            cs[1].allowed = 0x0000_01F8
            var i: UInt64 = 32
            while i <= 32 * 1024 {
                if Float(size) < Float(i * C.MBy) * C.fat32ClusterThreshold { cs[1].def = UInt32(8 * i); break }
                cs[1].allowed <<= 1
                i <<= 1
            }
            cs[1].allowed &= 0x0001_FE00
            if size >= 256 * C.MBy && size < 32 * C.GBy {
                var i: UInt64 = 8
                while i <= 32 {
                    if Float(size) < Float(i * C.GBy) * C.fat32ClusterThreshold { cs[1].def = UInt32(i / 2) * 1024; break }
                    i <<= 1
                }
            }
            if size >= 32 * C.GBy {
                cs[1].allowed &= 0x0001_C000
                cs[1].def = 0x0000_8000
            }
        }
        if size < 256 * C.TBy {
            cs[2].allowed = 0x0001_F000
            var i: UInt64 = 16
            while i <= 256 {
                if size < i * C.TBy { cs[2].def = UInt32(i / 4) * 1024; break }
                i <<= 1
            }
            cs[4].allowed = 0x03FF_FE00
            cs[4].def = size < 256 * C.MBy ? 4 * 1024 : (size < 32 * C.GBy ? 32 * 1024 : 128 * 1024)
            cs[3].allowed = C.singleClusterSizeDefault; cs[3].def = 1
            if advancedFormat && size >= C.minExtSize {
                cs[6].allowed = C.singleClusterSizeDefault; cs[6].def = 1
                cs[7].allowed = C.singleClusterSizeDefault; cs[7].def = 1
            }
            // ReFS (rufus.c:569-578)
            if size >= 512 * C.MBy && refs {
                if size < 16 * C.TBy {
                    cs[5].allowed = UInt32(64 * C.KBy + 4 * C.KBy); cs[5].def = UInt32(4 * C.KBy)
                } else {
                    cs[5].allowed = UInt32(64 * C.KBy); cs[5].def = UInt32(64 * C.KBy)
                }
            }
        }
        return cs
    }

    /// IsRefsAvailable() (rufus.c:410-448): fixed media and VDS. MacRufus deviation: no Windows version or edition
    /// check (Rufus needs Windows 8.1, and from build 16226 an Enterprise or Pro for Workstations edition), as
    /// MacRufus writes ReFS itself
    public var isRefsAvailable: Bool { drive.fixedMedia && useVDS }

    // MARK: SetFileSystemAndClusterSize (rufus.c:451-640)

    @discardableResult
    public mutating func setFileSystemAndClusterSize(_ fsName: String?) -> Bool {
        fsCombo.reset()
        clusterCombo.reset()
        defaultFS = RufusConst.fsUnknown
        clusterSize = RufusUI.computeClusterSizes(diskSize: drive.diskSize, advancedFormat: advancedModeFormat,
                                                  refs: isRefsAvailable)
        if deviceIndex < 0 { clusterSize = [ClusterSizeSpec](repeating: ClusterSizeSpec(), count: 9) }

        setAllowedFileSystems()

        for fs in 0..<9 {
            if clusterSize[fs].allowed != RufusConst.singleClusterSizeDefault {
                clusterSize[fs].allowed &= ~(drive.sectorSize &- 1)
                if clusterSize[fs].def & clusterSize[fs].allowed == 0 {
                    let a = clusterSize[fs].allowed
                    clusterSize[fs].def = a & (0 &- a)
                }
            }
            if clusterSize[fs].allowed != 0 {
                var tmp = ""
                if fs == FileSystemType.fat32.rawValue && (drive.diskSize > RufusConst.largeFAT32Size || forceLargeFAT32) { tmp += "Large " }
                tmp += RufusConst.fileSystemLabel[fs]
                let entry: String
                if defaultFS == RufusConst.fsUnknown {
                    entry = loc.msg(30, .s(tmp))
                    defaultFS = fs
                } else {
                    entry = tmp
                }
                if allowedFilesystem[fs] { fsCombo.add(entry, fs) }
            }
        }

        var want = RufusConst.fsUnknown
        if let n = fsName, !n.isEmpty {
            want = RufusConst.fileSystemLabel.lastIndex(of: n) ?? RufusConst.fsUnknown
        } else {
            want = selectedFS
        }
        if let i = fsCombo.items.firstIndex(where: { $0.data == want }) {
            fsCombo.selected = i
        } else {
            fsCombo.setEntry(defaultFS)
        }
        return setClusterSizes(fsCombo.curData ?? -1)
    }

    // MARK: SetFSFromISO (rufus.c:642-690)

    public mutating func setFSFromISO(preselectedFS: Int = RufusConst.fsUnknown) {
        guard imgPresent else { return }
        let ntfs = FileSystemType.ntfs.rawValue, fat32 = FileSystemType.fat32.rawValue, fat16 = FileSystemType.fat16.rawValue
        // The original mixes enum values and bit positions here (FS_NTFS | FS_FAT32); kept as is
        var mask: UInt32 = UInt32(ntfs) | (img.has4GBFile != 0 ? 0 : UInt32(fat32))
        let wtg = (imageOptions & RufusConst.imopWinToGoBit) != 0 && bootType == .image && img.hasWinToGo
            && imageOptionCombo.curData == ImageOption.winToGo.rawValue
        for it in fsCombo.items { mask |= 1 << UInt32(it.data) }
        var preferred = RufusConst.fsUnknown
        if preselectedFS != RufusConst.fsUnknown && mask & (1 << UInt32(preselectedFS)) != 0 {
            preferred = preselectedFS
        } else if img.hasSyslinux || img.hasReactOS || img.hasKolibriOS
                    || (img.isEFIBootable && targetType == TargetType.uefi.rawValue && !wtg && img.has4GBFile == 0) {
            if mask & (1 << UInt32(fat32)) != 0 { preferred = fat32 }
            else if mask & (1 << UInt32(fat16)) != 0 && !img.hasKolibriOS { preferred = fat16 }
        } else if wtg || img.hasAnyBootmgr || img.hasWinPE {
            if mask & (1 << UInt32(fat32)) != 0 && img.has4GBFile == 0 && allowDualUEFIBIOS { preferred = fat32 }
            else if mask & (1 << UInt32(ntfs)) != 0 { preferred = ntfs }
        }
        if let i = fsCombo.items.firstIndex(where: { $0.data == preferred }) { fsCombo.selected = i }
        if selectedFS == RufusConst.fsUnknown { selectedFS = preferred }
        fileSystemChanged(user: false)
    }

    // MARK: SetProposedLabel (rufus.c:692-721)

    public mutating func setProposedLabel(_ comboIndex: Int, proposedLabel: String) {
        if userChangedLabel { return }
        if bootType == .image && imgPresent && !img.label.isEmpty { label = img.label; return }
        if comboIndex < 0 { label = ""; return }
        let l = drive.label
        if l.caseInsensitiveCompare(RufusConst.noLabel) == .orderedSame || l.isEmpty
            || loc.msg(207).caseInsensitiveCompare(l) == .orderedSame {
            label = proposedLabel
        } else {
            label = l
        }
    }

    /// SelectedDrive.proposed_label = SizeToHumanReadable(DiskSize, FALSE, TRUE)
    public var proposedLabel: String { sizeToHumanReadable(drive.diskSize, fakeUnits: true) }

    // MARK: Enable rules (rufus.c:723-903)

    static func memorize(_ box: inout CheckBox, _ mem: inout (checked: Bool, state: Int), enable: Bool, remove: Bool) {
        if remove {
            if !enable && mem.state != 1 {
                mem.checked = box.checked
                box.checked = false
                mem.state = 1
            } else if enable && !box.enabled && mem.state != 2 {
                if mem.state != 0 { box.checked = mem.checked }
                mem.state = 2
            }
        }
        box.enabled = enable
    }

    public mutating func enableOldBiosFixes(_ enable: Bool, remove: Bool) {
        var e = enable
        if partitionType != PartitionStyle.mbr.rawValue || targetType != TargetType.bios.rawValue || bootType == .nonBootable
            || (bootType == .image && (!img.isBIOSBootable || img.isDDOnly)) {
            e = false
        }
        RufusUI.memorize(&oldBIOSFixes, &oldBiosMem, enable: e, remove: remove)
    }

    public mutating func enableUefiValidation(_ enable: Bool, remove: Bool) {
        var e = enable
        if bootType != .image || !img.isEFIBootable || img.isDDOnly
            || ((imageOptions & RufusConst.imopWinToGoBit) != 0 && imageOptionCombo.curData == ImageOption.winToGo.rawValue)
            || (targetType == TargetType.bios.rawValue && img.hasWindows && !allowDualUEFIBIOS) {
            e = false
        }
        uefiValidation.checked = (!e && remove) ? false : validateMD5sum
        uefiValidation.enabled = e
    }

    public mutating func enableExtendedLabel(_ enable: Bool, remove: Bool) {
        var e = enable
        if (FileSystemType(rawValue: fsType)?.isExt ?? false) || (bootType == .image && img.isDDOnly) { e = false }
        RufusUI.memorize(&extendedLabel, &extLabelMem, enable: e, remove: remove)
    }

    public mutating func enableQuickFormat(_ enable: Bool, remove: Bool) {
        var e = enable, r = remove
        if bootType == .image && img.isDDOnly { e = false }
        if (fsType == FileSystemType.fat32.rawValue && (drive.diskSize > RufusConst.largeFAT32Size || forceLargeFAT32))
            || fsType == FileSystemType.refs.rawValue {
            e = false
            r = false
            quickFormat.checked = true
        }
        RufusUI.memorize(&quickFormat, &quickMem, enable: e, remove: r)
    }

    public mutating func enableBootOptions(_ enable: Bool, remove: Bool) {
        var actual = enable, r = remove
        if deviceIndex < 0 { actual = false; r = false }
        if bootType == .image && !imgPresent { actual = false }
        let actualBB = actual
        if bootType == .image && img.isDDBootable && !img.isISO { actual = false }
        imageOptionEnabled = actual
        persistenceSlider.enabled = actual
        // Make sure we set the range if we have persistence
        if imgPresent && img.hasPersistence { setPersistenceSize() }
        persistenceSizeEnabled = persistenceSize != 0 && actual
        persistenceUnits.enabled = persistenceSize != 0 && actual
        enableOldBiosFixes(actual, remove: r)
        enableUefiValidation(actual, remove: r)
        labelEnabled = actual
        if bootType == .image {
            if img.isDDOnly { r = true } else if !imgPresent { r = false }
        }
        enableQuickFormat(actual, remove: r)
        enableExtendedLabel(actual, remove: r)
        badBlocks.enabled = actualBB
        passesCombo.enabled = actualBB
    }

    public mutating func enableControls(_ enable: Bool, remove: Bool) {
        opInProgress = !enable
        deviceEnabled = enable
        bootEnabled = enable
        selectEnabled = enable
        listUSBHDD.enabled = enable
        togglesEnabled = enable
        langAboutSettingsEnabled = enable
        hashEnabled = enable && bootType == .image && imgPresent
        closeIsCancel = !enable
        var e = deviceIndex < 0 ? false : enable
        imageOptionEnabled = e
        saveEnabled = e
        e = (bootType == .image && !imgPresent) ? false : e
        startEnabled = e
        enableBootOptions(e, remove: remove)
        e = (bootType == .image && imgPresent && !(img.isISO || img.isWindowsImg)) ? false : e
        partitionCombo.enabled = e
        targetCombo.enabled = e
        csmHelpEnabled = e
        fsCombo.enabled = e
        clusterCombo.enabled = e
    }

    // MARK: ToggleImageOptions (state part of ui.c:779-840)

    /// Returns the row shift: +1 when the image option row appears, -1 when it disappears, 0 otherwise.
    @discardableResult
    public mutating func toggleImageOptions() -> Int {
        let hasWinToGo = bootType == .image && imgPresent && (img.isISO || img.isWindowsImg) && img.hasWinToGo
        let hasPersistence = bootType == .image && imgPresent && img.isISO && img.hasPersistence
        let entry = imageOptions
        if hasWinToGo != ((imageOptions & RufusConst.imopWinToGoBit) != 0) {
            imageOptions ^= RufusConst.imopWinToGoBit
            if imageOptions & RufusConst.imopWinToGoBit != 0 { imageOptionCombo.setCurSel(imopWinSel) }
        }
        if hasPersistence != ((imageOptions & RufusConst.imopPersistenceBit) != 0) {
            imageOptions ^= RufusConst.imopPersistenceBit
            if imageOptions & RufusConst.imopPersistenceBit != 0 {
                togglePersistenceControls(persistenceSize != 0)
                setPersistenceSize()
            }
        }
        if (entry != 0 && (hasWinToGo || hasPersistence)) || (entry == 0 && !(hasWinToGo || hasPersistence)) { return 0 }
        return entry != 0 ? -1 : 1
    }

    /// The "Image option" row is shown while the image has options (Windows To Go or persistence).
    public var imageOptionRowVisible: Bool { imageOptions != 0 }
    public var imageOptionComboVisible: Bool { imageOptions & RufusConst.imopWinToGoBit != 0 }

    // MARK: Persistence (ui.c:681-776, rufus.c:2505-2560, 3001-3007)

    /// The largest persistence size the drive allows: DiskSize - PERCENTAGE(PROJECTED_SIZE_RATIO, projected_size).
    /// Saturates at 0 where Rufus' unsigned subtraction would wrap (an image larger than the drive).
    public var maxPersistenceSize: UInt64 {
        let p = img.projectedSize / 100 * 110 + img.projectedSize % 100 * 110 / 100
        return drive.diskSize > p ? drive.diskSize - p : 0
    }

    private func unitScale(_ sel: Int) -> UInt64 {
        var m = RufusConst.MBy
        for _ in 0..<max(sel, 0) { m *= 1024 }
        return m
    }

    /// strtol(tmp, NULL, 10) on the ES_NUMBER edit (at most 7 digits, EM_LIMITTEXT): the leading digits.
    static func strtol(_ s: String) -> UInt64 {
        var v: UInt64 = 0
        for c in s.drop(while: { $0 == " " }) {
            guard let d = c.wholeNumberValue, c.isASCII else { break }
            v = v &* 10 &+ UInt64(d)
        }
        return v
    }

    /// TogglePersistenceControls (ui.c:682-711)
    public mutating func togglePersistenceControls(_ display: Bool) {
        persistenceDisplay = display
        persistenceSizeEnabled = display
        persistenceUnits.enabled = display
    }

    /// SetPersistencePos (ui.c:713-726)
    public mutating func setPersistencePos(_ pos: UInt64) {
        if bootType == .image && pos != 0 {
            togglePersistenceControls(true)
            persistenceSizeText = "\(Int32(truncatingIfNeeded: pos))"
        } else {
            togglePersistenceControls(false)
            persistenceSizeText = "0 (\(loc.msg(124)))"
        }
    }

    /// SetPersistenceSize (ui.c:728-776)
    public mutating func setPersistenceSize() {
        var maxPos: UInt64 = 0, pos: UInt64 = 0
        if deviceIndex >= 0 {
            var proposed = 0
            var base = RufusConst.MBy
            maxPos = maxPersistenceSize
            persistenceSize = min(persistenceSize, maxPos)
            pos = persistenceSize
            // Reset the the Persistence Units dropdown
            persistenceUnits.reset()
            for i in 0..<3 {
                persistenceUnits.add(loc.msg(22 + i), i)
                // If we have more than 7 discrete positions, set this unit as our base
                if drive.diskSize > 7 * base { proposed = i }
                base *= 1024
                // Don't allow a base unit unless the drive is at least twice the size of that unit
                if drive.diskSize < 2 * base { break }
            }
            if persistenceUnitSelection < 0 { persistenceUnitSelection = proposed }
            persistenceUnits.setCurSel(persistenceUnitSelection)
            if pos != 0 && pos < RufusConst.minExtSize { pos = RufusConst.minExtSize }
            pos /= unitScale(persistenceUnitSelection)
            maxPos /= unitScale(persistenceUnitSelection)
        }
        persistenceSlider.setRange(0, Int64(Int32(truncatingIfNeeded: maxPos)))
        persistenceSlider.setPos(Int64(Int32(truncatingIfNeeded: pos)))
        setPersistencePos(pos)
    }

    /// WM_HSCROLL (rufus.c:3001-3007): the slider moved to `pos`.
    public mutating func persistenceSliderMoved(_ pos: Int64) {
        persistenceSlider.setPos(pos)
        let p = persistenceSlider.pos
        setPersistencePos(UInt64(max(p, 0)))
        persistenceSize = UInt64(max(p, 0)) * unitScale(persistenceUnitSelection)
    }

    /// IDC_PERSISTENCE_SIZE EN_CHANGE (rufus.c:2506-2531), for a change the user made. Returns the text
    /// the edit must show afterwards when Rufus rewrites it (the size was clamped to the maximum), else nil.
    @discardableResult
    public mutating func persistenceSizeEdited(_ text: String) -> String? {
        let lPos = Self.strtol(text)
        persistenceUnitSelection = persistenceUnits.selected
        persistenceSizeText = text
        let scale = unitScale(persistenceUnitSelection)
        persistenceSize = lPos * scale
        let maxSize = maxPersistenceSize
        if persistenceSize > maxSize { persistenceSize = maxSize }
        let pos = Int64(Int32(truncatingIfNeeded: persistenceSize / scale))
        persistenceSlider.setPos(pos)
        if persistenceSize >= maxSize {
            persistenceSizeText = "\(pos)"
            return persistenceSizeText
        }
        return nil
    }

    /// IDC_PERSISTENCE_SIZE EN_KILLFOCUS (rufus.c:2532-2547)
    public mutating func persistenceSizeKillFocus() {
        if persistenceSize == 0 {
            togglePersistenceControls(false)
            persistenceSizeText = "0 (\(loc.msg(124)))"
        } else if persistenceSize < RufusConst.minExtSize {
            persistenceSize = RufusConst.minExtSize
            let pos = Int64(Int32(truncatingIfNeeded: persistenceSize / unitScale(persistenceUnitSelection)))
            persistenceSlider.setPos(pos)
            persistenceSizeText = "\(pos)"
        }
    }

    /// IDC_PERSISTENCE_UNITS CBN_SELCHANGE (rufus.c:2549-2560)
    public mutating func persistenceUnitsChanged(index: Int) {
        persistenceUnits.setCurSel(index)
        if persistenceUnits.selected == persistenceUnitSelection { return }
        persistenceSize = Self.strtol(persistenceSizeText) * unitScale(persistenceUnitSelection)
        persistenceUnitSelection = persistenceUnits.selected
        setPersistenceSize()
    }

    // MARK: PopulateProperties (rufus.c:905-953)

    /// `drive` must already describe the selected device (GetDrivePartitionData). Returns FALSE when no FS fits.
    @discardableResult
    public mutating func populateProperties(deviceIndex idx: Int, drive d: SelectedDriveInfo?) -> Bool {
        deviceIndex = idx
        drive = SelectedDriveInfo()
        startEnabled = false
        if idx >= 0, let d {
            persistenceUnitSelection = -1
            drive = d
            setPartitionSchemeAndTargetSystem(onlyTarget: false)
            if !setFileSystemAndClusterSize(selectedFS == RufusConst.fsUnknown ? d.fsName : nil) {
                pendingLog.append("No file system is selectable for this drive")
                setProposedLabel(-1, proposedLabel: "")
                return false
            }
            enableControls(true, remove: false)
            setProposedLabel(idx, proposedLabel: proposedLabel)
            return true
        }
        setProposedLabel(idx, proposedLabel: "")
        return true
    }

    // MARK: Handlers (WM_COMMAND, rufus.c:2451-2680)

    /// IDC_FILE_SYSTEM CBN_SELCHANGE (user = true) / CBN_SELCHANGE_INTERNAL (user = false)
    public mutating func fileSystemChanged(user: Bool) {
        guard fsCombo.enabled else { return }
        fsType = fsCombo.curData ?? -1
        setClusterSizes(fsType)
        if user && fsType > 0 { selectedFS = fsType }
        enableQuickFormat(true, remove: true)
        enableOldBiosFixes(true, remove: true)
        enableExtendedLabel(true, remove: true)
    }

    public mutating func selectFileSystem(index: Int) {
        fsCombo.setCurSel(index)
        fileSystemChanged(user: true)
    }

    /// IDC_DEVICE CBN_SELCHANGE (after the status text): PopulateProperties + internal FS change.
    public mutating func deviceChanged(deviceIndex idx: Int, drive d: SelectedDriveInfo?) {
        populateProperties(deviceIndex: idx, drive: d)
        fileSystemChanged(user: false)
    }

    /// UM_MEDIA_CHANGE when no device is left selected (rufus.c:2819-2824): PopulateProperties() leaves the combos
    /// as they were, so the hot-plug handler empties them.
    public mutating func hotplugLeftNoDevice() {
        setPartitionSchemeAndTargetSystem(onlyTarget: false)
        setFileSystemAndClusterSize(nil)
        csmHelpVisible = false
        persistenceUnitSelection = -1
    }

    /// IDC_TARGET_SYSTEM
    public mutating func targetChanged(index: Int) {
        targetCombo.setCurSel(index)
        targetType = targetCombo.curData ?? 0
        updateCSMTooltip()
        setFileSystemAndClusterSize(nil)
        enableUefiValidation(true, remove: true)
    }

    /// IDC_PARTITION_TYPE
    public mutating func partitionChanged(index: Int) {
        partitionCombo.setCurSel(index)
        partitionType = partitionCombo.curData ?? 0
        setPartitionSchemeAndTargetSystem(onlyTarget: true)
        setFileSystemAndClusterSize(nil)
        enableOldBiosFixes(true, remove: true)
        enableUefiValidation(true, remove: true)
        selectedPT = partitionType
    }

    /// IDC_IMAGE_OPTION
    public mutating func imageOptionChanged(index: Int) {
        imageOptionCombo.setCurSel(index)
        setFileSystemAndClusterSize(nil)
        imopWinSel = imageOptionCombo.selected
        enableUefiValidation(imopWinSel == 0, remove: true)
    }

    /// IDC_BOOT_SELECTION. `driveFSName` = GetDrivePartitionData()'s current FS when no FS was user-picked.
    /// Returns the image-option row shift (ToggleImageOptions) so the GUI can relayout.
    @discardableResult
    public mutating func bootSelectionChanged(index: Int, driveFSName: String?) -> Int {
        bootCombo.setCurSel(index)
        bootType = BootType(rawValue: bootCombo.curData ?? 0) ?? .nonBootable
        if bootType == selectionDefault { return 0 }
        selectionDefault = bootType
        setPartitionSchemeAndTargetSystem(onlyTarget: false)
        var name = ""
        if selectedFS == RufusConst.fsUnknown && drive.deviceNumber != 0 { name = driveFSName ?? "" }
        setFileSystemAndClusterSize(name)
        let shift = toggleImageOptions()
        setProposedLabel(deviceIndex, proposedLabel: proposedLabel)
        enableControls(true, remove: true)
        // Quirk (rufus.c:2616-2617): the two globals are read from the wrong combos; re-read on START
        targetType = partitionCombo.curData ?? 0
        partitionType = targetCombo.curData ?? 0
        return shift
    }

    /// IDC_ADVANCED_DRIVE_PROPERTIES
    public mutating func advancedDeviceToggled(shortImagePath: String?) {
        advancedModeDevice.toggle()
        setBootOptions(shortImagePath: shortImagePath)
        bootType = BootType(rawValue: bootCombo.curData ?? 0) ?? .nonBootable
        enableControls(true, remove: false)
        setFileSystemAndClusterSize(nil)
        fileSystemChanged(user: false)
    }

    /// IDC_ADVANCED_FORMAT_OPTIONS
    public mutating func advancedFormatToggled() {
        advancedModeFormat.toggle()
        if selectedFS == RufusConst.fsUnknown { selectedFS = fsCombo.curData ?? RufusConst.fsUnknown }
        setFileSystemAndClusterSize(nil)
        fileSystemChanged(user: false)
    }

    /// IDC_LABEL EN_CHANGE caused by the user.
    public mutating func labelEditedByUser(_ text: String) {
        label = text
        userChangedLabel = true
    }

    /// ImageScanThread: selection_default = BT_IMAGE for a Windows image (rufus.c:1367), a DD bootable image
    /// (rufus.c:1402) and an ISO (rufus.c:1448), before the "no boot method" check.
    public mutating func imageScanSetsSelectionDefault(_ r: ImgReport) {
        if r.isWindowsImg || r.isDDBootable || r.isISO { selectionDefault = .image }
    }

    /// The tail of ImageScanThread for a successfully scanned image (rufus.c:1460-1490).
    /// Returns the image-option row shift. `dontDisplayImageName` (Alt-I's rescan): UpdateImage(TRUE) leaves the
    /// boot selection entry and its selection alone.
    @discardableResult
    public mutating func imageScanned(shortImagePath: String, dontDisplayImageName: Bool = false) -> Int {
        updateImage(shortImagePath: shortImagePath, imageOptionOnly: dontDisplayImageName)
        let shift = toggleImageOptions()
        if img.isISO || img.isWindowsImg {
            bootCombo.setCurSel(1)
            setPartitionSchemeAndTargetSystem(onlyTarget: false)
            setFileSystemAndClusterSize(nil)
            setFSFromISO(preselectedFS: preselectedFS)
            userChangedLabel = false
            setProposedLabel(deviceIndex, proposedLabel: proposedLabel)
        } else {
            fileSystemChanged(user: false)
        }
        enableControls(true, remove: false)
        return shift
    }

    /// Image scan failure (rufus.c:1336-1350): image forgotten, entry reset, properties repopulated.
    public mutating func imageScanFailed(driveForRepopulate d: SelectedDriveInfo?) {
        imagePath = nil
        img = ImgReport()
        updateImage(shortImagePath: nil)
        populateProperties(deviceIndex: deviceIndex, drive: d)
        enableControls(true, remove: false)
    }

    /// Re-reads the combos into the globals, as IDC_START does (rufus.c:2685-2688).
    public mutating func rereadForStart() {
        bootType = BootType(rawValue: bootCombo.curData ?? 0) ?? .nonBootable
        partitionType = partitionCombo.curData ?? 0
        targetType = targetCombo.curData ?? 0
        fsType = fsCombo.curData ?? -1
    }

    /// The cluster size in bytes of the selected item (0 = default for single-size FS).
    public var selectedClusterSize: UInt32 {
        guard let d = clusterCombo.curData else { return 0 }
        return UInt32(d) == RufusConst.singleClusterSizeDefault ? 0 : UInt32(d)
    }
}
