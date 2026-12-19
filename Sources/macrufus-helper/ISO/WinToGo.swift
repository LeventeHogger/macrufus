import Foundation
import RufusCore
import CWimlib

/// wue.c SetupWinToGo(): apply the selected install.wim edition to the NTFS partition (vhd.c WimApplyImage()),
/// format the ESP, make the drive bootable (bcdboot), set the internal drives offline (dism) and disable WinRE
/// (bcdedit).
/// MacRufus deviation: Windows' bcdboot, dism and bcdedit do not exist on macOS. Their effect is reproduced:
/// BCDBoot below copies the boot files and builds the BCD store (RufusCore BCDStore), and the offlineServicing
/// settings are written into the applied Windows' SYSTEM hive (Unattend.applyOfflineServicing). The image is
/// applied with wimlib's NTFS-3G backend straight onto the unmounted partition, so it gets full NTFS metadata
/// (security descriptors, reparse points, hard links, short names), as Rufus' wimlib does through Windows.
struct WinToGo {
    let ctx: FormatContext
    let fs: FileSystemComponent
    var e: RufusEmitter { ctx.e }
    func log(_ s: String) { e.log(s) }

    /// SetupWinToGo(DriveIndex, drive_name, use_esp). `wim` is the install image file, `display` the name Rufus
    /// logs for it (image_path, or "image_path|sources/install.wim" inside an ISO).
    func setup(wim: String, display: String, index: Int, useESP: Bool) throws {
        log("Windows To Go mode selected")
        // Rufus refuses an ESP on removable media below Windows 10 1703 (the host's version): never the case here

        // wimlib needs the partition to itself: close the volume FormatThread opened (RemountVolume())
        try fs.closeVolume(ctx)
        guard try applyImage(wim, display: display, index: index, target: ctx.mainDevice) else {
            log("Failed to apply Windows To Go image")
            throw RufusFailure(RufusError.app(RufusError.isoExtract), "apply")
        }
        try e.checkCancel()

        var esp: VolumeWriter?
        var espDevice: String?
        if useESP, let plan = ctx.plan, let ei = plan.espIndex {
            log("Setting up EFI System Partition")
            let sector = UInt32(ctx.sectorSize)
            let cluster: UInt32 = sector <= 1024 ? 1024 : sector <= 4096 ? 4096 : sector
            // No label, Large FAT32 (see wue.c for why)
            do {
                try fs.formatPartition(ctx, device: ctx.partitionDevice(ei), partition: plan.partitions[ei], fs: .fat32,
                                       clusterSize: cluster, label: "",
                                       flags: [.quick, .force, .largeFAT32, .noBoot, .noProgress])
            } catch {
                log("Could not format EFI System Partition")
                throw (error as? RufusFailure) ?? RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
            }
            usleep(200_000)
            // AltMountVolume()
            do { esp = try VolumeWriters.open(device: ctx.partitionDevice(ei), fs: .fat32, e: e) } catch {
                log("\(error)")
                throw RufusFailure(RufusError.app(RufusError.cantAssignLetter), "\(error)")
            }
            espDevice = ctx.partitionDevice(ei)
        }
        let os = try VolumeWriters.open(device: ctx.mainDevice, fs: .ntfs, e: e)
        // Only for the paths that throw: the ESP writer keeps directories and FAT in memory until finish(), so a
        // failure there is a failure to enable boot (below)
        var espFinished = false
        defer { if !espFinished { try? esp?.finish() } }
        let system = esp ?? os
        let systemName = espDevice ?? ctx.mainDevice, osName = ctx.mainDevice

        // bcdboot <drive>\Windows /v [/offline] [/bootex] /f UEFI|BIOS|ALL /s <ESP or drive>
        log("Enabling boot using command:")
        let r = ctx.report
        let bootex = ctx.job.unattendFlags & WindowsCustomization.useMS2023Bootloaders != 0 && os.exists("Windows/Boot/EFI_EX")
        let firmware = r.hasBootmgrBIOS ? (r.hasBootmgrEFI ? "ALL" : "BIOS") : "UEFI"
        log("bcdboot.exe \(osName)\\Windows /v /offline \(bootex ? "/bootex " : "")/f \(firmware) /s \(systemName)")
        var efiStore: String?, bootFailure: RufusFailure?
        do {
            efiStore = try BCDBoot(ctx: ctx, os: os, system: system, systemOffset: espOffset(useESP), bootex: bootex)
                .run(firmware: firmware)
        } catch {
            // Try to continue... but report a failure
            log("  \(error)")
            log("Failed to enable boot")
            bootFailure = RufusFailure(RufusError.app(RufusError.isoExtract), "bcdboot")
        }
        e.progressInfo(.fileCopy, "MSG_267", 99, 100, force: true)

        // dism /Image:<drive>\ /Apply-Unattend:<unattend.xml>: the offlineServicing pass
        if ctx.job.unattendFlags & WUE.offlineInternalDrives.rawValue != 0 {
            log("Setting the target's internal drives offline using command:")
            log("dism.exe /Image:\(osName)\\ /Apply-Unattend:\"unattend.xml\"")
            do {
                let path = "Windows/System32/config/SYSTEM"
                // The offline registry API replays the hive's transaction logs, which wimlib applied next to it
                let hive = try RegistryHiveLog.load(BCDBoot.read(os, path), name: path, readLog: { ext in
                    os.exists(path + ext) ? try? BCDBoot.read(os, path + ext) : nil
                }, log: { log("  \($0)") })
                for l in try Unattend.applyOfflineServicing(hive, flags: WUE(rawValue: ctx.job.unattendFlags)) { log("  \(l)") }
                let out = hive.data()
                // Rewritten in place: the file keeps its security descriptor and attributes
                let f = try os.createFile(path, size: UInt64(out.count))
                try out.withUnsafeBytes { try f.write($0) }
                try f.close()
            } catch {
                log("  \(error)")
            }
        }

        // bcdedit /store <ESP or drive>\EFI\Microsoft\Boot\BCD /set {default} recoveryenabled no
        log("Disabling use of the Windows Recovery Environment using command:")
        log("bcdedit.exe /store \(systemName)\\EFI\\Microsoft\\Boot\\BCD /set {default} recoveryenabled no")
        if let p = efiStore {
            do {
                try BCDBoot.write(system, p, try BCDStore.disableRecovery(store: BCDBoot.read(system, p)))
            } catch {
                log("  \(error)")
            }
        }
        e.progressInfo(.fileCopy, "MSG_267", 100, 100, force: true)

        // AltUnmountVolume(ms_efi): the ESP's bcdboot files reach the drive here
        if let esp {
            espFinished = true
            do { try esp.finish() } catch {
                log("  \(error)")
                if bootFailure == nil {
                    log("Failed to enable boot")
                    bootFailure = RufusFailure(RufusError.app(RufusError.isoExtract), "bcdboot")
                }
            }
        }
        try os.finish()
        // "Try to continue... but report a failure" (wue.c:1082-1086): SetupWinToGo() still returns TRUE
        if let f = bootFailure { ctx.errorStatus = f.status }
        // FormatThread carries on with the Windows volume open (ApplyWindowsCustomization)
        try fs.openVolume(ctx, device: ctx.mainDevice, fs: .ntfs)
    }

