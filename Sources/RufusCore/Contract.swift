import Foundation

// MARK: - The contract between the GUI (MacRufus), the image scanner and the privileged helper.
//
// Names and numeric values mirror Rufus 4.16 (rufus.h) so that ported logic can be compared line by line.
// The GUI fills a `FormatJob` (the Rufus globals FormatThread() reads), the helper runs it and streams
// `HelperMessage`s back (the PostMessage/PrintInfo/UpdateProgress calls of the Windows code).

/// enum boot_type (rufus.h). Indices ≥ syslinuxV4 only show in advanced mode.
public enum BootType: Int, Codable, Sendable, CaseIterable {
    case nonBootable = 0, msdos, freedos, image, syslinuxV4, syslinuxV6, reactos, grub4dos, grub2, uefiNTFS
}

/// enum fs_type (rufus.h).
public enum FileSystemType: Int, Codable, Sendable, CaseIterable {
    case fat16 = 0, fat32, ntfs, udf, exfat, refs, ext2, ext3, ext4
    public var isFAT: Bool { self == .fat16 || self == .fat32 }
    public var isExt: Bool { self == .ext2 || self == .ext3 || self == .ext4 }
}

/// PARTITION_STYLE_MBR = 0, PARTITION_STYLE_GPT = 1, PARTITION_STYLE_SFD (= RAW) = 2.
public enum PartitionStyle: Int, Codable, Sendable { case mbr = 0, gpt = 1, sfd = 2 }

/// enum target_type (rufus.h).
public enum TargetType: Int, Codable, Sendable { case bios = 0, uefi = 1 }

/// enum image_option_type (rufus.h).
public enum ImageOption: Int, Codable, Sendable { case winStandard = 0, winExtended, winToGo }

/// Save-drive-image targets (vhd.c). There is no raw .img in Rufus.
/// `opticalISO`: Alt-O, OpticalDiscSaveImage() (iso.c:2107-2248), a raw copy of an optical disc
public enum SaveImageType: String, Codable, Sendable { case vhd, vhdx, ffu, iso, opticalISO }

/// efi_boot_entry_t
public struct EFIBootEntry: Codable, Sendable, Hashable {
    public var type: Int        // EBT_MAIN = 0, EBT_GRUB, EBT_MOKMANAGER, EBT_BOOTMGR
    public var path: String
    public init(type: Int, path: String) { self.type = type; self.path = path }
}

/// winver_t
public struct WinVersion: Codable, Sendable, Hashable {
    public var major: UInt16 = 0, minor: UInt16 = 0, build: UInt16 = 0, revision: UInt16 = 0
    public init(major: UInt16 = 0, minor: UInt16 = 0, build: UInt16 = 0, revision: UInt16 = 0) {
        self.major = major; self.minor = minor; self.build = build; self.revision = revision
    }
}

/// RUFUS_IMG_REPORT, field for field (same meaning, same encodings: bit masks stay bit masks).
/// Produced by the image scanner (port of iso.c ExtractISO(scan_only) + the DD/VHD/WIM probes of rufus.c ImageScanThread).
public struct ImgReport: Codable, Sendable {
    public var label = ""
    public var usbLabel = ""
    public var cfgPath = ""
    public var reactosPath = ""
    public var wininstPath: [String] = []          // up to MAX_WININST (4)
    public var efiBootEntry: [EFIBootEntry] = []
    public var efiImgPath = ""
    public var imageSize: UInt64 = 0
    public var projectedSize: UInt64 = 0
    public var mismatchSize: Int64 = 0
    public var wininstVersion: UInt32 = 0
    public var isISO = false
    public var isBootableImg: Int8 = 0
    public var isVHD = false
    public var isWindowsImg = false
    public var disableISO = false
    public var rh8Derivative = false
    public var winpe: UInt16 = 0
    public var hasEFI: UInt16 = 0
    public var hasSecurebootBootloader: UInt16 = 0
    public var hasMD5sum: UInt8 = 0
    public var wininstIndex: UInt8 = 0
    public var hasSymlinks: UInt8 = 0
    public var has4GBFile: UInt8 = 0
    public var hasLongFilename = false
    public var hasDeepDirectories = false
    public var hasBootmgr = false
    public var hasBootmgrEFI = false
    public var hasAutorun = false
    public var hasOldC32: [Bool] = [false, false]  // NB_OLD_C32
    public var hasOldVesamenu = false
    public var hasEFISyslinux = false
    public var hasGrub4dos = false
    public var hasGrub2: UInt8 = 0
    public var hasGrub2FS: UInt8 = 0
    public var hasCompatresourcesDll = false
    public var hasPantherUnattend = false
    public var hasKolibrios = false
    public var needsSyslinuxOverwrite = false
    public var needsNTFS = false
    public var usesCasper = false
    public var usesMinint = false
    public var compressionType: UInt8 = 0          // BLED_COMPRESSION_*
    public var winVersion = WinVersion()
    public var slVersion: UInt16 = 0
    public var slVersionStr = ""
    public var slVersionExt = ""
    public var grub2Version = ""
    /// Windows install images (wimlib info of wininst_path[wininst_index-1]): edition names, arch, languages.
    public var wimImages: [WimImageInfo] = []
    /// iso.c globals ExtractISO(scan_only=TRUE) leaves for the extraction (progress totals): total_blocks, extra_blocks.
    /// MacRufus addition: the helper runs in another process, so they travel with the report.
    public var totalBlocks: UInt64 = 0
    public var extraBlocks: UInt64 = 0

