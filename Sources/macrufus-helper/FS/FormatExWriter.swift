import Foundation
import RufusCore

/// FormatEx("FAT"/"FAT32"/"exFAT"): writes the structures FormatEx.swift builds, on the sectors Windows writes,
/// with its FCC_STRUCTURE_PROGRESS steps (4 for FAT, 9 for exFAT). Layout refusals throw FormatEx.Failure before
/// anything is written, like the FormatExCallback() commands Windows sends first.
struct FormatExWriter {
    let e: RufusEmitter
    let progress: FormatExProgress

    func format(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                clusterSize: UInt32, label: String, date: Date = Date()) throws {
        if fs == .exfat {
            try formatExFAT(device: device, offset: offset, size: size, sectorSize: sectorSize, clusterSize: clusterSize,
                            label: label, date: date)
        } else {
            try formatFAT(device: device, offset: offset, size: size, sectorSize: sectorSize, fs: fs,
                          clusterSize: clusterSize, label: label, date: date)
        }
    }

    private func formatFAT(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                           clusterSize: UInt32, label: String, date: Date) throws {
        let l = try FormatEx.fatLayout(fs: fs, partitionSize: size, sectorSize: UInt32(sectorSize), clusterSize: clusterSize)
        progress.structureStep()
        guard FormatEx.validLabel(label, fs: fs) else { throw FormatEx.Failure.badLabel }
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        let bps = UInt64(l.bytesPerSector)
        let serial = FormatEx.volumeSerial(fileTime: FormatEx.fileTime(date))
        let hidden = UInt32(truncatingIfNeeded: offset / bps)

        // Everything before the data area is rewritten: reserved sectors, both FATs, the FAT12/16 root directory
        try dev.zero(at: 0, count: UInt64(l.dataStart) * bps)
        progress.structureStep()
        let fat = Data(FormatEx.fatFirstSector(l, labelWritten: !label.isEmpty))
        for n in 0..<UInt64(2) { try dev.writeOnce(fat, at: (UInt64(l.reservedSectors) + n * UInt64(l.fatSectors)) * bps) }
        progress.structureStep()
        // The label lives in the root directory only (cluster 2 on FAT32, which is cleared as a whole)
        let root = l.fatBits == 32 ? UInt64(l.dataStart) * bps : UInt64(l.reservedSectors + 2 * l.fatSectors) * bps
        var rootData = Data(count: l.fatBits == 32 ? Int(l.clusterBytes) : Int(bps))
        if !label.isEmpty { rootData.replaceSubrange(0..<32, with: fatVolumeLabelEntry(label, date: date)) }
        try dev.writeOnce(rootData, at: root)
        let boot = Data(FormatEx.fatBootSector(l, hiddenSectors: hidden, serial: serial))
        if l.fatBits == 32 {
            let empty = Data(FormatEx.fat32EmptyBootSector(sectorSize: l.bytesPerSector))
            // Writing the label on the mounted volume updates the primary FSInfo; the backup keeps "unknown"
            let info = Data(FormatEx.fat32FSInfo(sectorSize: l.bytesPerSector,
                                                 freeCount: label.isEmpty ? 0xFFFF_FFFF : l.clusterCount - 1,
                                                 nextFree: label.isEmpty ? 2 : 3))
            try dev.writeOnce(Data(FormatEx.fat32FSInfo(sectorSize: l.bytesPerSector)), at: 7 * bps)
            try dev.writeOnce(empty, at: 8 * bps)
            try dev.writeOnce(boot, at: 6 * bps)
            try dev.writeOnce(Data(FormatEx.fat32BootCodeSector(sectorSize: l.bytesPerSector)), at: 12 * bps)
            try dev.writeOnce(info, at: 1 * bps)
            try dev.writeOnce(empty, at: 2 * bps)
        }
        try dev.writeOnce(boot, at: 0)
        dev.sync()
        progress.structureSteps(upTo: progress.steps - 1)
    }

    private func formatExFAT(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, clusterSize: UInt32,
                             label: String, date: Date) throws {
        let l = try FormatEx.exfatLayout(partitionSize: size, sectorSize: UInt32(sectorSize), clusterSize: clusterSize)
        progress.structureStep()
        guard FormatEx.validLabel(label, fs: .exfat) else { throw FormatEx.Failure.badLabel }
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        let bps = UInt64(l.bytesPerSector)
        let serial = FormatEx.volumeSerial(fileTime: FormatEx.fileTime(date))

        // Sector 32 KB (where an ISO 9660/UDF volume descriptor would start) is cleared
        try dev.writeOnce(Data(count: Int(bps)), at: 32768 / bps * bps)
        progress.structureStep()
        // The FAT up to the last entry in use; exFAT finds free clusters in the bitmap, so the rest is not written
        try dev.writeOnce(Data(FormatEx.exfatFAT(l)), at: UInt64(l.fatOffset) * bps)
        progress.structureStep()
        try dev.writeOnce(Data(FormatEx.exfatBitmap(l)), at: l.sector(ofCluster: 2) * bps)
        progress.structureStep()
        let upcase = FormatEx.exfatUpcaseTable
        var u = Data(upcase)
        u.append(Data(count: Int((UInt64(upcase.count) + bps - 1) / bps * bps) - upcase.count))
        try dev.writeOnce(u, at: l.sector(ofCluster: l.upcaseCluster) * bps)
        progress.structureStep()
        try dev.writeOnce(Data(FormatEx.exfatRootDirectory(l, label: label)), at: l.sector(ofCluster: l.rootCluster) * bps)
        progress.structureStep()
        // Main and backup boot regions; the OEM parameters sector (9) is not written but is in the checksum
        for base in [UInt64(12), 0] {
            let oem = [UInt8](try dev.read(at: (base + 9) * bps, count: Int(bps)))
            let region = FormatEx.exfatBootRegion(l, partitionOffsetSectors: offset / bps, serial: serial, oemParameters: oem)
            try dev.writeOnce(Data(region[0..<Int(9 * bps)]), at: base * bps)
            try dev.writeOnce(Data(region[Int(10 * bps)..<Int(12 * bps)]), at: (base + 10) * bps)
            progress.structureStep()
        }
        dev.sync()
        progress.structureSteps(upTo: progress.steps - 1)
    }
}
