import Foundation
import RufusCore

/// Port of format.c FormatThread(): the whole START sequence, in Rufus' order, with its log lines,
/// status/info messages and progress operations. Windows-only steps (drive letters, VDS, locking) map to
/// their macOS equivalents (unmount/claim the disk, wait for DiskArbitration).
struct FormatThread {
    let job: FormatJob
    let e: RufusEmitter
    let c: Components
    let resources: URL

    private var report: ImgReport { job.imgReport ?? ImgReport() }
    private var disk: String { job.device.bsdName }

    /// format.c: windows_to_go = (image_options & IMOP_WINTOGO) && boot_type == BT_IMAGE && HAS_WINTOGO(img_report)
    /// && the image option combo is on IMOP_WIN_TO_GO
    private var windowsToGo: Bool { job.imageOption == .winToGo && job.bootType == .image && report.hasWinToGo }

    func run() throws {
        // MacRufus deviation: no idle sleep while the drive is written (see SleepAssertion)
        let awake = SleepAssertion(reason: "MacRufus is writing to \(disk)")
        defer { awake.release() }
        let ctx = FormatContext(job: job, report: report, e: e, disk: disk)
        let large = job.device.size > 1 * TB
        if large { e.log("Notice: Large drive detected (may produce short writes)") }

        // GetPhysicalHandle() + RemoveDriveLetters() + DeletePartition(): claim the disk
        e.info("MSG_225")
        let guardian = try MountGuard(wholeDisk: disk, e: e)
        defer { guardian.release() }
        do {
            try format(ctx, guardian: guardian)
        } catch {
            // On an error or a cancellation the volume is closed as Windows leaves it when Rufus stops: what was
            // written stays on a consistent volume. The writers keep the FAT, directories and NTFS' cluster bitmap in
            // memory until they are closed.
            if ctx.volume != nil { try? c.fs.closeVolume(ctx) }
            remountAfterError(ctx, guardian: guardian)
            throw error
        }
    }

