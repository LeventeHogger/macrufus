import Foundation
import RufusCore

/// Drive-level steps of FormatThread(): ClearMBRGPT(), InitializeDisk(), CreatePartition() and the
/// "Waiting for logical drive to reappear" step, on a macOS raw disk.
struct DiskPrep {
    let disk: String          // diskN
    let e: RufusEmitter

    /// format.c ClearMBRGPT(): zero 8 MB at the start and 1 MB at the end of the drive.
    /// `checkCancel: false` when the operation is already ending (the bad blocks failure path).
    func clearMBRGPT(_ dev: RawDevice, checkCancel: Bool = true) throws {
        e.infoDebug("MSG_224")
        let top = Int(RufusPartitionPlan.maxSectorsToClear * dev.sectorSize)
        let zero = UnsafeMutableRawBufferPointer.allocate(byteCount: top, alignment: 16384)
        defer { zero.deallocate() }
        memset(zero.baseAddress!, 0, top)
        do { try dev.write(UnsafeRawBufferPointer(zero), at: 0) } catch {
            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
        }
        e.log("Zeroed \(e.size(UInt64(top))) at the top of the drive")
        if checkCancel { try e.checkCancel() }
        let end = Int(RufusPartitionPlan.maxSectorsToClear / 8 * dev.sectorSize)
        do {
            try dev.write(UnsafeRawBufferPointer(rebasing: zero[0..<end]), at: dev.size - UInt64(end))
            e.log("Zeroed \(e.size(UInt64(end))) at the end of the drive")
        } catch {
            e.log("WARNING: Could not to clear the backup GPT area: \(error)")
        }
        dev.sync()
    }

    /// drive.c InitializeDisk(): IOCTL_DISK_CREATE_DISK(RAW): the table is already zeroed by ClearMBRGPT.
    func initializeDisk() {
        e.log("Initializing disk...")
    }

    /// drive.c CreatePartition(): zero each partition's first 8 MB, write UEFI:NTFS, write the tables.
    func createPartition(_ dev: RawDevice, plan: RufusPartitionPlan, uefiNTFSImage: Data?, mbrUEFIMarker: Bool) throws {
        let names = ["MBR", "GPT", "SFD"]
        e.infoDebug("MSG_238", [names[Int(plan.style.rawValue)]])
        guard plan.style != .sfd else { return }
        let clear = Int(RufusPartitionPlan.maxSectorsToClear * dev.sectorSize)
        let zero = UnsafeMutableRawBufferPointer.allocate(byteCount: clear, alignment: 16384)
        defer { zero.deallocate() }
        memset(zero.baseAddress!, 0, clear)
        for p in plan.partitions {
            e.log(plan.logLine(p))
            let n = Int(min(UInt64(clear), p.size))
            do { try dev.write(UnsafeRawBufferPointer(rebasing: zero[0..<n]), at: p.offset) } catch {
                e.log("Could not zero \(p.name): \(error)")
            }
        }
        if let idx = plan.uefiNTFSIndex {
            guard let img = uefiNTFSImage else {
                e.log("Could not access embedded 'uefi-ntfs.img'")
                throw RufusFailure(RufusError.rufus(RufusError.partitionFailure), "uefi-ntfs.img")
            }
            e.log("Writing UEFI:NTFS data...")
            var padded = img
            if padded.count % Int(dev.sectorSize) != 0 {
                padded.append(Data(count: Int(dev.sectorSize) - padded.count % Int(dev.sectorSize)))
            }
            do { try dev.write(padded, at: plan.partitions[idx].offset) } catch {
                e.log("  Write error: \(error)")
                throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
            }
        }
        do {
            switch plan.style {
            case .mbr:
                // (DWORD)GetTickCount64(): milliseconds since the system started, sleep included
                let sig = mbrUEFIMarker ? RufusPartitionPlan.mbrUEFIMarker
                                        : UInt32(truncatingIfNeeded: clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
                try dev.write(plan.mbrSector(signature: sig), at: 0)
            case .gpt:
                let (pri, bak) = plan.gptAreas(diskGUID: UUID(), partGUIDs: plan.partitions.map { _ in UUID() })
                try dev.write(pri, at: 0)
                try dev.write(bak, at: dev.size - UInt64(bak.count))
            case .sfd:
                break
            }
        } catch {
            e.log("Could not set drive layout: \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.partitionFailure), "\(error)")
        }
        dev.sync()
    }

    /// WaitForLogical(): wait until macOS has re-read the table and published the partition nodes
    /// (the raw device must be closed first). `count` 0: a super floppy disk, formatted through the whole disk node.
    func waitForPartitions(_ count: Int) throws {
        e.log("Waiting for logical drive to reappear...")
        for i in 0..<120 {
            try TargetIdentity.verify("/dev/" + disk)
            if count == 0 && FileManager.default.fileExists(atPath: "/dev/r\(disk)") { return }
            if count > 0, let p = try? Shell.plist("/usr/sbin/diskutil", ["list", "-plist", disk]),
               let all = p["AllDisksAndPartitions"] as? [[String: Any]],
               let d = all.first(where: { ($0["DeviceIdentifier"] as? String) == disk }),
               ((d["Partitions"] as? [Any])?.count ?? 0) >= count,
               (1...count).allSatisfy({ FileManager.default.fileExists(atPath: "/dev/r\(disk)s\($0)") }) {
                return
            }
            if i == 10 {
                // Nudge DiskArbitration into re-reading the table
                _ = try? Shell.run("/usr/sbin/diskutil", ["unmountDisk", "force", disk], allowFailure: true)
            }
            try e.checkCancel()
            usleep(250_000)
        }
        e.log("Logical drive was not found - aborting")
        throw RufusFailure(RufusError.rufus(1460), "timeout")   // ERROR_TIMEOUT
    }
}
