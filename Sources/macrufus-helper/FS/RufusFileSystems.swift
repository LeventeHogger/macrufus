import Foundation
import RufusCore

/// The FileSystemComponent: FormatPartition(), volume access, GetVolumeInformation() and the
/// NTFS fixup.
struct RufusFileSystems: FileSystemComponent {
    /// For FormatLargeFAT32()'s own WritePBR() call (nil: FormatThread's later WritePBR() is the only one).
    var boot: BootComponent?

    init(boot: BootComponent? = nil) { self.boot = boot }

    func formatter(_ ctx: FormatContext) -> FileSystemFormatter {
        var f = FileSystemFormatter(e: ctx.e, diskSize: ctx.diskSize != 0 ? ctx.diskSize : ctx.job.device.size)
        f.forceLargeFAT32 = ctx.job.forceLargeFAT32
        f.enableFileIndexing = ctx.job.enableFileIndexing
        f.useVDS = ctx.job.useVDS
        f.udfVersion = ctx.job.udfVersion ?? 0
        f.fixedMedia = ctx.job.fixedMedia ?? false
        if let b = boot { f.writePBR = { dev in try b.writePBR(ctx, partitionDevice: dev) } }
        return f
    }

    func formatPartition(_ ctx: FormatContext, device: String, partition: RufusPartitionPlan.Partition,
                         fs: FileSystemType, clusterSize: UInt32, label: String, flags: FormatFlags) throws {
        try formatter(ctx).format(partitionDevice: device, offset: partition.offset, size: partition.size,
                                  sectorSize: ctx.sectorSize, fs: fs, clusterSize: clusterSize, label: label, flags: flags)
    }

    func openVolume(_ ctx: FormatContext, device: String, fs: FileSystemType) throws {
        if ctx.volume != nil { return }
        let w = try VolumeWriters.open(device: device, fs: fs, e: ctx.e)
        ctx.volume = w
        ctx.mountPoint = (w as? MountedVolumeWriter)?.mountPoint
    }

    func closeVolume(_ ctx: FormatContext) throws {
        guard let v = ctx.volume else { return }
        ctx.volume = nil
        ctx.mountPoint = nil
        try v.finish()
    }

    func volumeLabel(_ ctx: FormatContext, device: String, fs: FileSystemType) -> String? {
        VolumeLabels.read(device: device, fs: fs)
    }

    func checkDisk(_ ctx: FormatContext, device: String) throws {
        NTFSFixup(e: ctx.e).run(device: device)
    }
}

/// VolumeWriter factory per file system.
enum VolumeWriters {
    static func open(device: String, fs: FileSystemType, e: RufusEmitter?, readOnly: Bool = false) throws -> VolumeWriter {
        // The libraries (NTFS-3G, e2fsprogs, mount_udf) open the node by name themselves
        try TargetIdentity.verify(device)
        #if DEBUG
        if !readOnly && [.fat16, .fat32, .exfat, .udf, .ntfs].contains(fs) { return TracingVolumeWriter.wrap(DebugClock.apply(try openWriter(device: device, fs: fs, e: e))) }
        #endif
        return try openWriter(device: device, fs: fs, e: e, readOnly: readOnly)
    }

    private static func openWriter(device: String, fs: FileSystemType, e: RufusEmitter?, readOnly: Bool = false) throws -> VolumeWriter {
        switch fs {
        case .fat16, .fat32:
            return try FATVolumeWriter(device: device, readOnly: readOnly, e: e)
        case .exfat:
            return try ExFATVolumeWriter(device: device, readOnly: readOnly, e: e)
        case .udf:
            // MacRufus deviation: a UDF volume the writer cannot take (newfs_udf's layout on drives with sectors of
            // neither 512 nor 4096 bytes, whose root directory is not embedded) is written through macOS' UDF driver
            do { return try UDFVolumeWriter(device: device, readOnly: readOnly, e: e) } catch {
                e?.log("UDF: \(error), writing through the macOS UDF driver")
                return try MountedVolumeWriter(device: device, readOnly: readOnly, udf: true, e: e)
            }
        case .ntfs:
            return try NTFSVolumeWriter(device: device, readOnly: readOnly, e: e)
        case .ext2, .ext3, .ext4:
            return try ExtVolumeWriter(device: device, readOnly: readOnly)
        case .refs:
            return try ReFSVolumeWriter(device: device, readOnly: readOnly, e: e)
        }
    }
}