    private func espOffset(_ useESP: Bool) -> UInt64? {
        guard useESP, let p = ctx.plan, let i = p.espIndex else { return nil }
        return p.partitions[i].offset
    }

    // MARK: vhd.c WimApplyImage() + WimProgressFunc()

    func applyImage(_ path: String, display: String, index: Int, target: String) throws -> Bool {
        log("Opening: \(display):[\(index)]")
        let wim: WimFile
        do { wim = try WimFile(path) } catch let w as WimError {
            log("Failed to open '\(display)': Wimlib error \(w.code)")
            return false
        }
        var initDone = [false, false, false]
        let marks = DriveWriter.LogProgress(e)
        func upTo98(_ processed: UInt64, _ total: UInt64) {
            // UpdateProgressWithInfoUpTo(98, OP_FILE_COPY, MSG_267, processed, total)
            e.progressInfo(.fileCopy, "MSG_267", processed &* 98, total &* 100)
        }
        wim.setProgress { msg, info in
            let x = info.pointee.extract
            switch msg {
            case WIMLIB_PROGRESS_MSG_EXTRACT_IMAGE_BEGIN:
                initDone = [false, false, false]
                func s(_ p: UnsafePointer<CChar>?) -> String { p.map { String(cString: $0) } ?? "" }
                self.log("Applying image \(x.image) (\"\(s(x.image_name))\") from '\(s(x.wimfile_name))' to '\(s(x.target))'")
            case WIMLIB_PROGRESS_MSG_EXTRACT_FILE_STRUCTURE:
                if !initDone[0] { self.log("Creating file structure..."); initDone[0] = true; marks.update(0, 0) }
                upTo98(x.current_file_count, x.end_file_count * 6)
                marks.update(x.current_file_count, x.end_file_count)
            case WIMLIB_PROGRESS_MSG_EXTRACT_STREAMS:
                if !initDone[1] { self.log("\nExtracting file data..."); initDone[1] = true; marks.update(0, 0) }
                upTo98(x.total_bytes + 4 * x.completed_bytes, x.total_bytes * 6)
                marks.update(x.completed_bytes, x.total_bytes)
            case WIMLIB_PROGRESS_MSG_EXTRACT_METADATA:
                if !initDone[2] { self.log("\nApplying metadata to files..."); initDone[2] = true; marks.update(0, 0) }
                upTo98(x.current_file_count + 5 * x.end_file_count, x.end_file_count * 6)
                marks.update(x.current_file_count, x.end_file_count)
                if x.current_file_count >= x.end_file_count { self.log("\n") }
            default: break
            }
            return self.e.cancelled ? WIMLIB_PROGRESS_STATUS_ABORT : WIMLIB_PROGRESS_STATUS_CONTINUE
        }
        // MacRufus: WIMLIB_EXTRACT_FLAG_NTFS, the target being the partition device (wimlib's NTFS-3G mode)
        try TargetIdentity.verify(target)
        do { try wim.extractImage(image: index, target: target, flags: WimFlags.extractNTFS) } catch let w as WimError {
            try e.checkCancel()
            log("\(w.message)")
            return false
        }
        return true
    }
}

