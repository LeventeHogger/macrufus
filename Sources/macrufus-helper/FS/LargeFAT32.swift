import Foundation
import RufusCore

/// Port of format_fat32.c FormatLargeFAT32() (Tom Thornhill's fat32format as adapted by Rufus), writing through
/// the partition's raw device node.
struct LargeFAT32Formatter {
    let e: RufusEmitter
    var writePBR: ((String) throws -> Void)?

    func format(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, clusterSize: UInt32, label: String,
                flags: FormatFlags) throws {
        let progress = !flags.contains(.noProgress)
        if progress { e.infoDebug("MSG_222", ["Large FAT32"]) }
        let volumeID = fatVolumeID()

        let dev: RawDevice
        do { dev = try RawDevice(device, write: true) } catch {
            throw FSErr.fail(RufusError.rufus(RufusError.invalidHandle), "Invalid logical volume handle", e)
        }
        let bps = max(dev.sectorSize, 512)
        // IOCTL_DISK_GET_PARTITION_INFO: the partition length is the node's size
        let length = size != 0 ? min(size, dev.size) : dev.size
        let g: LargeFAT32Geometry
        do {
            g = try LargeFAT32Geometry.compute(partitionOffset: offset, partitionLength: length, bytesPerSector: UInt32(bps),
                                               clusterSize: clusterSize)
        } catch let f as LargeFAT32Geometry.Failure {
            let status: UInt32
            switch f {
            case .tooSmall: status = RufusError.app(RufusError.invalidClusterSize)
            case .tooBig, .fatTooSmall: status = RufusError.app(RufusError.invalidVolumeSize)
            case .tooManyClusters, .tooFewClusters: status = RufusError.rufus(RufusError.invalidClusterSize)
            }
            throw FSErr.fail(status, f.description, e)
        }

        e.log("Size : \(SizeUnits.english.format(length)) \(g.totalSectors) sectors")   // format_fat32.c:404, copy_to_log
        e.log("Cluster size \(g.sectorsPerCluster * g.bytesPerSector) bytes, \(g.bytesPerSector) bytes per sector")
        e.log("Volume ID is \(String(volumeID >> 16, radix: 16)):\(String(volumeID & 0xFFFF, radix: 16))")
        e.log("\(g.reservedSectors) Reserved sectors, \(g.fatSize) sectors per FAT, \(g.numFATs) FATs")
        e.log("\(g.clusterCount) Total clusters")
        e.log("\(g.freeCount) Free clusters")

        // First zero out ReservedSect + FatSize * NumFats + SectorsPerCluster
        let systemArea = UInt64(g.reservedSectors) + UInt64(g.numFATs) * UInt64(g.fatSize) + UInt64(g.sectorsPerCluster)
        e.log("Clearing out \(systemArea) sectors for reserved sectors, FATs and root cluster...")
        // Rufus zeroes whole bursts of 128 sectors while i < SystemAreaSize + BurstSize - 1 (format_fat32.c:427),
        // which is one burst more than the area needs. Larger writes here, the same sectors and totals.
        let burst: UInt64 = 128
        let big = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(8 * MB), alignment: 16384)
        defer { big.deallocate() }
        memset(big.baseAddress!, 0, big.count)
        let end = (systemArea + burst - 1 + burst - 1) / burst * burst
        var i: UInt64 = 0
        while i < end {
            if progress { e.progressInfo(.format, "MSG_217", i, systemArea + burst) }
            try e.checkCancel()
            let n = min(UInt64(big.count) / bps, end - i)
            do { try dev.writeSectors(UnsafeRawBufferPointer(rebasing: big[0..<Int(n * bps)]), at: i * bps, sectorSize: bps) } catch {
                throw FSErr.fail(RufusError.rufus(RufusError.writeFault), "Error clearing reserved sectors", e)
            }
            i += n
        }
        if progress { e.progressInfo(.format, "MSG_217", systemArea + burst, systemArea + burst, force: true) }

        e.log("Initializing reserved sectors and FATs...")
        let boot = Data(g.bootSector(volumeID: volumeID)), info = Data(g.fsInfoSector())
        for start in [UInt64(0), UInt64(g.backupBootSector)] {
            try dev.writeSectors(boot, at: start * bps, sectorSize: bps)
            try dev.writeSectors(info, at: (start + 1) * bps, sectorSize: bps)
        }
        let fat0 = Data(g.firstFATSector())
        for n in 0..<UInt64(g.numFATs) {
            let s = UInt64(g.reservedSectors) + n * UInt64(g.fatSize)
            e.log("FAT #\(n) sector at address: \(s)")
            try dev.writeSectors(fat0, at: s * bps, sectorSize: bps)
        }
        dev.sync()

        if !flags.contains(.noBoot), let w = writePBR {
            if progress { e.infoDebug("MSG_229") }
            do { try w(device) } catch {
                // Non fatal error, but the drive probably won't boot
                e.log("Could not write partition boot record - drive may not boot...")
            }
        }

        // SetVolumeLabel(): a volume label entry in the root directory (cluster 2)
        if progress {
            e.info("MSG_221", ["@MSG_307"])
            e.log("Setting label...")
        }
        if !label.isEmpty {
            do {
                var sector = try dev.read(at: g.rootDirSector * bps, count: Int(bps))
                sector.replaceSubrange(0..<32, with: fatVolumeLabelEntry(label))
                try dev.writeOnce(sector, at: g.rootDirSector * bps)
                dev.sync()
            } catch {
                e.log("Could not set label: \(error)")
            }
        }
        e.log("Format completed.")
    }
}
