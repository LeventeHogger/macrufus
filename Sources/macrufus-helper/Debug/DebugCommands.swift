#if DEBUG
import Foundation
import RufusCore

/// Developer entry points of the helper. Compiled into debug builds only; release builds accept nothing but
/// `macrufus-helper --pipe` and `macrufus-helper <job.json>`. See docs/TESTING.md.
///
/// Every command runs as the invoking user, never as root, so it can only open devices that user owns: disk
/// images they attached with `diskutil image attach --noMount`. Real disks stay out of reach.
enum DebugCommands {
    static let usage = """
    macrufus-helper debug commands (debug builds only, run as a normal user on attached sparse images):

    Images
      --scan <image> [--no-joliet] [--no-rockridge] [--ignore-boot-marker]
            ImageScanThread on an image; prints the ImgReport as JSON
      --makejob <image> <job.json> [--fs fat32|exfat|ntfs] [--target bios|uefi] [--gpt] [--persistence BYTES]
                [--validate] [--timestamps] [--unattend FILE --flags N] [--zip FILE] [--usb-label L] [--wtg INDEX]
            Scans the image and writes an image-mode FormatJob for the production entry or --fullflow

    FormatThread
      --fullflow <jobdir> <diskN> <job.json>
            The production FormatThread; BootCheck downloads first into job.downloadDir (answering "yes")
      --bootflow <jobdir> <diskN> <spec.json> [<directory>]
            FormatThread with a hand-written job (see FlowDebug.Spec); the optional directory stands in for the
            ISO contents and is copied as is
      --bootcheck <spec.json>
            BootCheck downloads against the real server, without a target

    File systems
      --fsformat <jobdir> <diskN> <mbr|gpt> <fs> <clusterSize> <label> <quick 0|1> [largeFAT32 0|1] [extra] [dir]
            ClearMBRGPT + CreatePartition + FormatPartition, label read back; with [dir], the ISO copy sequence
      --fsformatnode <jobdir> </dev/rdiskN> <fs> <clusterSize> <label> <hiddenSectors> [largeFAT32 0|1]
            FormatPartition on a whole node (MACRUFUS_DEBUG_SECTOR_SIZE=4096: a 4K-native drive)
      --fswrite <jobdir> </dev/rdiskNsM> <fs> <totalMB> <fileCount> [seed]
      --fsverify <jobdir> </dev/rdiskNsM> <fs> <totalMB> <fileCount> [seed] [mountPoint]
            Write / verify a deterministic tree through the file system's VolumeWriter
      --fsreplay <jobdir> </dev/rdiskNsM> <fs> <tracedir>
            Replay a MACRUFUS_DEBUG_VOLTRACE trace through the file system's VolumeWriter
      --fscopytree <jobdir> </dev/rdiskNsM> <fs> <directory>
      --fscat <jobdir> </dev/rdiskNsM> <fs> <path>
      --ntfsreadlink <jobdir> </dev/rdiskNsM> <path>...
      --ntfsfixup <jobdir> </dev/rdiskNsM>
            CheckDisk() equivalent
      --ntfscompact <jobdir> </dev/rdiskNsM> <+|path>...
            "+" is EnableVolumeCompression(), a path is compact /u on that file
      --mkntfs <jobdir> </dev/rdiskNsM> <partition offset>
            NTFSFormatter's mkntfs fallback (NTFS 3.1) on any sector size
      --wimcompare <wim> <index> </dev/rdiskNsM> [path...]
            Compares an applied (Windows To Go) volume with its WIM image: security descriptors, attributes,
            DOS names, reparse tags, named streams (metadata only)

    ReFS
      --refscheck <image or node> [offset]
      --refsdump <image or node> [offset]
            Read a ReFS volume back: every checksum, table and allocator checked, or every table's rows printed;
            the offset defaults to the first ReFS partition (GPT or MBR), else 0
      --refsformat <image file> <offset> <bytes> <clusterSize> <label> [sectorSize] [1: root not content indexed]
            FormatExReFS into a regular file at a byte offset

    Drive
      --partition <jobdir> <diskN> <mbr|gpt> <fs> <extra> <persistenceMB>
      --dd <jobdir> </dev/rdiskN> <image|zero|fastzero>
      --badblocks <jobdir> </dev/rdiskN> <passIndex>
      --saveimage <jobdir> <diskN> <vhd|vhdx|ffu|iso> <output>

    <fs> is the FileSystemType raw value (0 FAT16, 1 FAT32, 2 NTFS, 3 UDF, 4 exFAT, 6 ext2, 7 ext3, 8 ext4);
    <extra> is the RufusPartitionPlan.Extra raw value.
    """

