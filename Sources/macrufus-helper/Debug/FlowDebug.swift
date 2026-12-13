#if DEBUG
import Foundation
import RufusCore

/// FormatThread end to end on a user-attached disk image:
///
///   --fullflow <jobdir> <diskN> <job.json>   the production components (RufusFileSystems, RufusBoot, RufusImage);
///                                            BootCheck downloads first into job.downloadDir, answering "yes"
///   --bootflow <jobdir> <diskN> <spec.json> [<directory copied as the ISO content>]
///   --bootcheck <spec.json>                  BootCheck downloads only
///
/// spec.json: {"bootType": 2, "fs": 1, "style": "mbr", "target": "bios", "label": "FREEDOS",
///             "downloadDir": "…", "kb": "hu", "cp": 852, "report": {"slVersion": 1540, …}}
enum FlowDebug {
    struct Report: Decodable {
        var isISO: Bool?, label: String?, cfgPath: String?, reactosPath: String?
        var slVersion: UInt16?, slVersionStr: String?, slVersionExt: String?
        var hasGrub2: UInt8?, grub2Version: String?, hasGrub4dos: Bool?, hasKolibrios: Bool?
        var hasBootmgr: Bool?, hasBootmgrEFI: Bool?, winpe: UInt16?, usesMinint: Bool?, hasEFI: UInt16?
        var hasOldMenuC32: Bool?, hasOldVesamenuC32: Bool?
    }
    struct Spec: Decodable {
        var bootType: Int, fs: Int, style: String
        var target: String?, label: String?, downloadDir: String?, kb: String?, cp: Int?, clusterSize: UInt32?
        var useRufusMBR: Bool?, oldBIOSFixes: Bool?, extendedLabel: Bool?
        var report: Report?
    }

