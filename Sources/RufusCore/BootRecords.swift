import Foundation

// The boot-record decisions of format.c WriteMBR() / WriteSBR() / WritePBR() and syslinux.c, as pure functions of the
// FormatJob and the image report, so they can be tested without a drive. The helper ("Boot/") does the I/O through
// Rufus' ms-sys (CMsSys) exactly as these functions decide.

/// Versions of the boot files embedded in Rufus 4.16 (res/grub/grub_version.h, res/grub2/grub2_version.h and
/// the ldlinux.sys resources, which rufus.c reads with GetSyslinuxVersion() at startup).
public enum EmbeddedBootVersions {
    public static let grub4dos = "0.4.6a"                         // GRUB4DOS_VERSION
    public static let grub2 = "2.16"                              // GRUB2_PACKAGE_VERSION
    /// embedded_sl_version[] / _str[] / _ext[] for v4 (index 0) and v6 (index 1)
    public static let syslinux: [UInt16] = [0x0407, 0x0604]
    public static let syslinuxStr = ["4.07", "6.04"]
    public static let syslinuxExt = ["/2013-07-25", "/pre1"]
}

/// The MBR WriteMBR() writes, in its order of preference.
public enum MBRKind: String, Sendable, Equatable {
    case rufusProtective = "Rufus protective"  // write_rufus_msg_mbr (GPT)
    case zeroed = "Zeroed"                      // write_zero_mbr
    case syslinux = "Syslinux"                  // write_syslinux_mbr
    case grub2 = "Grub 2.0"                     // write_grub2_mbr
    case grub4dos = "Grub4DOS"                  // write_grub4dos_mbr
    case reactos = "ReactOS"                    // write_reactos_mbr
    case kolibrios = "KolibriOS"                // write_kolibrios_mbr
    case rufus = "Rufus"                        // write_rufus_mbr (APPLICATION_NAME)
    case windows7 = "Windows 7"                 // write_win7_mbr
}

/// What WriteSBR() writes after the MBR (sub_type).
public enum SBRKind: Sendable, Equatable {
    case none
    case grub4dos            // grldr.mbr minus its first 512 bytes, at 0x200
    case grub2               // core.img (downloaded for the ISO's version, or embedded), at 0x200
    case protectiveMessage   // res/mbr/msg.txt at 17 KB (BT_MAX)
}

/// The partition boot record WritePBR() writes.
public enum PBRKind: String, Sendable, Equatable {
    case fat16, fat16FreeDOS, fat16ReactOS                 // write_fat_16_br / _fd_ / _ros_
    case fat32, fat32FreeDOS, fat32ReactOS, fat32KolibriOS  // write_fat_32_br / _fd_ / _ros_ / _kos_
    case fat32PE, fat32NT                                   // write_fat_32_pe_br (bootmgr) / _nt_ (NTLDR WinPE)
    case ntfs                                               // write_ntfs_br
    case none                                               // ext2/3/4: nothing to do
}

public enum BootRecords {
    /// WriteMBR(): needs_masquerading = HAS_WINPE(img_report) && !img_report.uses_minint
    public static func needsMasquerading(_ r: ImgReport) -> Bool { r.hasWinPE && !r.usesMinint }

    /// The partition-type fix WriteMBR() applies to entry 0 (buffer[0x1c2]): FAT16 → 0x0e, FAT32 → 0x0c, else unchanged.
    public static func fixedPartitionType(_ current: UInt8, fs: FileSystemType) -> UInt8 {
        switch fs {
        case .fat16: return 0x0e
        case .fat32: return 0x0c
        default: return current
        }
    }

    /// The boot indicator WriteMBR() sets on entry 0 (buffer[0x1be]), nil when it leaves it alone.
    public static func bootIndicator(_ job: FormatJob, report r: ImgReport) -> UInt8? {
        guard job.bootType != .nonBootable && job.targetType == .bios else { return nil }
        return needsMasquerading(r) ? 0x81 : 0x80
    }