/// bcdboot.exe <drive>\Windows /f UEFI|BIOS|ALL /s <system> [/bootex], for a newly applied Windows:
/// - UEFI: Windows\Boot\EFI (EFI_EX with /bootex) → \EFI\Microsoft\Boot, Fonts (Fonts_EX) and Resources below it,
///   bootmgfw.efi also as the removable-media loader \EFI\Boot\boot<arch>.efi, store \EFI\Microsoft\Boot\BCD
/// - BIOS: Windows\Boot\PCAT → \Boot, except bootmgr (→ \bootmgr) and bootnxt (→ \BOOTNXT), Fonts and Resources
///   below \Boot, store \Boot\BCD
/// The stores are built from the applied Windows\System32\config\BCD-Template (BCDStore.create()).
struct BCDBoot {
    let ctx: FormatContext
    let os: VolumeWriter
    let system: VolumeWriter
    /// Offset of the system partition when it is the ESP (nil: the Windows partition itself)
    let systemOffset: UInt64?
    let bootex: Bool

    /// Returns the path of the UEFI store, if one was made
    func run(firmware: String) throws -> String? {
        guard let ntfs = NTFSVolumeWriter.of(os) else { throw ISOTargetError("The Windows volume cannot be listed") }
        let tPath = "Windows/System32/config/BCD-Template"
        var t = try Self.read(os, tPath)
        // bcdboot loads the template as a hive (RegLoadKey), which replays its transaction logs; without usable logs
        // the template is still only read as it is
        if RegistryHiveLog.isDirty(t) {
            let logs = RegistryHiveLog.logExtensions.compactMap { ext in
                os.exists(tPath + ext) ? (try? Self.read(os, tPath + ext)).map { (tPath + ext, $0) } : nil
            }
            if let r = try? RegistryHiveLog.recover(primary: t, logs: logs) {
                ctx.e.log("  Replayed the pending transaction log entries of '\(tPath)' from \(r.applied.map { "'\($0)'" }.joined(separator: ", "))")
                t = r.data
            }
        }
        let sectors = try RawDevice("/dev/r\(ctx.disk)", write: false)
        let ident = DiskIdentity.parse([UInt8](try sectors.read(at: 0, count: 64 * 1024)), sectorSize: Int(sectors.sectorSize))
        sectors.close()
        guard let ident, let plan = ctx.plan,
              let osDev = ident.device(at: plan.main.offset),
              let sysDev = ident.device(at: systemOffset ?? plan.main.offset) else {
            throw ISOTargetError("Could not read the partition table")
        }
        let description = Self.osDescription(ctx.report)
        var efiStore: String?
        if firmware != "BIOS" {
            let src = bootex ? "Windows/Boot/EFI_EX" : "Windows/Boot/EFI"
            try copyTree(ntfs, src, "EFI/Microsoft/Boot")
            try copyTree(ntfs, bootex ? "Windows/Boot/Fonts_EX" : "Windows/Boot/Fonts", "EFI/Microsoft/Boot/Fonts")
            try copyTree(ntfs, "Windows/Boot/Resources", "EFI/Microsoft/Boot/Resources")
            var mgr = Data()
            _ = try system.read("EFI/Microsoft/Boot/bootmgfw.efi") { mgr.append(contentsOf: $0) }
            let arch = Int(RufusImageScan.peArch(mgr))
            guard arch > 0 && arch < RufusISO.efiArchname.count else { throw ISOTargetError("Unknown bootmgfw.efi architecture") }
            try Self.write(system, "EFI/Boot/boot\(RufusISO.efiArchname[arch]).efi", mgr)
            let store = try BCDStore.create(template: t, firmware: .uefi, system: sysDev, os: osDev, description: description)
            efiStore = "EFI/Microsoft/Boot/BCD"
            try Self.write(system, efiStore!, store)
        }
        if firmware != "UEFI" {
            for (name, isDir) in try ntfs.list("Windows/Boot/PCAT") {
                let lower = name.lowercased()
                if isDir { try copyTree(ntfs, "Windows/Boot/PCAT/\(name)", "Boot/\(name)"); continue }
                let dst = lower == "bootmgr" ? "bootmgr" : lower == "bootnxt" ? "BOOTNXT" : "Boot/\(name)"
                try copyFile("Windows/Boot/PCAT/\(name)", dst)
                if dst == "bootmgr" || dst == "BOOTNXT" { try? system.setHidden(dst, true) }
            }
            try copyTree(ntfs, "Windows/Boot/Fonts", "Boot/Fonts")
            try copyTree(ntfs, "Windows/Boot/Resources", "Boot/Resources")
            try Self.write(system, "Boot/BCD",
                           try BCDStore.create(template: t, firmware: .bios, system: sysDev, os: osDev, description: description))
        }
        return efiStore
    }

