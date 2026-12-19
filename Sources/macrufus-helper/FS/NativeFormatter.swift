import Foundation
import RufusCore

/// format.c FormatNative(): what FormatEx() does on Windows. FAT, FAT32 and exFAT are written like Windows writes
/// them (FormatExWriter), and so are NTFS (NTFSFormatter), UDF (UDFFormatter) and ReFS (FormatExReFS);
/// EnableVolumeCompression() by libntfs-3g. With use_vds, FormatNativeVds(): the same volumes, VDS' log and progress.
struct NativeFormatter {
    let e: RufusEmitter
    /// SelectedDrive.DiskSize, for the UDF duration estimate
    let diskSize: UInt64
    /// enable_file_indexing (Alt-Q); otherwise NTFS and ReFS get FILE_ATTRIBUTE_NOT_CONTENT_INDEXED on their root
    var enableFileIndexing = false
    /// use_vds (Alt-V)
    var useVDS = false
    /// ReadSetting32(SETTING_USE_UDF_VERSION): usFsVersion of IVdsVolumeMF3::FormatEx2() for UDF (0x0250 = 2.50)
    var udfVersion = 0
    /// FormatEx()'s MediaType is FixedMedia (NTFS: the boot sector and the root's security descriptor)
    var fixedMedia = false

    func format(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                clusterSize: UInt32, label: String, flags: FormatFlags) throws {
        let fsName = RufusConst.fileSystemLabel[fs.rawValue]
        let dur = fs == .udf ? RufusFormat.udfDuration(diskSize: diskSize) : (0, 0)
        // NB: format.c compares FSName with "exFAT" for MSG_220, but only the UDF warning sets dur_mins/dur_secs
        if fs == .exfat && !(dur.0 == 0 && dur.1 == 0) {
            e.info("MSG_220", [fsName, "\(dur.0)", String(format: "%02d", dur.1)])
        } else {
            e.info("MSG_222", [fsName])
        }
        e.log("Formatting to \(fsName) (using \(useVDS ? "VDS" : "IFS"))")
        if useVDS { return try formatVDS(device: device, offset: offset, size: size, sectorSize: sectorSize, fs: fs,
                                         clusterSize: clusterSize, label: label, flags: flags) }
        guard fs != .refs else {
            // fmifs' FormatEx() no longer creates ReFS (rufus.c:416-418), and Rufus offers ReFS with VDS only
            throw FSErr.fail(RufusError.app(RufusError.incompatibleFS), "Incompatible File System", e)
        }
        var cluster = clusterSize
        if cluster < 0x200 {
            cluster = 0
            e.log("Using default cluster size")
        } else {
            e.log("Using cluster size: \(cluster) bytes")
        }
        // FCC_ALIGNMENT_VIOLATION: FormatEx aligns FAT, FAT32 and exFAT to the partition, so only UDF is checked
        if fs == .udf && cluster != 0 && offset % UInt64(cluster) != 0 && offset % UInt64(min(cluster, 4096)) != 0 {
            e.log("Partition start offset is not aligned to the cluster size")
            throw RufusFailure(RufusError.rufus(FSErr.offsetAlignmentViolation), "alignment")
        }
        let progress = FormatExProgress(e: e, fs: fs)
        e.log("\(flags.contains(.quick) ? "Quick" : "Slow") format was selected")

        // ErrorStatus, once a FormatExCallback() command set it
        var status: RufusFailure?
        var lastError: Error?
        for _ in 0..<DriveWriter.writeRetries {
            if status == nil {
                do {
                    if !flags.contains(.quick) {
                        try zeroVolume(device: device, size: size, e: e, progress: progress)
                    }
                    try e.checkCancel()
                    try create(device: device, offset: offset, size: size, sectorSize: sectorSize, fs: fs, cluster: cluster,
                               label: label, flags: flags, progress: progress)
                    lastError = nil
                    break
                } catch let c as OperationCancelled {
                    throw c
                } catch let f as FormatEx.Failure {
                    status = callbackFailure(f, progress: progress)
                } catch {
                    lastError = error
                }
            }
            if status != nil {
                // The callback returns FALSE from then on: every retry stops at its first callback, and GetLastError()
                // is ERROR_INVALID_PARAMETER
                e.log("\(Localization.windowsErrorString(FSErr.invalidParameter)) - Retrying...")
            } else {
                e.log("\(lastError!) - Retrying...")
            }
            usleep(DriveWriter.writeTimeout)
        }
        if let s = status { throw s }
        if let err = lastError {
            e.log("Error while formatting")
            if let f = err as? RufusFailure { throw f }
            throw RufusFailure(RufusError.rufus(RufusError.genFailure), "\(err)")
        }
        progress.done()
        if flags.contains(.compression) { enableCompression(device: device) }
        e.log("Format completed.")
    }