    public init() {}

    // rufus.h helper macros
    public var hasKolibriOS: Bool { hasKolibrios }
    public var hasReactOS: Bool { !reactosPath.isEmpty }
    public var hasGrub: Bool { hasGrub2 != 0 || hasGrub4dos }
    public var hasSyslinux: Bool { slVersion != 0 }
    public var hasBootmgrBIOS: Bool { hasBootmgr }
    public var hasAnyBootmgr: Bool { hasBootmgr || hasBootmgrEFI }
    public var hasRegularEFI: Bool { (hasEFI & 0x7FFE) != 0 }
    public var hasWininst: Bool { wininstIndex != 0 }
    public var hasWinPE: Bool {
        (winpe & 0x0007) == 0x0007 || (winpe & 0x0023) == 0x0023 || (winpe & 0x01C0) == 0x01C0
    }
    public var hasWindows: Bool { hasAnyBootmgr || usesMinint || hasWinPE }
    public var hasWin7EFI: Bool { hasEFI == 1 && hasWininst }
    public var hasFatlessGrub: Bool { (hasGrub2 & 0x80) != 0 && (hasGrub2FS & 0x1) == 0 }
    public var hasNtfslessGrub: Bool { (hasGrub2 & 0x80) != 0 && (hasGrub2FS & 0x4) == 0 }
    public var hasEFIImg: Bool { !efiImgPath.isEmpty }
    public var isDDBootable: Bool { isBootableImg > 0 }
    public var isDDOnly: Bool { isBootableImg > 0 && (!isISO || disableISO) }
    public var isEFIBootable: Bool { hasEFI != 0 }
    /// IS_CA_2023_SIGNED(): a UEFI bootloader of the image is signed with a "CA 2023" certificate
    public var isCA2023Signed: Bool { hasSecurebootBootloader & UInt16(SecureBootInfo.ca2023Signed) != 0 }
    public var isBIOSBootable: Bool { hasAnyBootmgr || hasSyslinux || hasWinPE || hasGrub || hasReactOS || hasKolibriOS }
    public var hasWinToGo: Bool { hasAnyBootmgr && isEFIBootable && hasWininst }
    public var hasPersistence: Bool { (hasSyslinux || hasGrub) && !(hasWindows || hasReactOS || hasKolibriOS) }

    /// BootCheckThread (rufus.c:1686-1690): "Incompatible FS and ISO" (MSG_092/MSG_096) for a BIOS target
    public func biosTargetIncompatible(fileSystem fs: FileSystemType, allowDualUEFIBIOS dual: Bool) -> Bool {
        (fs == .ntfs && !hasWindows && !hasGrub && (!hasSyslinux || (slVersion >> 8) <= 5))
            || (fs.isFAT && !hasSyslinux && !dual && !isEFIBootable && !hasReactOS && !hasKolibriOS && !hasGrub)
            || (fs.isFAT && (hasWindows || hasWininst) && !dual)
    }