    /// The MBR boot code WriteMBR() selects ("a case statement with complex conditions listed by order of preference").
    public static func mbrKind(_ job: FormatJob, report r: ImgReport) -> MBRKind {
        if job.partitionStyle == .gpt { return .rufusProtective }
        let bt = job.bootType
        let windowsMBR: MBRKind = (needsMasquerading(r) || job.useRufusMBR) ? .rufus : .windows7
        if bt == .image && r.hasWindows && job.allowDualUEFIBIOS && job.targetType == .bios { return windowsMBR }
        if bt == .nonBootable || job.targetType == .uefi { return .zeroed }
        if bt == .syslinuxV4 || bt == .syslinuxV6 || (bt == .image && r.hasSyslinux) { return .syslinux }
        if (bt == .image && r.hasGrub2 != 0) || bt == .grub2 { return .grub2 }
        if (bt == .image && r.hasGrub4dos) || bt == .grub4dos { return .grub4dos }
        if bt == .reactos { return .reactos }
        if bt == .image && r.hasKolibriOS && job.fileSystem.isFAT { return .kolibrios }
        return windowsMBR
    }

    /// WriteSBR(): "Syslinux has precedence over Grub"; BT_MAX (protective message) for bootable GPT.
    public static func sbrKind(_ job: FormatJob, report r: ImgReport) -> SBRKind {
        var sub = job.bootType
        if job.bootType == .image && !r.hasSyslinux {
            if r.hasGrub4dos { sub = .grub4dos }
            if r.hasGrub2 != 0 { sub = .grub2 }
        }
        if job.bootType != .nonBootable && job.partitionStyle == .gpt { return .protectiveMessage }
        switch sub {
        case .grub4dos: return .grub4dos
        case .grub2: return .grub2
        default: return .none
        }
    }

    /// bt_to_name()
    public static func pbrBootName(_ job: FormatJob, report r: ImgReport) -> String {
        switch job.bootType {
        case .freedos: return "FreeDOS"
        case .reactos: return "ReactOS"
        default: return (job.bootType == .image && r.hasKolibriOS) ? "KolibriOS" : "Standard"
        }
    }

    /// WritePBR(): the boot record for `fs` (actual_fs_type). Throws the Rufus log line for unsupported cases.
    public static func pbrKind(_ job: FormatJob, report r: ImgReport, fs: FileSystemType) throws -> PBRKind {
        let bt = job.bootType
        switch fs {
        case .fat16:
            if bt == .freedos { return .fat16FreeDOS }
            if bt == .reactos { return .fat16ReactOS }
            if bt == .image && r.hasKolibriOS { throw BootRecordError("FAT16 is not supported for KolibriOS") }
            return .fat16
        case .fat32:
            if bt == .freedos { return .fat32FreeDOS }
            if bt == .reactos { return .fat32ReactOS }
            if bt == .image && r.hasKolibriOS { return .fat32KolibriOS }
            if bt == .image && r.hasAnyBootmgr { return .fat32PE }        // HAS_BOOTMGR() (format.c:1038)
            if bt == .image && r.hasWinPE { return .fat32NT }
            return .fat32
        case .ntfs:
            return .ntfs
        case .ext2, .ext3, .ext4:
            return .none
        default:
            throw BootRecordError("Unsupported FS for FS BR processing - aborting")
        }
    }

    /// InstallSyslinux(): use_v5 = BT_SYSLINUX_V6 || (BT_IMAGE && SL_MAJOR(sl_version) >= 5)
    public static func syslinuxUsesV5(_ job: FormatJob, report r: ImgReport) -> Bool {
        job.bootType == .syslinuxV6 || (job.bootType == .image && (r.slVersion >> 8) >= 5)
    }
}

public struct BootRecordError: Error, CustomStringConvertible {
    public let description: String
    public init(_ s: String) { description = s }
}