    /// Runs a debug command if `args` names one. Returns false for the production invocation.
    static func run(_ args: [String]) -> Bool {
        guard args.count >= 2, args[1].hasPrefix("--") else { return false }
        if args[1] == "--help" { print(usage); return true }
        guard getuid() != 0 else {
            FileHandle.standardError.write(Data("debug commands refuse to run as root\n".utf8))
            exit(2)
        }
        if ImageDebug.run(args) || WimDebug.run(args) || FlowDebug.run(args) || FSDebug.run(args) || DriveDebug.run(args) || ReFSDebug.run(args) { return true }
        FileHandle.standardError.write(Data("unknown command or wrong arguments: \(args.dropFirst().joined(separator: " "))\n\n\(usage)\n".utf8))
        exit(2)
    }
}

/// Raw drive operations: partitioning, DD/zeroing, bad blocks, Save to VHD/VHDX/ISO.
enum DriveDebug {
    static func run(_ args: [String]) -> Bool {
        switch args[1] {
        case "--badblocks" where args.count == 5: badBlocks(args)
        case "--saveimage" where args.count == 6: saveImage(args)
        case "--dd" where args.count == 5: dd(args)
        case "--partition" where args.count == 8: partition(args)
        default: return false
        }
        return true
    }

    static func badBlocks(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        var job = FormatJob(device: DeviceIdentity(bsdName: "", size: 0, mediaName: ""))
        job.badBlocksLogDir = args[2]
        do {
            let dev = try RawDevice(args[3], write: true)
            try BadBlocks.check(dev: dev, passIndex: Int(args[4])!, job: job, e: e, clearMBRGPT: {})
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    static func saveImage(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        var job = FormatJob(device: DeviceIdentity(bsdName: args[3], size: 0, mediaName: ""))
        job.saveImagePath = args[5]
        job.saveImageType = SaveImageType(rawValue: args[4])
        job.ownerUID = getuid(); job.ownerGID = getgid()
        do { try DriveImageSaver(job: job, e: e, disk: args[3]).run(); e.done(0) }
        catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    static func dd(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        var job = FormatJob(device: DeviceIdentity(bsdName: "", size: 0, mediaName: ""))
        do {
            let dev = try RawDevice(args[3], write: true)
            if args[4] == "zero" || args[4] == "fastzero" {
                job.fastZeroing = args[4] == "fastzero"
                try DriveWriter(dev: dev, job: job, e: e).zeroDrive()
            } else {
                job.imagePath = args[4]
                var r = ImgReport()
                r.compressionType = Bled.compressionType(forPath: args[4])
                job.imgReport = r
                try DriveWriter(dev: dev, job: job, e: e).writeImage()
            }
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    static func partition(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        let prep = DiskPrep(disk: args[3], e: e)
        do {
            let uefi = try? Data(contentsOf: Paths.resource("uefi-ntfs.img"))
            let plan: RufusPartitionPlan
            do {
                // The device is closed again before waiting for the partition nodes
                let dev = try RawDevice("/dev/r\(args[3])", write: true)
                try prep.clearMBRGPT(dev)
                prep.initializeDisk()
                plan = try RufusPartitionPlan.compute(style: args[4] == "gpt" ? .gpt : .mbr,
                    fileSystem: FileSystemType(rawValue: Int(args[5])!)!, bootable: true,
                    extra: .init(rawValue: UInt8(args[6])!), diskSize: dev.size, sectorSize: dev.sectorSize,
                    clusterSize: 0, oldBIOSFixes: false, writeAsESP: false,
                    persistenceSize: UInt64(args[7])! * MB, uefiNTFSSize: UInt64(uefi?.count ?? 0))
                try prep.createPartition(dev, plan: plan, uefiNTFSImage: uefi, mbrUEFIMarker: false)
            }
            try prep.waitForPartitions(plan.partitions.count)
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }
}
#endif