    /// BootCheckThread (rufus.c:1686-1697), the BIOS target branch: the (title, text) message ids of the error to
    /// show, MSG_092/MSG_096 for an incompatible file system, else MSG_099/MSG_189 for KolibriOS on FAT16.
    public func biosTargetError(fileSystem fs: FileSystemType, allowDualUEFIBIOS dual: Bool) -> (title: Int, text: Int)? {
        if biosTargetIncompatible(fileSystem: fs, allowDualUEFIBIOS: dual) { return (92, 96) }
        if fs == .fat16 && hasKolibriOS { return (99, 189) }   // KolibriOS doesn't support FAT16
        return nil
    }

    /// BootCheckThread (rufus.c:1544-1557): the alert for revoked UEFI bootloaders (bits 1-7 of
    /// has_secureboot_bootloader, 1 << revocation_type), as the MSG_339 argument: MSG_341 with the error code
    /// when only Windows SSP (bit 2) revoked them, otherwise MSG_340. nil when nothing was revoked.
    public enum RevokedBootloaderAlert: Equatable, Sendable { case generic, ssp }
    public var revokedBootloaderAlert: RevokedBootloaderAlert? {
        switch hasSecurebootBootloader & 0xfe {
        case 0: return nil
        case 4: return .ssp
        default: return .generic
        }
    }
}

public struct WimImageInfo: Codable, Sendable, Hashable {
    public var index: Int
    public var name: String
    public var displayName: String
    public var arch: String
    public var build: Int
    public var languages: [String]
    public init(index: Int, name: String, displayName: String, arch: String, build: Int, languages: [String]) {
        self.index = index; self.name = name; self.displayName = displayName
        self.arch = arch; self.build = build; self.languages = languages
    }
}

/// Everything FormatThread() (format.c) reads from Rufus' globals and dialog controls.
public struct FormatJob: Codable, Sendable {
    // Target
    public var device: DeviceIdentity
    public var allowVirtual = false              // the target is a disk image the GUI listed (a VHD); lifts no other check
    // What to write
    public var bootType: BootType = .image
    public var imagePath: String?
    public var imgReport: ImgReport?
    public var writeAsImage = false              // DD mode
    public var writeAsESP = false                // ISO → ESP
    public var zeroDrive = false                 // Alt-Z
    public var fastZeroing = false               // Ctrl-Alt-Z
    // Layout and format
    public var partitionStyle: PartitionStyle = .mbr
    public var targetType: TargetType = .bios
    public var fileSystem: FileSystemType = .fat32
    public var clusterSize: UInt32 = 0           // bytes; 0 = default
    public var label = ""
    public var quickFormat = true
    public var badBlocksPassIndex: Int?          // nil = unchecked; 0..4 = IDC_NB_PASSES selection
    public var badBlocksReportFormat: String?    // MSG_011 in the UI language, for the bad blocks log file
    public var oldBIOSFixes = false              // IDC_OLD_BIOS_FIXES
    public var uefiMediaValidation = false       // validate_md5sum
    public var extendedLabel = false             // IDC_EXTENDED_LABEL
    public var persistenceSize: UInt64 = 0
    public var imageOption: ImageOption = .winStandard
    // Windows User Experience
    public var unattendXML: String?              // rendered on the user side (locale of the user, not root)
    public var unattendFlags: Int = 0            // UNATTEND_* bits (WUE)
    public var wimIndex = 0                      // selected edition for WinToGo/unattend
    public var wininstSelection = 0              // wininst_index: which of imgReport.wininstPath WinToGo applies
    public var winToGoIndex = 0                  // wintogo_index: the WIM image index WinToGo applies
    // Cheat modes / settings that FormatThread honours
    public var allowDualUEFIBIOS = false         // Alt-E
    public var forceLargeFAT32 = false           // Alt-L
    public var enableNTFSCompression = false     // Alt-N
    public var preserveTimestamps = false        // Alt-T
    public var useRufusMBR = true                // Alt-A
    public var detectFakes = true                // Alt-B
    public var enableFileIndexing = false        // Alt-Q
    public var useVDS = false                    // Alt-V
    public var enableJoliet = true               // Alt-J
    public var enableRockRidge = true            // Alt-K
    // MacRufus addition (Control+Option+V, on by default in the GUI): read back and compare what a DD image write put
    // on the drive (DriveWriter.verifyRaw / verifyCompressed)
    public var verify = false
    // FreeDOS keyboard/codepage (dos_locale.c inputs, from the user's Mac)
    public var dosKeyboardLayout: String?
    public var dosCodePage: Int?
    // The OEM and ANSI code pages of short FAT names (FATNames.CodePages(locale:) of the user's locale; root's is
    // not the user's); nil: the helper's own
    public var fatCodePages: [UInt32]?
    // SelectedDrive.MediaType == FixedMedia (drive.c, IOCTL_DISK_GET_DRIVE_GEOMETRY_EX): FormatEx() lays NTFS out
    // differently for fixed drives; nil or false: removable media
    public var fixedMedia: Bool?
    // Files the GUI downloaded before START (BootCheck: Syslinux ldlinux.sys/.bss, GRUB core.img, grldr…)
    public var downloadDir: String?
    // Save drive image
    public var saveImagePath: String?
    public var saveImageType: SaveImageType?
    // Ownership of files the root helper creates for the user (save image, bad-blocks log)
    public var ownerUID: UInt32 = 0
    public var ownerGID: UInt32 = 0
    public var badBlocksLogDir: String?
    // Added for the FormatThread port
    public var archivePath: String?              // archive_path: extra files copied from a .zip after extraction
    public var appendSilent = false              // append_silent: " (SILENT)" label suffix for silent WUE media
    public var extVersion = 3                    // SETTING_USE_EXT_VERSION for the persistence partition (2…4)
    // ReadSetting32(SETTING_USE_UDF_VERSION): the UDF revision FormatNativeVds() asks VDS for (0x0250 = 2.50), 0: default
    public var udfVersion: Int?
    public var usbDebug: Bool?                   // usb_debug (Alt-.): the uuprintf() lines of the extraction
    // Alt-P, ToggleEsp(): the ToggleEsp01…08 settings. Non-nil makes the job an ESP toggle and nothing else.
    public var espToggle: [String]?
    // MSG_020…MSG_025 of the selected language, for the SizeToHumanReadable(…, FALSE, …) log and status lines;
    // nil (an older GUI) = English
    public var sizeUnits: SizeUnits?