    /// The loader's description. MacRufus deviation: bcdboot takes it from its message table (template element
    /// 0x47000005); the same names are used here, chosen from the image.
    static func osDescription(_ r: ImgReport) -> String {
        let name = r.wimImages.first?.name ?? ""
        if name.localizedCaseInsensitiveContains("server") { return "Windows Server" }
        let b = r.winVersion.build
        if b >= 22000 { return "Windows 11" }
        if b >= 10240 { return "Windows 10" }
        if b >= 9600 { return "Windows 8.1" }
        return b >= 9200 ? "Windows 8" : "Windows 7"
    }

    /// Directory copy; with /bootex, "_EX" is dropped from the names (bootmgfw_EX.efi → bootmgfw.efi)
    func copyTree(_ src: NTFSVolumeWriter, _ from: String, _ to: String) throws {
        guard src.exists(from) else { return }
        try system.makeDirectory(to)
        for (name, isDir) in try src.list(from) {
            let dst = bootex ? name.replacingOccurrences(of: "_EX", with: "") : name
            if isDir { try copyTree(src, "\(from)/\(name)", "\(to)/\(dst)") } else { try copyFile("\(from)/\(name)", "\(to)/\(dst)") }
        }
    }

    func copyFile(_ from: String, _ to: String) throws {
        var d = Data()
        _ = try os.read(from) { d.append(contentsOf: $0) }
        try Self.write(system, to, d)
    }

    /// A registry hive of the applied image, read whole: refused past WimExtractedFile.maxSize (the image is the
    /// user's, the helper root)
    static func read(_ v: VolumeWriter, _ rel: String) throws -> Data {
        var d = Data()
        guard try v.read(rel, body: { b in
            guard d.count + b.count <= WimExtractedFile.maxSize else { throw ISOTargetError("\(rel) is too large") }
            d.append(contentsOf: b)
        }) else { throw ISOTargetError("\(rel) not found") }
        return d
    }

    static func write(_ v: VolumeWriter, _ rel: String, _ d: Data) throws {
        let parent = (rel as NSString).deletingLastPathComponent
        if !parent.isEmpty && !v.exists(parent) { try v.makeDirectory(parent) }
        if v.exists(rel) { try v.remove(rel) }
        let f = try v.createFile(rel, size: UInt64(d.count))
        try d.withUnsafeBytes { try f.write($0) }
        try f.close()
    }
}