    /// FormatNativeVds() (format.c:336-576): IVdsVolumeMF3::FormatEx2() makes the volume FormatEx() makes, with no
    /// retries, and any failure is "Could not format drive" and ERROR_GEN_FAILURE
    private func formatVDS(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                           clusterSize: UInt32, label: String, flags: FormatFlags) throws {
        // format.c:518-519: usFsVersion = ReadSetting32(SETTING_USE_UDF_VERSION) for UDF.
        // MacRufus deviation: the UDF writer makes the revision FormatEx() makes by default (2.01) and no other,
        // so another revision is not honoured; the log says so.
        if fs == .udf && udfVersion != 0 && udfVersion != 0x0201 {
            e.log(String(format: "Notice: UDF revision %x.%02x is not available in MacRufus, using revision 2.01",
                         (udfVersion >> 8) & 0xff, udfVersion & 0xff))
        }
        var cluster = clusterSize
        if cluster < 0x200 {
            cluster = 0
            e.log("Using default cluster size")
        } else {
            e.log("Using cluster size: \(cluster) bytes")
        }
        e.log("\(flags.contains(.quick) ? "Quick" : "Slow") format was selected")
        if flags.contains(.compression) { e.log("NTFS compression is enabled") }
        let progress = FormatExProgress(e: e, fs: fs, vds: true)
        do {
            if !flags.contains(.quick) { try zeroVolume(device: device, size: size, e: e, progress: progress) }
            try e.checkCancel()
            try create(device: device, offset: offset, size: size, sectorSize: sectorSize, fs: fs, cluster: cluster,
                       label: label, flags: flags, progress: progress)
            if flags.contains(.compression) { enableCompression(device: device, log: false) }
        } catch let c as OperationCancelled {
            throw c
        } catch {
            e.log("Could not format drive: \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.genFailure), "\(error)")
        }
        progress.done()
        e.log("Format completed.")
    }

    /// EnableVolumeCompression(): failure is only logged
    private func enableCompression(device: String, log: Bool = true) {
        do {
            let w = try NTFSVolumeWriter(device: device, readOnly: false, e: e)
            do { try w.enableCompression() } catch { try? w.finish(); throw error }
            try w.finish()
            if log { e.log("Enabled NTFS compression") }
        } catch let c as NTFSCompressionError {
            e.log("Could not enable NTFS compression: \(Localization.windowsErrorString(c.code))")
        } catch {
            e.log("Could not enable NTFS compression: \(Localization.windowsErrorString(RufusError.genFailure))")
        }
    }

    /// FormatExCallback(): the log line and ErrorStatus of a command that stops FormatEx().
    private func callbackFailure(_ f: FormatEx.Failure, progress: FormatExProgress) -> RufusFailure {
        switch f {
        case .clusterSizeTooSmall, .clusterSizeTooBig:
            e.log("Unsupported cluster size")
            return RufusFailure(RufusError.app(RufusError.invalidClusterSize), "Unsupported cluster size")
        case .badLabel:
            e.log("Bad label")
            return RufusFailure(RufusError.rufus(RufusError.labelTooLong), "Bad label")
        case .volumeTooSmall:
            e.log("Volume is too small")
            return RufusFailure(RufusError.app(RufusError.invalidVolumeSize), "Volume is too small")
        case .notDone:
            progress.done()
            e.log("Error while formatting")
            return RufusFailure(RufusError.rufus(RufusError.genFailure), "Error while formatting")
        }
    }

    private func create(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType, cluster: UInt32,
                        label: String, flags: FormatFlags, progress: FormatExProgress) throws {
        let ss = UInt32(sectorSize)
        switch fs {
        case .fat16, .fat32, .exfat:
            try FormatExWriter(e: e, progress: progress).format(device: device, offset: offset, size: size,
                                                                sectorSize: sectorSize, fs: fs, clusterSize: cluster,
                                                                label: label)
        case .udf where ss == 512 || ss == 4096:
            // Over 2^32 blocks (2 TB of 512-byte sectors) FormatExUDF.layout() refuses the drive as FCC_CLUSTER_SIZE_TOO_SMALL: the UDF block
            // is the sector, and newfs_udf cannot make 512-byte blocks there either
            try UDFFormatter(e: e).format(device: device, size: size, sectorSize: ss, label: label)
            progress.structureSteps(upTo: progress.steps - 1)
        case .udf:
            // MacRufus deviation: FormatEx' UDF layout is known for 512 and 4096-byte sectors only; other drives get
            // newfs_udf (UDF 2.01, block size = sector size) with Windows' Primary Volume Identifier
            progress.structureStep()
            var args = ["-r", "2.01", "-b", "\(ss)", "-m", "blk", "-t", "ow", "--wipefs", "yes"]
            if !label.isEmpty { args += ["-v", label] }
            try runTool("/sbin/newfs_udf", args + [device], progress: progress)
            do { try UDFVolume.setPrimaryVolumeIdentifier(device: device) } catch { e.log("Could not set the UDF volume identifier: \(error)") }
        case .ntfs:
            try NTFSFormatter(e: e, enableFileIndexing: enableFileIndexing, fixedMedia: fixedMedia).format(device: device, offset: offset, size: size, sectorSize: sectorSize,
                                           clusterSize: cluster, label: label, quick: flags.contains(.quick),
                                           progress: progress)
        case .refs:
            // FormatEx2() picks 4 KB unless the volume needs 64 KB (rufus.c:571-577 offers 64 KB only from 16 TB)
            let cb = cluster != 0 ? Int(cluster) : (size >= 16 << 40 ? 65536 : 4096)
            var o = FormatExReFS.Options(partitionBytes: size, sectorBytes: Int(sectorSize), clusterBytes: cb, label: label,
                                         time: FormatExReFS.filetime(Date()))
            // format.c:1863-1866 sets the root's attribute after the remount: written here with the volume
            o.notContentIndexed = !enableFileIndexing
            let v = try FormatExReFS.make(o)
            progress.structureStep()
            let dev = try RawDevice(device, write: true)
            defer { dev.close() }
            for w in v.writes {
                try e.checkCancel()
                try dev.writeOnce(Data(w.bytes), at: w.offset)
            }
            dev.sync()
            progress.structureSteps(upTo: progress.steps - 1)
        default:
            throw FSErr.fail(RufusError.app(RufusError.incompatibleFS), "Incompatible File System", e)
        }
    }

    private func runTool(_ tool: String, _ args: [String], progress: FormatExProgress) throws {
        do {
            let out = try Shell.run(tool, args)
            // FCC_OUTPUT
            for l in out.split(whereSeparator: \.isNewline) where !l.trimmingCharacters(in: .whitespaces).isEmpty { e.log(String(l)) }
        } catch {
            e.log("\(error)")
            throw RufusFailure(RufusError.rufus(RufusError.genFailure), "\((tool as NSString).lastPathComponent) failed")
        }
        progress.structureSteps(upTo: progress.steps - 1)
    }
}
