import Foundation
import RufusCore

/// FP_NO_PROGRESS (format.h 0x00080000): used by wue.c for the WinToGo/ESP format. Not in Components.swift.
extension FormatFlags {
    static let noProgress = FormatFlags(rawValue: 1 << 6)
}

/// Windows error codes FormatPartition() uses that ErrorCodes.swift does not list.
enum FSErr {
    static let invalidParameter: UInt32 = 87
    static let offsetAlignmentViolation: UInt32 = 327
    static func fail(_ status: UInt32, _ log: String, _ e: RufusEmitter?) -> RufusFailure {
        e?.log(log)
        return RufusFailure(status, log)
    }
}

/// Port of format.c FormatPartition(): dispatches to FormatLargeFAT32(), FormatExtFs() or the "native"
/// formatter (FormatEx on Windows; here FormatExWriter, NTFSFormatter and UDFFormatter), with the same progress
/// messages (FormatExCallback semantics).
struct FileSystemFormatter {
    let e: RufusEmitter
    /// SelectedDrive.DiskSize (the whole drive)
    let diskSize: UInt64
    /// force_large_fat32 (Alt-L)
    var forceLargeFAT32 = false
    /// enable_file_indexing (Alt-Q)
    var enableFileIndexing = false
    /// use_vds (Alt-V): FormatNativeVds() instead of FormatNative()
    var useVDS = false
    /// ReadSetting32(SETTING_USE_UDF_VERSION), FormatNativeVds()'s usFsVersion for UDF
    var udfVersion = 0
    /// SelectedDrive.MediaType == FixedMedia, FormatEx()'s media type
    var fixedMedia = false
    /// WritePBR() for FormatLargeFAT32() unless FP_NO_BOOT ("Must do it here, as have issues when trying to
    /// write the PBR after a remount"). Wired to BootComponent.writePBR by the caller; nil skips it.
    var writePBR: ((_ partitionDevice: String) throws -> Void)?

    /// FormatPartition(DriveIndex, PartitionOffset, UnitAllocationSize, FSType, Label, Flags)
    func format(partitionDevice: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                clusterSize: UInt32, label: String, flags: FormatFlags) throws {
        try TargetIdentity.verify(partitionDevice)
        if clusterSize != 0 && (clusterSize & (clusterSize - 1)) != 0 {
            throw RufusFailure(RufusError.rufus(FSErr.invalidParameter), "cluster size \(clusterSize)")
        }
        if RufusFormat.usesLargeFAT32(fs: fs, diskSize: diskSize, forceLargeFAT32: forceLargeFAT32,
                                      flagLargeFAT32: flags.contains(.largeFAT32)) {
            try LargeFAT32Formatter(e: e, writePBR: writePBR).format(
                device: partitionDevice, offset: offset, size: size, sectorSize: sectorSize,
                clusterSize: clusterSize, label: label, flags: flags)
        } else if fs.isExt {
            try ExtFormatter(e: e).format(device: partitionDevice, offset: offset, size: size, sectorSize: sectorSize,
                                          fs: fs, clusterSize: clusterSize, label: label, flags: flags)
        } else {
            try NativeFormatter(e: e, diskSize: diskSize, enableFileIndexing: enableFileIndexing, useVDS: useVDS,
                            udfVersion: udfVersion, fixedMedia: fixedMedia).format(
                device: partitionDevice, offset: offset, size: size, sectorSize: sectorSize, fs: fs,
                clusterSize: clusterSize, label: label, flags: flags)
        }
        // Let DiskArbitration see the new file system (it caches the previous one for an unchanged partition node)
        if getuid() == 0 && !DiskProbe.reprobe(partitionDevice) {
            e.log("Note: DiskArbitration did not re-probe \(partitionDevice)")
        }
    }
}

/// The FormatExCallback() state machine: FCC_PROGRESS (slow format percent), FCC_STRUCTURE_PROGRESS (quick format
/// steps, nb_steps[fs]) and FCC_DONE.
final class FormatExProgress {
    let e: RufusEmitter
    let steps: Int
    let vds: Bool
    private(set) var task = 0
    private var percent: Double = 0

    init(e: RufusEmitter, fs: FileSystemType, vds: Bool = false) {
        self.e = e
        self.vds = vds
        // FormatNativeVds(): "Progress report on quick format is useless, so we'll just pretend we have 2 tasks"
        steps = vds ? 2 : rufusNbSteps[fs.rawValue]
    }

    /// FCC_PROGRESS
    func formatPercent(_ p: Int) {
        e.info("MSG_217", ["\(p)%"])
        e.progress(.format, Double(p))
    }

    /// FCC_STRUCTURE_PROGRESS
    func structureStep() {
        guard task < steps - 1 else { return }
        if task == 0 && !vds { e.log("Creating file system...") }
        task += 1
        e.info("MSG_218", ["\(task)", "\(steps)"])
        percent += 100.0 / Double(steps)
        e.progress(.createFS, percent)
    }

    /// Advance the structure steps up to `n` (for formatters that report coarser stages).
    func structureSteps(upTo n: Int) { while task < min(n, steps - 1) { structureStep() } }

    /// FCC_DONE
    func done() {
        e.info("MSG_218", ["\(steps)", "\(steps)"])
        e.progress(.createFS, 100)
    }
}

/// Slow ("full") format: Windows writes zeros over the whole volume before creating the file system and reports
/// FCC_PROGRESS percentages.
func zeroVolume(device: String, size: UInt64, e: RufusEmitter, progress: FormatExProgress) throws {
    let dev = try RawDevice(device, write: true)
    let total = min(size, dev.size)
    let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(8 * MB), alignment: 16384)
    defer { chunk.deallocate() }
    memset(chunk.baseAddress!, 0, chunk.count)
    var off: UInt64 = 0, last = -1
    while off < total {
        try e.checkCancel()
        let n = Int(min(UInt64(chunk.count), total - off))
        try dev.writeOnce(UnsafeRawBufferPointer(rebasing: chunk[0..<n]), at: off)
        off += UInt64(n)
        let p = Int(off * 100 / total)
        if p != last { progress.formatPercent(p); last = p }
    }
    dev.sync()
}