    private func format(_ ctx: FormatContext, guardian: MountGuard) throws {
        let extra = RufusPartitionPlan.Extra.forJob(job, report: report, windowsToGo: windowsToGo)
        let isImageDD = job.bootType == .image && job.writeAsImage
        try unmountDisk()
        e.info("MSG_239", ["@MSG_307"])
        try e.checkCancel()

        let dev = try openDisk(ctx)
        if !job.zeroDrive && !job.writeAsImage {
            e.info("MSG_226")
            analyzeMBR(dev)
            e.progress(.analyzeMBR, -1)
        }
        if job.zeroDrive {
            try DriveWriter(dev: dev, job: job, e: e).zeroDrive()
            dev.close()
            return try remountAfterImage(isImageDD: false, guardian: guardian)
        }

        let prep = DiskPrep(disk: disk, e: e)
        if job.bootType != .image || (report.isISO && !job.writeAsImage) {
            do {
                try prep.clearMBRGPT(dev)
                prep.initializeDisk()
            } catch {
                e.log("Could not reset partitions")
                throw error
            }
        }

        if let pass = job.badBlocksPassIndex {
            try BadBlocks.check(dev: dev, passIndex: pass, job: job, e: e, clearMBRGPT: { try? prep.clearMBRGPT(dev, checkCancel: false) })
            // Especially after destructive badblocks test, you must zero the MBR/GPT completely
            do { try prep.clearMBRGPT(dev) } catch {
                e.log("Could not zero MBR/GPT")
                throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
            }
        }

        if isImageDD {
            // Special case for FFU images: DriveWriter applies them (FFUApply) where format.c runs DISM
            try DriveWriter(dev: dev, job: job, e: e).writeImage()
            dev.sync()
            // safe_unlockclose(hPhysicalDrive) before the remount: macOS hides the partitions while it is open
            dev.close()
            return try remountAfterImage(isImageDD: true, guardian: guardian)
        }

        e.progress(.zeroMBR, -1)
        try e.checkCancel()

        // CreatePartition()
        let uefiImg = extra.contains(.uefiNTFS) ? try? Data(contentsOf: resources.appendingPathComponent("uefi-ntfs.img")) : nil
        let plan: RufusPartitionPlan
        do {
            plan = try RufusPartitionPlan.compute(
                style: job.partitionStyle, fileSystem: job.fileSystem, bootable: job.bootType != .nonBootable,
                extra: extra, diskSize: dev.size, sectorSize: dev.sectorSize, clusterSize: UInt64(job.clusterSize),
                oldBIOSFixes: job.oldBIOSFixes, writeAsESP: job.writeAsESP, persistenceSize: job.persistenceSize,
                uefiNTFSSize: UInt64(uefiImg?.count ?? 0))
            try prep.createPartition(dev, plan: plan, uefiNTFSImage: uefiImg,
                                     mbrUEFIMarker: job.partitionStyle == .mbr && job.targetType == .uefi)
        } catch let f as RufusFailure { throw f } catch {
            e.log("\(error)")
            throw RufusFailure(RufusError.rufus(RufusError.partitionFailure), "\(error)")
        }
        ctx.plan = plan
        e.progress(.partition, -1)

        // Release the raw disk so macOS re-reads the table (the Windows code closes the volume here)
        // macOS hides the partition nodes while the whole disk is open read-write: release it for formatting
        try releaseAfterLayout(dev, prep: prep, count: plan.style == .sfd ? 0 : plan.partitions.count)
        try e.checkCancel()

        // Persistence partition first, before anything macOS would want to mount
        if let ci = plan.casperIndex {
            let ext = (2...4).contains(job.extVersion) ? job.extVersion : 3
            e.log("Using \(report.usesCasper ? "Ubuntu" : "Debian")-like method to enable persistence")
            var flags: FormatFlags = report.usesCasper ? [] : .createPersistenceConf
            if job.quickFormat { flags.insert(.quick) }
            do {
                try c.fs.formatPartition(ctx, device: ctx.partitionDevice(ci), partition: plan.partitions[ci],
                                         fs: FileSystemType(rawValue: FileSystemType.ext2.rawValue + ext - 2)!, clusterSize: 0,
                                         label: report.usesCasper ? "casper-rw" : "persistence", flags: flags)
            } catch let f as RufusFailure { throw f } catch {
                throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
            }
        }

        // Label
        var label = job.label
        if job.appendSilent && !label.contains(" (SILENT)") { label += " (SILENT)" }
        if job.fileSystem.rawValue < FileSystemType.ext2.rawValue {
            label = toValidLabel(label, fat: [.fat16, .fat32, .exfat].contains(job.fileSystem))
        }
        var cluster = job.clusterSize
        if cluster < 0x200 || job.writeAsESP { cluster = 0 }
        var flags: FormatFlags = .force
        if job.quickFormat { flags.insert(.quick) }
        if job.fileSystem == .ntfs && job.enableNTFSCompression { flags.insert(.compression) }
        if job.writeAsESP { flags.insert(.largeFAT32) }
        do {
            try c.fs.formatPartition(ctx, device: ctx.mainDevice, partition: plan.main, fs: job.fileSystem,
                                     clusterSize: cluster, label: label, flags: flags)
        } catch {
            // ErrorStatus as FormatPartition() left it: ERROR_CANCELLED once the user cancelled
            let status = e.cancelled ? RufusError.rufus(RufusError.cancelled)
                                     : (error as? RufusFailure)?.status ?? RufusError.rufus(RufusError.writeFault)
            // format.c:1813 uprintf("Format error: %s", StrError(ErrorStatus, TRUE)): the en-US text
            e.log("Format error: \(Localization(file: Localization.loadFile(), code: "en-US").strError(status))")
            throw RufusFailure(status, "\(error)")
        }

        // "Thanks to Microsoft, we must fix the MBR AFTER the drive has been formatted"
        if job.partitionStyle == .mbr || (job.bootType != .nonBootable && job.partitionStyle == .gpt) {
            e.info("MSG_228")
            let whole = try openDisk(ctx)
            do {
                try c.boot.writeMBR(ctx, dev: whole)
                try c.boot.writeSBR(ctx, dev: whole)
            } catch let f as RufusFailure { throw f } catch {
                throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
            }
            try releaseAfterLayout(whole, prep: prep, count: plan.style == .sfd ? 0 : plan.partitions.count)
            e.progress(.fixMBR, -1)
        }
        usleep(200_000)
        try e.checkCancel()

        // "Disable file indexing, unless it was force-enabled by the user": SetFileAttributes(root,
        // FILE_ATTRIBUTE_NOT_CONTENT_INDEXED) on the remounted volume. NTFSFormatter and FormatExReFS have set it on the
        // root already; UDF does not store it (Windows leaves the root's attributes unchanged).
        if !job.enableFileIndexing && (job.fileSystem == .ntfs || job.fileSystem == .udf || job.fileSystem == .refs) {
            e.log("Disabling file indexing...")
        }

        // Refresh the drive label: we need the exact stored label to patch config files
        if let l = c.fs.volumeLabel(ctx, device: ctx.mainDevice, fs: job.fileSystem) {
            ctx.report.usbLabel = job.fileSystem.isExt ? label : l
        } else if job.fileSystem.rawValue < FileSystemType.ext2.rawValue {
            e.log("WARNING: Failed to refresh label")
        }

        if job.bootType != .nonBootable {
            if job.bootType == .uefiNTFS {
                // All good
            } else if job.targetType == .uefi {
                guard job.bootType == .image && report.isEFIBootable && job.fileSystem.rawValue <= FileSystemType.ntfs.rawValue else {
                    throw RufusFailure(RufusError.rufus(RufusError.installFailure), "UEFI sanity check")
                }
            } else if job.bootType == .syslinuxV4 || job.bootType == .syslinuxV6 ||
                        (job.bootType == .image && (report.hasSyslinux || report.hasReactOS) &&
                         (!report.hasWindows || !job.allowDualUEFIBIOS)) {
                do { try c.boot.installSyslinux(ctx, partitionDevice: ctx.mainDevice) } catch {
                    e.log("\(error)")
                    throw RufusFailure(RufusError.rufus(RufusError.installFailure), "\(error)")
                }
            } else {
                e.info("MSG_229")
                do { try c.boot.writePBR(ctx, partitionDevice: ctx.mainDevice) } catch let f as RufusFailure { throw f } catch {
                    throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
                }
            }
        } else if job.extendedLabel {
            try openVolume(ctx)
            try c.boot.setAutorun(ctx)
        }
        try e.checkCancel()

        // RemountVolume(): (re)open the volume for file copy
        try openVolume(ctx)
        try e.checkCancel()

        // ErrorStatus = RUFUS_ERROR(APPERR(ERROR_CANT_PATCH)) does not stop FormatThread: it finalizes the drive and
        // only skips the archive copy (format.c:1955-2031)
        var patchError: UInt32?
        if job.bootType != .nonBootable {
            if job.bootType == .msdos || job.bootType == .freedos {
                e.progress(.fileCopy, -1)
                e.info("MSG_230")
                do { try c.boot.extractDOS(ctx) } catch let f as RufusFailure { throw f } catch {
                    throw RufusFailure(RufusError.rufus(RufusError.cannotCopy), "\(error)")
                }
            } else if job.bootType == .grub4dos {
                try c.boot.installGrub4DOS(ctx)
            } else if job.bootType == .image && job.imagePath != nil && (report.isISO || report.isWindowsImg) {
                e.progress(.fileCopy, 0)
                if windowsToGo {
                    e.info("MSG_268")
                    do { try c.image.setupWinToGo(ctx, fs: c.fs, useESP: extra.contains(.esp)) } catch let f as RufusFailure {
                        throw f
                    } catch {
                        e.log("\(error)")
                        throw RufusFailure(RufusError.app(RufusError.isoExtract), "\(error)")
                    }
                    if job.unattendXML != nil {
                        do { try c.image.applyWindowsCustomization(ctx, windowsToGo: true) } catch {
                            patchError = RufusError.app(RufusError.cantPatch)
                        }
                    }
                } else {
                    guard !report.isWindowsImg else { throw RufusFailure(RufusError.rufus(RufusError.notSupported), "WIM") }
                    do { try c.image.extractISO(ctx) } catch let f as RufusFailure { throw f } catch {
                        throw RufusFailure(RufusError.app(RufusError.isoExtract), "\(error)")
                    }
                    if report.hasKolibriOS {
                        do { try c.image.installKolibriOSLoader(ctx) } catch {
                            e.log("WARNING: Loader installation failed - KolibriOS will not boot!")
                        }
                    }
                    if (job.targetType == .uefi || job.allowDualUEFIBIOS) && report.hasWin7EFI {
                        e.info("MSG_232", ["@MSG_307"])
                        e.log("Win7 EFI boot setup")
                        do { try c.image.setupWin7EFI(ctx) } catch {
                            e.log("Failed to setup Win7 EFI boot")
                            patchError = RufusError.app(RufusError.cantPatch)
                        }
                    }
                    if job.targetType == .bios && report.hasWinPE {
                        do { try c.image.setupWinPE(ctx) } catch { patchError = RufusError.app(RufusError.cantPatch) }
                    }
                    if job.unattendXML != nil {
                        do { try c.image.applyWindowsCustomization(ctx, windowsToGo: false) } catch {
                            patchError = RufusError.app(RufusError.cantPatch)
                        }
                    }
                }
            }

            e.progress(.finalize, -1)
            e.info("MSG_233")
            if job.bootType == .image && job.imagePath != nil && report.isISO && !windowsToGo {
                try c.image.updateMD5Sum(ctx)
            }
            if job.extendedLabel { try c.boot.setAutorun(ctx) }
            try c.fs.closeVolume(ctx)
            if job.bootType == .image && report.isISO && job.fileSystem == .ntfs {
                try c.fs.checkDisk(ctx, device: ctx.mainDevice)
                e.progress(.finalize, -1)
            }
            try openVolume(ctx)
        }

        // Copy any additional files from an optional zip archive
        if patchError == nil {
            e.progress(.extractZip, 0)
            if let a = job.archivePath, job.fileSystem.rawValue < FileSystemType.ext2.rawValue {
                do { try c.image.extractZip(ctx, archive: a) } catch { e.log("WARNING: Could not copy additional files") }
            }
        }
        try c.fs.closeVolume(ctx)
        // Rufus leaves the volume mounted with a drive letter: mount it for the user, once our mount guard is gone
        guardian.stop()
        mountForUser()
        if let p = patchError { throw RufusFailure(p, "patch") }
    }

