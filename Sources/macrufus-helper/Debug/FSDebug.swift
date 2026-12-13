#if DEBUG
import Foundation
import CNTFS3G
import RufusCore

/// File system level commands, on user-attached sparse images:
///   --fsformat <jobdir> <diskN> <mbr|gpt> <fs rawValue> <clusterSize> <label> <quick 0|1> [forceLargeFAT32 0|1] [extra rawValue] [dir] [compress 0|1]
///       ClearMBRGPT + CreatePartition (non-bootable) + FormatPartition of the persistence (if extra has it) and
///       main partitions, label read back; with [dir], FormatThread's ISO sequence through FileSystemComponent
///       follows: openVolume, copy dir, closeVolume, checkDisk (NTFS). [compress] is Alt-N (NTFS compression):
///       FP_COMPRESSION, then compact.exe /u bootmgr* efi/boot/*.efi after the copy.
///   --fswrite <jobdir> </dev/rdiskNsM> <fs rawValue> <totalMB> <fileCount> [seed]
///       Writes a deterministic tree through the file system's VolumeWriter and reports the throughput.
///   --fsverify <jobdir> </dev/rdiskNsM> <fs rawValue> <totalMB> <fileCount> [seed] [mountPoint]
///       Verifies that tree byte for byte through a read-only macOS mount (or the VolumeWriter if not mountable).
///   --fscopytree <jobdir> </dev/rdiskNsM> <fs rawValue> <source dir>   copies a directory through the VolumeWriter
///   --fscat <jobdir> </dev/rdiskNsM> <fs rawValue> <path>   file contents to stdout, through the VolumeWriter
///   --fsreplay <jobdir> </dev/rdiskNsM> <fs rawValue> <tracedir>   replays a MACRUFUS_DEBUG_VOLTRACE trace
///   --ntfsfixup <jobdir> </dev/rdiskNsM>   CheckDisk() equivalent
///   --ntfscompact <jobdir> </dev/rdiskNsM> <+|path>...   "+" enables volume compression, a path is compact /u
///   --mkntfs <jobdir> </dev/rdiskNsM> <partition offset>   NTFSFormatter's mkntfs fallback (NTFS 3.1)
///   --fsformatnode <jobdir> </dev/rdiskN> <fs rawValue> <clusterSize> <label> <hiddenSectors> [largeFAT32 0|1]
///   --ntfsformatex <jobdir> </dev/rdiskN> <partitionBytes> <clusterSize> <label|-> <fileTime> <hiddenSectors> [indexing 0|1]
///       [upgrade 0|1]
///   --udfformatex <jobdir> </dev/rdiskN> <partitionBytes> <label|-> <PVD> <FSD> <root> <LVID> <tzMinutes>
///       FormatEx("NTFS") / FormatEx("UDF") at the start of a whole device with the clock readings (FILETIMEs) of a
///       Windows-made volume, to compare the two byte for byte.
///   --ntfsreadlink <jobdir> </dev/rdiskNsM> <path>...   symlink targets as NTFS-3G reads them
enum FSDebug {
    static func run(_ args: [String]) -> Bool {
        guard args.count >= 2 else { return false }
        // MACRUFUS_DEBUG_FAT_CODEPAGES=852,1250: the short names' code pages (OEM, ANSI), as FormatJob.fatCodePages
        if let s = getenv("MACRUFUS_DEBUG_FAT_CODEPAGES") {
            let cp = String(cString: s).split(separator: ",").compactMap { UInt32($0) }
            if cp.count == 2 { FATNames.CodePages.current = FATNames.CodePages(oem: cp[0], ansi: cp[1]) }
        }
        if ["--fsformat", "--fswrite", "--fsverify", "--fscopytree", "--fscat", "--fsreplay"].contains(args[1]) && args.count > 3 {
            // As at the helper's production start: repair what an earlier, killed run left on the target
            VolumeCleanup.recover(device: args[3], log: RufusEmitter(jobDir: args[2]).log)
        }
        switch args[1] {
        case "--fsformat" where args.count >= 9: format(args)
        case "--fsformatnode" where args.count >= 8:
            // --fsformatnode <jobdir> </dev/rdiskN> <fs> <clusterSize> <label> <hiddenSectors> [largeFAT32 0|1]:
            // FormatPartition() on a whole node, with its sector size (MACRUFUS_DEBUG_SECTOR_SIZE: 4K-native drives)
            let e = RufusEmitter(jobDir: args[2])
            do {
                let dev = try RawDevice(args[3], write: false)
                let ss = dev.sectorSize, size = dev.size
                dev.close()
                let fs = FileSystemType(rawValue: Int(args[4])!)!
                var f = FileSystemFormatter(e: e, diskSize: size)
                f.forceLargeFAT32 = args.count > 8 && args[8] == "1"
                f.useVDS = fs == .refs      // Rufus formats ReFS through VDS only
                f.fixedMedia = getenv("MACRUFUS_DEBUG_FIXED_MEDIA") != nil
                let label = [.fat16, .fat32, .exfat].contains(fs) ? sanitizedFATLabel(args[6], diskSize: size, log: e.log)
                    : sanitizedNTFSLabel(args[6])
                e.log("Formatting \(args[3]): \(size) bytes, \(ss)-byte sectors")
                try f.format(partitionDevice: args[3], offset: UInt64(args[7])! * ss, size: size, sectorSize: ss, fs: fs,
                             clusterSize: UInt32(args[5])!, label: label, flags: [.force, .quick])
                e.log("label read back: '\(VolumeLabels.read(device: args[3], fs: fs) ?? "<nil>")'")
                e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--fswrite" where args.count >= 7: write(args)
        case "--fsverify" where args.count >= 7: verify(args)
        case "--fscopytree" where args.count >= 6: copyTree(args)
        case "--ntfsreadlink" where args.count >= 5:
            // --ntfsreadlink <jobdir> </dev/rdiskNsM> <path>...: symlink targets as NTFS-3G reads them
            // (macOS' NTFS driver shows reparse-point links as plain empty files/directories)
            let e = RufusEmitter(jobDir: args[2])
            do {
                let w = try NTFSVolumeWriter(device: args[3], readOnly: true, e: e)
                for l in args[4...] { e.log("\(l) -> \(w.readLink(l) ?? "<not a link>")") }
                try w.finish(); e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--fscat" where args.count >= 6:
            // --fscat <jobdir> </dev/rdiskNsM> <fs rawValue> <path>: file contents to stdout, via the VolumeWriter
            let e = RufusEmitter(jobDir: args[2])
            do {
                let v = try VolumeWriters.open(device: args[3], fs: FileSystemType(rawValue: Int(args[4])!)!, e: e,
                                               readOnly: true)
                let found = try v.read(args[5]) { FileHandle.standardOutput.write(Data($0)) }
                try v.finish()
                if !found { exit(2) }
            } catch { FileHandle.standardError.write("\(error)\n".data(using: .utf8)!); exit(1) }
        case "--ntfsformatex" where args.count >= 9:
            // --ntfsformatex <jobdir> </dev/rdiskN> <partitionBytes> <clusterSize> <label|-> <fileTime> <hiddenSectors> [indexing 0|1] [upgrade 0|1]
            // FormatEx("NTFS") at the start of a device, with a given size, FILETIME and hidden sectors; [upgrade 0]
            // leaves FormatEx' NTFS 1.2 volume, without the 3.1 upgrade ntfs.sys makes at its first mount
            let e = RufusEmitter(jobDir: args[2])
            do {
                let size = UInt64(args[4])!
                try NTFSFormatter(e: e, enableFileIndexing: args.count > 9 && args[9] == "1",
                                  upgrade: !(args.count > 10 && args[10] == "0")).format(
                    device: args[3], offset: UInt64(args[8])! * 512, size: size, sectorSize: 512, clusterSize: UInt32(args[5])!,
                    label: args[6] == "-" ? "" : args[6], quick: true, progress: FormatExProgress(e: e, fs: .ntfs),
                    fileTime: UInt64(args[7])!, mountTimes: FormatExNTFS.MountTimes(UInt64(args[7])!))
                e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--udfformatex" where args.count >= 11:
            // --udfformatex <jobdir> </dev/rdiskN> <partitionBytes> <label|-> <PVD> <FSD> <root> <LVID> <tzMinutes>
            // FormatEx("UDF") at the start of a device with given clock readings (FILETIMEs) and time zone
            let e = RufusEmitter(jobDir: args[2])
            do {
                let tz = Int(args[10])!
                let t = args[6...9].map { FormatExUDF.Timestamp(fileTime: UInt64($0)!, timeZoneMinutes: tz) }
                try UDFFormatter(e: e).format(device: args[3], size: UInt64(args[4])!, sectorSize: 512,
                                              label: args[5] == "-" ? "" : args[5],
                                              times: FormatExUDF.Times(primary: t[0], fileSet: t[1], root: t[2], integrity: t[3]))
                e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--mkntfs" where args.count >= 5:
            // --mkntfs <jobdir> </dev/rdiskNsM> <partition offset>: NTFSFormatter's mkntfs fallback (NTFS 3.1, which
            // libntfs-3g compresses on; FormatEx' NTFS 1.2 it does not), whatever the sector size
            let e = RufusEmitter(jobDir: args[2])
            do {
                let ss = try RawDevice(args[3], write: false).sectorSize
                var cargs = FormatExNTFS.mkntfsArguments(device: args[3], offset: UInt64(args[4])!, sectorSize: ss, clusterSize: 0,
                                                         label: "MKNTFS", quick: true, disableIndexing: true).map { strdup($0) }
                defer { cargs.forEach { free($0) } }
                let rc = NTFSLog.with(NTFSLog.toLog(e)) { mr_mkntfs(Int32(cargs.count), &cargs) }
                e.done(rc == 0 ? 0 : 1)
            } catch { e.log("\(error)"); e.done(1) }
        case "--ntfscompact" where args.count >= 5:
            // --ntfscompact <jobdir> </dev/rdiskNsM> <+|path>...: "+" is EnableVolumeCompression(), a path is compact /u
            let e = RufusEmitter(jobDir: args[2])
            do {
                let w = try NTFSVolumeWriter(device: args[3], readOnly: false, e: e)
                for a in args[4...] {
                    if a == "+" {
                        do { try w.enableCompression(); e.log("compression enabled") } catch { e.log("enable compression: \(error)") }
                    } else {
                        do { e.log("\(a): \(try w.uncompress(a) ? "uncompressed" : "not compressed")") } catch { e.log("\(a): \(error)") }
                    }
                }
                try w.finish(); e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--fsreplay" where args.count >= 6:
            // --fsreplay <jobdir> </dev/rdiskNsM> <fs rawValue> <tracedir>: a MACRUFUS_DEBUG_VOLTRACE trace replayed
            // through the file system's VolumeWriter (the Windows side replays it with rx.exe)
            let e = RufusEmitter(jobDir: args[2])
            do {
                try replay(device: args[3], fs: FileSystemType(rawValue: Int(args[4])!)!, dir: args[5], e: e)
                e.done(0)
            } catch { e.log("\(error)"); e.done(1) }
        case "--ntfsfixup" where args.count >= 4:
            let e = RufusEmitter(jobDir: args[2])
            e.done(NTFSFixup(e: e).run(device: args[3]) ? 0 : 1)
        default: return false
        }
        return true
    }

    /// See --fsreplay and TracingVolumeWriter for the trace format.
    static func replay(device: String, fs: FileSystemType, dir: String, e: RufusEmitter) throws {
        let lines = try String(contentsOfFile: dir + "/trace.txt", encoding: .utf8).split(separator: "\n")
            .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        let payload = FileHandle(forReadingAtPath: dir + "/payload.bin")
        var v: VolumeWriter?
        var sink: FileSink?
        var zero = false
        // rx.exe's WriteFile() size per mode: one 64 KB call at a time for "n", the CRT's 4 KB buffer for "s", one call
        // per W line for "w" (syslinux.c's WriteFileWithRetry() of a whole buffer)
        var chunk = 1 << 20
        // "A" lines belong to the "F" before them (the attributes Rufus passes to CreateFile())
        var attrsFor: [Int: (String, UInt8)] = [:]
        var lastF = -1
        for (i, l) in lines.enumerated() {
            if l[0] == "F" { lastF = i }
            if l[0] == "A", lastF >= 0 { attrsFor[lastF] = (l[1], UInt8(l[2])!) }
        }
        for (i, l) in lines.enumerated() {
            switch l[0] {
            case "O": if v == nil { v = try VolumeWriters.open(device: device, fs: fs, e: e) }
            case "E": try v?.finish(); v = nil
            case "D": try v!.makeDirectory(l[1])
            case "F":
                let mode = l.count > 4 ? l[4] : "p"
                sink = try v!.createFile(l[1], size: mode == "p" ? UInt64(l[2])! : 0)
                chunk = mode == "n" ? 1 << 16 : (mode == "s" ? 1 << 12 : (mode == "w" ? Int.max : 1 << 20))
                // NTFS gets them where the flow sets them, once the file is closed (setCreateAttributes())
                if let a = attrsFor[i], NTFSVolumeWriter.of(v!) == nil, let dv = v as? DOSAttributesVolume {
                    try dv.setDOSAttributes(a.0, a.1)
                }
                zero = l[3] == "-1"
                if !zero { try payload?.seek(toOffset: UInt64(l[3])!) }
            case "W":
                var n = Int(l[1])!
                while n > 0 {
                    let k = min(n, chunk)
                    let d = zero ? Data(count: k) : (payload?.readData(ofLength: k) ?? Data(count: k))
                    try d.withUnsafeBytes { try sink!.write($0) }
                    n -= k
                }
            case "C": try sink?.close(); sink = nil
            case "A" where NTFSVolumeWriter.of(v!) != nil: try v!.setCreateAttributes(l[1], UInt8(l[2])!)
            case "H": try v!.setHidden(l[1], l[2] == "1")
            case "X": try v!.remove(l[1])
            case "R": try v!.rename(l[1], l[2])
            case "S":
                // A failed symlink is logged and the copy goes on, as in ExtractISO()
                guard let s = v as? SymlinkCapableVolume else { throw ISOTargetError("\(l[1]): no symlinks on this volume") }
                do { try s.createSymlink(l[1], target: l[2], isDirectory: l[3] == "1") } catch { e.log("  Could not create symlink: \(error)") }
            case "Q": _ = try v!.read(l[1]) { _ in }
            case "T":
                func d(_ s: String) -> Date? { s == "-" ? nil : Date(timeIntervalSince1970: Double(s)!) }
                try v!.setTimes(l[1], created: d(l[2]), modified: d(l[3]), accessed: d(l[4]))
            default: break
            }
        }
        try v?.finish()
    }

    static func format(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        let disk = args[3]
        let fs = FileSystemType(rawValue: Int(args[5])!)!
        do {
            var dev: RawDevice! = try RawDevice("/dev/r\(disk)", write: true)
            let devSize = dev.size, devSectorSize = dev.sectorSize
            var job = FormatJob(device: DeviceIdentity(bsdName: disk, size: dev.size, mediaName: ""))
            job.allowVirtual = true
            job.fileSystem = fs
            job.bootType = .nonBootable
            job.partitionStyle = args[4] == "gpt" ? .gpt : .mbr
            job.clusterSize = UInt32(args[6])!
            job.label = args[7]
            job.quickFormat = args[8] == "1"
            job.forceLargeFAT32 = args.count > 9 && args[9] == "1"
            job.fixedMedia = getenv("MACRUFUS_DEBUG_FIXED_MEDIA") != nil
            let extra = RufusPartitionPlan.Extra(rawValue: args.count > 10 ? UInt8(args[10])! : 0)
            if extra.contains(.persistence) { job.persistenceSize = 256 * MB }
            let ctx = FormatContext(job: job, report: ImgReport(), e: e, disk: disk)
            ctx.sectorSize = devSectorSize; ctx.diskSize = devSize
            let prep = DiskPrep(disk: disk, e: e)
            try prep.clearMBRGPT(dev)
            prep.initializeDisk()
            let plan = try RufusPartitionPlan.compute(
                style: job.partitionStyle, fileSystem: fs, bootable: extra.contains(.uefiNTFS), extra: extra, diskSize: dev.size,
                sectorSize: dev.sectorSize, clusterSize: UInt64(job.clusterSize), oldBIOSFixes: false, writeAsESP: false,
                persistenceSize: job.persistenceSize, uefiNTFSSize: extra.contains(.uefiNTFS)
                    ? UInt64((try? Data(contentsOf: Paths.resource("uefi-ntfs.img")).count) ?? 0) : 0)
            let uefi = extra.contains(.uefiNTFS) ? try Data(contentsOf: Paths.resource("uefi-ntfs.img")) : nil
            try prep.createPartition(dev, plan: plan, uefiNTFSImage: uefi, mbrUEFIMarker: false)
            dev.sync()
            dev = nil
            try prep.waitForPartitions(plan.partitions.count)
            _ = try? Shell.run("/usr/sbin/diskutil", ["unmountDisk", "force", disk], allowFailure: true)
            ctx.plan = plan
            let c: FileSystemComponent = RufusFileSystems()
            if let ci = plan.casperIndex {
                try c.formatPartition(ctx, device: ctx.partitionDevice(ci), partition: plan.partitions[ci], fs: .ext3,
                                      clusterSize: 0, label: "persistence", flags: [.createPersistenceConf, .quick])
            }
            var label = job.label
            if fs.rawValue < FileSystemType.ext2.rawValue {
                label = [.fat16, .fat32, .exfat].contains(fs) ? sanitizedFATLabel(label, diskSize: devSize, log: e.log) : sanitizedNTFSLabel(label)
            }
            var flags: FormatFlags = .force
            if job.quickFormat { flags.insert(.quick) }
            let compress = args.count > 12 && args[12] == "1"
            if fs == .ntfs && compress { flags.insert(.compression) }
            let start = Date()
            try c.formatPartition(ctx, device: ctx.mainDevice, partition: plan.main, fs: fs, clusterSize: job.clusterSize,
                                  label: label, flags: flags)
            e.log(String(format: "format took %.2f s", Date().timeIntervalSince(start)))
            e.log("label read back: '\(c.volumeLabel(ctx, device: ctx.mainDevice, fs: fs) ?? "<nil>")'")
            if args.count > 11 && !args[11].isEmpty {
                // FormatThread's order after formatting an ISO job: open, extract, close, CheckDisk (NTFS)
                try c.openVolume(ctx, device: ctx.mainDevice, fs: fs)
                try FlowDebug.CopyImage(source: args[11]).extractISO(ctx)
                if compress, let v = ctx.volume {
                    e.log(RufusISO.compactUncompress(VolumeTarget(v, displayRoot: ""), ["bootmgr*", "efi/boot/*.efi"],
                                                     display: { "/" + $0 }))
                }
                try c.closeVolume(ctx)
                if fs == .ntfs { try c.checkDisk(ctx, device: ctx.mainDevice) }
            }
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    /// Deterministic content: xorshift64* stream seeded per file.
    static func fill(_ buf: UnsafeMutableRawBufferPointer, seed: UInt64, offset: UInt64) {
        // 8-byte words: word k of a file = mix(seed, k), so any offset can be regenerated
        let words = buf.count / 8
        let p = buf.baseAddress!.assumingMemoryBound(to: UInt64.self)
        var k = offset / 8
        for i in 0..<words {
            var x = (seed &* 0x9E37_79B9_7F4A_7C15) ^ (k &* 0xD1B5_4A32_D192_ED03)
            x ^= x >> 31; x = x &* 0x7FB5_D329_728E_A185; x ^= x >> 27
            p[i] = x
            k += 1
        }
    }

    static func plan(totalMB: UInt64, count: Int) -> [(String, UInt64)] {
        // A few directories, one big file (like install.wim) and smaller ones
        var out: [(String, UInt64)] = []
        let total = totalMB * MB
        let big = count > 1 ? total * 9 / 10 : total
        out.append(("sources/install.wim", big))
        let rest = total - big
        for i in 1..<max(count, 1) {
            // Varied sizes, down to empty files when the rest is small
            let each = rest / UInt64(count - 1)
            let size = each - min(each, UInt64(i % 7) * 4099)
            out.append(("dir\(i % 5)/sub\(i % 3)/file\(i).bin", size))
        }
        return out
    }

    /// --fscopytree: a directory tree (e.g. a mounted ISO) through the VolumeWriter, with the source's times.
    static func copyTree(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        do {
            let v = try VolumeWriters.open(device: args[3], fs: FileSystemType(rawValue: Int(args[4])!)!, e: e)
            try FlowDebug.copyTree(args[5], to: v, log: e.log)
            try v.finish()
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    static func write(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        let fs = FileSystemType(rawValue: Int(args[4])!)!
        let seed = args.count > 7 ? UInt64(args[7])! : 1
        do {
            let v = try VolumeWriters.open(device: args[3], fs: fs, e: e)
            let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(8 * MB) + 8, alignment: 4096)
            defer { buf.deallocate() }
            let start = Date()
            var bytes: UInt64 = 0
            for (i, (rel, size)) in plan(totalMB: UInt64(args[5])!, count: Int(args[6])!).enumerated() {
                let s = try v.createFile(rel, size: size)
                var off: UInt64 = 0
                while off < size {
                    let n = Int(min(UInt64(buf.count), size - off))
                    fill(UnsafeMutableRawBufferPointer(rebasing: buf[0..<((n + 7) / 8 * 8)]), seed: seed + UInt64(i), offset: off)
                    try s.write(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
                    off += UInt64(n)
                }
                try s.close()
                bytes += size
                let d = Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 3600)
                try v.setTimes(rel, created: d, modified: d.addingTimeInterval(60), accessed: d.addingTimeInterval(120))
                if i % 4 == 3 { try v.setHidden(rel, true) }
            }
            try v.finish()
            let t = Date().timeIntervalSince(start)
            e.log(String(format: "wrote %llu bytes in %.2f s: %.1f MB/s", bytes, t, Double(bytes) / t / 1_048_576))
            e.done(0)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }

    static func verify(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        let fs = FileSystemType(rawValue: Int(args[4])!)!
        let seed = args.count > 7 ? UInt64(args[7])! : 1
        do {
            // macOS mounts FAT/exFAT/UDF/NTFS natively (NTFS read-only); ext goes through the library
            var root: String?
            var mounted: MountedVolumeWriter?
            var lib: VolumeWriter?
            // A volume on a stand-in for a 4K-native drive (MACRUFUS_DEBUG_SECTOR_SIZE) cannot be mounted by macOS, which
            // sees the disk image's 512-byte sectors: it is read back through its VolumeWriter
            if fs.isExt || RawDevice.debugSectorSize != nil {
                lib = try VolumeWriters.open(device: args[3], fs: fs, e: e, readOnly: true)
            } else {
                mounted = try MountedVolumeWriter(device: args[3], readOnly: true, udf: fs == .udf, mountPoint: args.count > 8 ? args[8] : nil,
                                                  e: e)
                root = mounted!.mountPoint
            }
            let exp = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(8 * MB), alignment: 4096)
            defer { exp.deallocate() }
            var bad = 0
            let start = Date()
            var bytes: UInt64 = 0
            for (i, (rel, size)) in plan(totalMB: UInt64(args[5])!, count: Int(args[6])!).enumerated() {
                var off: UInt64 = 0
                var ok = true
                let body: (UnsafeRawBufferPointer) throws -> Void = { chunk in
                    var p = 0
                    while p < chunk.count {
                        let n = min(chunk.count - p, exp.count - 16)
                        let base = off / 8 * 8, skew = Int(off - base)
                        fill(UnsafeMutableRawBufferPointer(rebasing: exp[0..<((skew + n + 7) / 8 * 8)]), seed: seed + UInt64(i), offset: base)
                        if memcmp(chunk.baseAddress! + p, exp.baseAddress! + skew, n) != 0 { ok = false }
                        p += n; off += UInt64(n)
                    }
                }
                let found: Bool
                if let r = root {
                    let w = mounted!
                    _ = r
                    found = try w.read(rel, body: body)
                    var st = stat()
                    if stat(try w.path(rel), &st) == 0 {
                        let want = Int(1_700_000_000 + Double(i) * 3600 + 60)
                        if st.st_mtimespec.tv_sec != want { e.log("\(rel): mtime \(st.st_mtimespec.tv_sec) != \(want)"); bad += 1 }
                        let hidden = (st.st_flags & UInt32(UF_HIDDEN)) != 0
                        if fs != .udf && hidden != (i % 4 == 3) { e.log("\(rel): hidden=\(hidden)"); bad += 1 }
                    }
                } else {
                    found = try lib!.read(rel, body: body)
                }
                if !found || !ok || off != size { e.log("MISMATCH \(rel): found=\(found) ok=\(ok) size=\(off)/\(size)"); bad += 1 }
                bytes += off
            }
            if let m = mounted {
                let extra = MountedVolumeWriter.listTree(m.mountPoint).filter { ($0 as NSString).lastPathComponent.hasPrefix("._") }
                if !extra.isEmpty { e.log("AppleDouble leftovers: \(extra.prefix(5))"); bad += 1 }
                try m.finish()
            }
            try lib?.finish()
            let t = Date().timeIntervalSince(start)
            e.log(String(format: "verified %llu bytes in %.2f s (%.1f MB/s), %d problems", bytes, t, Double(bytes) / t / 1_048_576, bad))
            e.done(bad == 0 ? 0 : 1)
        } catch let f as RufusFailure { e.log("\(f)"); e.done(f.status) } catch { e.log("\(error)"); e.done(1) }
    }
}
#endif