    public init(device: DeviceIdentity) { self.device = device }
}

/// One JSON line helper → GUI. Text is never pre-localized by the helper: it sends Rufus MSG ids and arguments,
/// the GUI renders them in the current language, exactly where Rufus would (status bar, progress-bar info, log).
public struct HelperMessage: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case log          // uprintf(): English log line (the Rufus log is always English); id "raw" = uprintfs(), no line break
        case status       // PrintStatus(): status bar, left part
        case info         // PrintInfo(): text drawn inside the progress bar
        case progress     // UpdateProgress(op, percent); percent < 0 = advance one slot
        case progressInfo // UpdateProgressWithInfo(op, msg, processed, total)
        case ask          // a question the GUI must answer (bad blocks Abort/Retry/Ignore …): an `answer <word>` stdin line
        case label        // the volume label actually set (FAT label refresh)
        case setting      // WriteSettingStr(id, msg): the root helper never writes the user's settings itself
        case privacy      // macOS' privacy protection refused `msg` (a path); `id` = the PrivacyArea to allow it in
        case done         // FormatThread finished; `code` = Rufus ErrorStatus (0 = success)
    }
    public var t: Kind
    public var id: String?            // "MSG_231"
    public var args: [String]?        // already formatted; an argument "@MSG_307" means "localize MSG_307"
    public var msg: String?           // log text
    public var op: Int?               // enum action_type: OP_ANALYZE_MBR = 0 … OP_EXTRACT_ZIP
    public var percent: Double?
    public var processed: UInt64?
    public var total: UInt64?
    public var timeoutMs: Int?        // PrintStatusTimeout / PrintInfoDebug durations
    public var debug: Bool?           // PrintInfoDebug(): the English text goes to the log too
    public var code: UInt32?
    public init(t: Kind) { self.t = t }
}

/// enum action_type (rufus.h)
public enum RufusOp: Int, Codable, Sendable, CaseIterable {
    case analyzeMBR = 0, badBlocks, zeroMBR, partition, format, createFS, fixMBR, fileCopy, patch, finalize, extractZip
}
