import Foundation
import RufusCore

/// State FormatThread() shares with the functions it calls (Rufus keeps these in globals:
/// SelectedDrive, partition_index[], img_report.usb_label, drive_name…).
final class FormatContext {
    let job: FormatJob
    var report: ImgReport
    let e: RufusEmitter
    let disk: String                     // diskN
    var plan: RufusPartitionPlan? { didSet { TargetIdentity.setPlan(plan) } }
    var sectorSize: UInt64 = 512
    var diskSize: UInt64 = 0
    /// Mount point of the main partition when macOS mounts it (the UDF fallback, see VolumeWriter.swift), nil
    /// otherwise.
    var mountPoint: String?
    /// The writer for the main partition's file system (see VolumeWriter.swift).
    var volume: VolumeWriter?
    /// ErrorStatus set by a step that carries on all the same ("Try to continue... but report a failure")
    var errorStatus: UInt32?

    init(job: FormatJob, report: ImgReport, e: RufusEmitter, disk: String) {
        self.job = job; self.report = report; self.e = e; self.disk = disk
    }

    /// /dev/rdiskNsM of a plan partition (macOS numbers them in table order, from 1); the whole disk for a super
    /// floppy disk, whose file system starts at sector 0.
    func partitionDevice(_ index: Int) -> String {
        plan?.style == .sfd ? "/dev/r\(disk)" : "/dev/r\(disk)s\(index + 1)"
    }
    var mainDevice: String { partitionDevice(plan?.mainIndex ?? 0) }
}

/// FormatPartition() flags (format.h FP_*).
struct FormatFlags: OptionSet {
    let rawValue: Int
    static let force = FormatFlags(rawValue: 1 << 0)
    static let quick = FormatFlags(rawValue: 1 << 1)
    static let compression = FormatFlags(rawValue: 1 << 2)
    static let largeFAT32 = FormatFlags(rawValue: 1 << 3)
    static let noBoot = FormatFlags(rawValue: 1 << 4)
    static let createPersistenceConf = FormatFlags(rawValue: 1 << 5)
}

// MARK: - The components FormatThread drives: RufusFileSystems, RufusBoot and RufusImage implement them.

/// File systems: format.c FormatPartition() and access to the formatted volume.
protocol FileSystemComponent {
    /// FormatPartition(): `device` is the partition's raw node; `size`/`offset` as planned.
    func formatPartition(_ ctx: FormatContext, device: String, partition: RufusPartitionPlan.Partition,
                         fs: FileSystemType, clusterSize: UInt32, label: String, flags: FormatFlags) throws
    /// Open the main partition for writing: MacRufus' own writers (FAT, exFAT, UDF), the libraries (NTFS, ext), or
    /// a macOS mount for a UDF layout the UDF writer does not take. Sets ctx.volume (and ctx.mountPoint when macOS
    /// mounts it).
    func openVolume(_ ctx: FormatContext, device: String, fs: FileSystemType) throws
    /// RemountVolume()/unmount: flush and close ctx.volume.
    func closeVolume(_ ctx: FormatContext) throws
    /// GetVolumeInformation(): the label as the file system stores it (img_report.usb_label).
    func volumeLabel(_ ctx: FormatContext, device: String, fs: FileSystemType) -> String?
    /// CheckDisk() after an NTFS ISO extraction ("NTFS fixup").
    func checkDisk(_ ctx: FormatContext, device: String) throws
}

/// Boot records and bootloaders: WriteMBR/WriteSBR/WritePBR, InstallSyslinux, ExtractDOS, Grub4DOS, SetAutorun.
protocol BootComponent {
    func writeMBR(_ ctx: FormatContext, dev: RawDevice) throws
    func writeSBR(_ ctx: FormatContext, dev: RawDevice) throws
    func writePBR(_ ctx: FormatContext, partitionDevice: String) throws
    func installSyslinux(_ ctx: FormatContext, partitionDevice: String) throws
    func extractDOS(_ ctx: FormatContext) throws
    func installGrub4DOS(_ ctx: FormatContext) throws
    func setAutorun(_ ctx: FormatContext) throws
}

/// Image extraction: iso.c ExtractISO and the post-extraction fixups.
protocol ImageComponent {
    func extractISO(_ ctx: FormatContext) throws
    func installKolibriOSLoader(_ ctx: FormatContext) throws
    func setupWin7EFI(_ ctx: FormatContext) throws
    func setupWinPE(_ ctx: FormatContext) throws
    /// ApplyWindowsCustomization(drive, unattend_xml_flags [| UNATTEND_WINDOWS_TO_GO])
    func applyWindowsCustomization(_ ctx: FormatContext, windowsToGo: Bool) throws
    /// wue.c SetupWinToGo(): apply the install image to the main (NTFS) partition and make it bootable
    func setupWinToGo(_ ctx: FormatContext, fs: FileSystemComponent, useESP: Bool) throws
    func updateMD5Sum(_ ctx: FormatContext) throws
    func extractZip(_ ctx: FormatContext, archive: String) throws
}

struct Components {
    var fs: FileSystemComponent
    var boot: BootComponent
    var image: ImageComponent
}