    /// --bootcheck <spec.json>: BootDownloads.check() against the real server, answering "yes" to every prompt.
    final class ConsoleUI: BootCheckUI {
        func notification(buttons: String, icon: String, titleID: String, titleArgs: [String], textID: String, textArgs: [String]) -> String {
            print("PROMPT [\(buttons)] \(titleID)\(titleArgs) / \(textID)\(textArgs) -> \(buttons == "ok" ? "ok" : "yes")")
            return buttons == "ok" ? "ok" : "yes"
        }
        func printInfo(_ id: String, _ args: [String]) { print("INFO \(id) \(args)") }
        func log(_ s: String) { print("LOG \(s)") }
        func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?) {
            var req = URLRequest(url: URL(string: url)!)
            if let ua = userAgent { req.setValue(ua, forHTTPHeaderField: "User-Agent") }
            let sem = DispatchSemaphore(value: 0)
            var out: (Int, Data?) = (0, nil)
            URLSession.shared.dataTask(with: req) { d, r, _ in
                let st = (r as? HTTPURLResponse)?.statusCode ?? 0
                out = (st, st == 200 ? d : nil)
                sem.signal()
            }.resume()
            sem.wait()
            print("GET \(url) -> \(out.0) \(out.1?.count ?? 0) bytes")
            return out
        }
    }

    /// An ImageComponent whose ExtractISO() copies a directory as is through ctx.volume.
    struct CopyImage: ImageComponent {
        let source: String
        func extractISO(_ ctx: FormatContext) throws {
            guard let v = ctx.volume else { throw IOErr("no volume") }
            try copyTree(source, to: v, log: ctx.e.log)
        }
        func installKolibriOSLoader(_ ctx: FormatContext) throws {}
        func setupWin7EFI(_ ctx: FormatContext) throws {}
        func setupWinPE(_ ctx: FormatContext) throws {}
        func applyWindowsCustomization(_ ctx: FormatContext, windowsToGo: Bool) throws {}
        func setupWinToGo(_ ctx: FormatContext, fs: FileSystemComponent, useESP: Bool) throws {}
        func updateMD5Sum(_ ctx: FormatContext) throws {}
        func extractZip(_ ctx: FormatContext, archive: String) throws {}
    }

    /// Copies a directory tree through a VolumeWriter, with the source's times, and logs the throughput.
    static func copyTree(_ source: String, to v: VolumeWriter, log: (String) -> Void) throws {
        let fm = FileManager.default
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(8 * MB), alignment: 4096)
        defer { buf.deallocate() }
        let items = MountedVolumeWriter.listTree(source).sorted()
        var bytes: UInt64 = 0
        let start = Date()
        for rel in items {
            let p = source + "/" + rel
            let a = try fm.attributesOfItem(atPath: p)
            if (a[.type] as? FileAttributeType) == .typeDirectory {
                try v.makeDirectory(rel)
            } else {
                let sink = try v.createFile(rel, size: (a[.size] as? NSNumber)?.uint64Value ?? 0)
                let fd = open(p, O_RDONLY)
                guard fd >= 0 else { throw IOErr.errno("open \(p)") }
                defer { close(fd) }
                while true {
                    let n = read(fd, buf.baseAddress, buf.count)
                    if n < 0 { throw IOErr.errno("read \(p)") }
                    if n == 0 { break }
                    try sink.write(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
                    bytes += UInt64(n)
                }
                try sink.close()
            }
            try v.setTimes(rel, created: a[.creationDate] as? Date, modified: a[.modificationDate] as? Date, accessed: nil)
        }
        let t = Date().timeIntervalSince(start)
        log(String(format: "copied %d entries, %llu bytes in %.1f s (%.1f MB/s)", items.count, bytes, t,
                   Double(bytes) / t / 1_048_576))
    }

    static func job(_ spec: Spec, disk: String, size: UInt64) -> FormatJob {
        var job = FormatJob(device: DeviceIdentity(bsdName: disk, size: size, mediaName: "Disk Image"))
        job.allowVirtual = true
        job.bootType = BootType(rawValue: spec.bootType)!
        job.fileSystem = FileSystemType(rawValue: spec.fs)!
        job.partitionStyle = spec.style == "gpt" ? .gpt : .mbr
        job.targetType = spec.target == "uefi" ? .uefi : .bios
        job.label = spec.label ?? ""
        job.quickFormat = true
        job.downloadDir = spec.downloadDir
        job.dosKeyboardLayout = spec.kb
        job.dosCodePage = spec.cp
        job.clusterSize = spec.clusterSize ?? 0
        job.useRufusMBR = spec.useRufusMBR ?? true
        job.oldBIOSFixes = spec.oldBIOSFixes ?? false
        job.extendedLabel = spec.extendedLabel ?? false
        if let s = spec.report {
            var r = ImgReport()
            r.isISO = s.isISO ?? true
            r.label = s.label ?? ""
            r.cfgPath = s.cfgPath ?? ""
            r.reactosPath = s.reactosPath ?? ""
            r.slVersion = s.slVersion ?? 0
            r.slVersionStr = s.slVersionStr ?? ""
            r.slVersionExt = s.slVersionExt ?? ""
            r.hasGrub2 = s.hasGrub2 ?? 0
            r.grub2Version = s.grub2Version ?? ""
            r.hasGrub4dos = s.hasGrub4dos ?? false
            r.hasKolibrios = s.hasKolibrios ?? false
            r.hasBootmgr = s.hasBootmgr ?? false
            r.hasBootmgrEFI = s.hasBootmgrEFI ?? false
            r.winpe = s.winpe ?? 0
            r.usesMinint = s.usesMinint ?? false
            r.hasEFI = s.hasEFI ?? 0
            r.hasOldC32 = [s.hasOldMenuC32 ?? false, s.hasOldVesamenuC32 ?? false]
            job.imgReport = r
        }
        return job
    }

    /// --fullflow: the production components, after the BootCheck downloads (answering "yes" to every prompt).
    static func fullFlow(_ args: [String]) {
        let e = RufusEmitter(jobDir: args[2])
        do {
            var job = try JSONDecoder().decode(FormatJob.self, from: Data(contentsOf: URL(fileURLWithPath: args[4])))
            e.sizeUnits = job.sizeUnits ?? .english
            let size = try RawDevice("/dev/r\(args[3])", write: false).size
            job.device = DeviceIdentity(bsdName: args[3], size: size, mediaName: "Disk Image")
            job.allowVirtual = true
            job.quickFormat = true
            if let d = job.downloadDir {
                let r = BootDownloads.check(job: job, downloadDir: d, ui: ConsoleUI())
                guard r == .proceed else { e.log("BootCheck: \(r)"); e.done(1); return }
            }
            let boot = RufusBoot()
            let fs = RufusFileSystems(boot: boot)
            boot.fs = fs
            try FormatThread(job: job, e: e, c: Components(fs: fs, boot: boot, image: RufusImage()), resources: Paths.resources).run()
            e.done(0)
        } catch let f as RufusFailure {
            e.log("\(f)"); e.done(f.status)
        } catch {
            e.log("\(error)"); e.done(1)
        }
    }

    static func run(_ args: [String]) -> Bool {
        if args.count == 5, args[1] == "--fullflow" { fullFlow(args); return true }
        if args.count == 3, args[1] == "--bootcheck" {
            do {
                let spec = try JSONDecoder().decode(Spec.self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
                let j = job(spec, disk: "disk0", size: 8 * GB)
                print("RESULT \(BootDownloads.check(job: j, downloadDir: j.downloadDir ?? "", ui: ConsoleUI()))")
            } catch { print("\(error)") }
            return true
        }
        guard args.count >= 5, args[1] == "--bootflow" else { return false }
        let e = RufusEmitter(jobDir: args[2])
        do {
            let disk = args[3]
            let spec = try JSONDecoder().decode(Spec.self, from: Data(contentsOf: URL(fileURLWithPath: args[4])))
            let size = try RawDevice("/dev/r\(disk)", write: false).size
            var job = job(spec, disk: disk, size: size)
            var image: ImageComponent = CopyImage(source: "")
            if args.count > 5 {
                job.imagePath = args[5]
                image = CopyImage(source: args[5])
            }
            let boot = RufusBoot()
            let fs = RufusFileSystems(boot: boot)
            boot.fs = fs
            let c = Components(fs: fs, boot: boot, image: image)
            try FormatThread(job: job, e: e, c: c, resources: Paths.resources).run()
            e.done(0)
        } catch let f as RufusFailure {
            e.log("\(f)"); e.done(f.status)
        } catch {
            e.log("\(error)"); e.done(1)
        }
        return true
    }
}
#endif