    // MARK: - macOS equivalents of the Windows drive handling

    private func unmountDisk() throws {
        try TargetIdentity.verify("/dev/" + disk)
        _ = try? Shell.run("/usr/sbin/diskutil", ["unmountDisk", "force", disk], allowFailure: true)
    }

    private func openDisk(_ ctx: FormatContext) throws -> RawDevice {
        do {
            let d = try RawDevice("/dev/r\(disk)", write: true)
            ctx.sectorSize = d.sectorSize; ctx.diskSize = d.size
            guard d.sectorSize >= 512 else {
                e.log("Unexpected sector size (\(d.sectorSize)) - Aborting")
                throw RufusFailure(RufusError.rufus(RufusError.notSupported), "sector size")
            }
            return d
        } catch let f as RufusFailure { throw f } catch {
            e.log("\(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
        }
    }

    /// Close the whole disk (sync first) and wait until macOS has re-published the partition nodes.
    private func releaseAfterLayout(_ dev: RawDevice, prep: DiskPrep, count: Int) throws {
        dev.close()
        try prep.waitForPartitions(count)
        try unmountDisk()
    }

    private func openVolume(_ ctx: FormatContext) throws {
        if ctx.volume != nil { return }
        do { try c.fs.openVolume(ctx, device: ctx.mainDevice, fs: job.fileSystem) } catch let f as RufusFailure { throw f } catch {
            e.log("Could not remount \(ctx.mainDevice): \(error)")
            throw RufusFailure(RufusError.app(RufusError.cantMountVolume), "\(error)")
        }
    }

    /// AnalyzeMBR(hPhysicalDrive, "Drive", FALSE): log what boot record the drive had.
    private func analyzeMBR(_ dev: RawDevice) {
        guard let s0 = try? dev.read(at: 0, count: Int(dev.sectorSize)) else { return }
        if s0[510] != 0x55 || s0[511] != 0xAA {
            e.log("Drive does not have an x86 Master Boot Record")
        } else {
            e.log("Drive has an x86 Master Boot Record")
        }
    }

    /// The `out:` block for DD images: re-read the table and mount the first mountable volume.
    private func remountAfterImage(isImageDD: Bool, guardian: MountGuard) throws {
        if isImageDD { e.info("MSG_320", ["@MSG_307"]) }
        usleep(200_000)
        guardian.stop()
        mountForUser()
    }

    /// MacRufus deviation: mounted read-only. A writable macOS mount changes the drive Rufus made within seconds
    /// (.fseventsd at the root, the FSInfo hints, the volume label entry's time); a read-only one writes nothing.
    /// Ejecting and plugging the drive in again gives a normal writable mount, which the log says when a volume
    /// was mounted.
    private func mountForUser() {
        guard TargetIdentity.stillTarget("/dev/" + disk) else { return }
        _ = try? Shell.run("/usr/sbin/diskutil", ["mountDisk", "readOnly", disk], allowFailure: true)
        // diskutil reports success even when nothing could be mounted
        if VolumeCleanup.mounts().contains(where: { VolumeCleanup.isOnDisk(($0.0 as NSString).lastPathComponent, disk) }) {
            e.logLocalized("macrufus:readonly_mount")
        }
    }

    /// The `out:` block after an error or a cancellation (format.c:2043-2074): a DD image is remounted regardless
    /// of the error, and otherwise the main volume is ("Re-mounted volume as %c: after error"), read-only as above.
    private func remountAfterError(_ ctx: FormatContext, guardian: MountGuard) {
        let isImageDD = job.bootType == .image && job.writeAsImage
        if isImageDD {
            e.info("MSG_320", ["@MSG_307"])
            usleep(200_000)
        }
        guardian.stop()
        mountForUser()
        if !isImageDD, let v = VolumeCleanup.mountedNode(onDisk: disk) {
            e.log("Re-mounted volume as \(v) after error")
        }
    }

    /// format.c ToValidLabel()
    func toValidLabel(_ s: String, fat: Bool) -> String {
        fat ? sanitizedFATLabel(s, diskSize: job.device.size, log: e.log) : sanitizedNTFSLabel(s)
    }
}

extension FileSystemType {
    var isExt: Bool { self == .ext2 || self == .ext3 || self == .ext4 }
}
