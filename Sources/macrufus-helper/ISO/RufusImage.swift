import Foundation
import RufusCore
import CWimlib

/// The ImageComponent: iso.c ExtractISO() on the formatted volume, the KolibriOS loader,
/// Win7 EFI and WinPE fixups (format.c/wue.c), Windows User Experience customization (wue.c), md5sum.txt
/// updates (hash.c UpdateMD5Sum) and the extra-files zip (stdio.c ExtractZip).
///
/// One instance serves one FormatThread run: ExtractISO's globals (modified_files, md5sum_totalbytes, the
/// split install.wim…) carry over to ApplyWindowsCustomization and UpdateMD5Sum, as in Rufus.
final class RufusImage: ImageComponent {
    /// Rufus shows target paths with the drive letter (E:\sources\boot.wim). MacRufus deviation: the volume has no
    /// drive letter (it is not mounted, or only at a private temporary path), so paths are shown relative to its root.
    static let displayRoot = ""

    private(set) var iso: RufusISO?
    private var input: UserInput?

    // MARK: ExtractISO

    func extractISO(_ ctx: FormatContext) throws {
        let job = ctx.job, e = ctx.e
        guard let path = job.imagePath, let volume = ctx.volume else { throw ISOTargetError("No target volume") }
        let source = try imageInput(ctx).path
        let iso = RufusISO(imagePath: path, report: ctx.report)
        iso.openPath = source
        iso.usbDebug = job.usbDebug ?? false
        iso.enableJoliet = job.enableJoliet
        iso.enableRockRidge = job.enableRockRidge
        if ctx.report.totalBlocks == 0 {
            // A report from an older scanner: redo the scan quietly to get total_blocks/extra_blocks
            let s = RufusISO(imagePath: path)
            s.openPath = source
            s.enableJoliet = job.enableJoliet
            s.enableRockRidge = job.enableRockRidge
            _ = s.scan()
            iso.restoreScanState(totalBlocks: s.totalBlocks, extraBlocks: s.extraBlocks)
        } else {
            iso.restoreScanState(totalBlocks: ctx.report.totalBlocks, extraBlocks: ctx.report.extraBlocks)
        }
        wire(iso, e, op: .fileCopy)
        self.iso = iso

        var o = ISOExtractOptions()
        o.fileSystem = job.fileSystem
        o.bootType = job.bootType
        o.persistenceSize = job.persistenceSize
        o.preserveTimestamps = job.preserveTimestamps
        o.validateMD5sum = job.uefiMediaValidation
        o.enableNTFSCompression = job.enableNTFSCompression
        // BootCheck(): use_own_c32[] when the user downloaded newer menu.c32/vesamenu.c32 (MBR + Syslinux < 5)
        // rufus.c:1860 sets it only when read_signed_file() validates the download (iso.c:717 copy_signed_file())
        if job.partitionStyle == .mbr && ctx.report.hasSyslinux && (ctx.report.slVersion >> 8) < 5, job.downloadDir != nil {
            let f = BootFiles(resources: Paths.resources, downloadDir: job.downloadDir, owner: Invoker.owner(job), log: { e.log($0) })
            o.ownC32 = RufusISO.oldC32Name.enumerated().map { i, n in
                ctx.report.hasOldC32[i] ? f.downloaded("syslinux-4.07/" + n) : nil
            }
        }
        o.splitWim = { [unowned self] isoPath, dstRel, md5Line, progress in
            try self.splitWim(ctx, isoPath: isoPath, dstRel: dstRel, md5Line: md5Line, progress: progress)
        }
        let target = VolumeTarget(volume, displayRoot: RufusImage.displayRoot)
        let ok: Bool
        do {
            ok = try iso.extract(to: target, options: o)
        } catch is ISOCancelled {
            throw OperationCancelled()
        }
        if !ok { throw ISOTargetError("ExtractISO failed") }
    }

    private func wire(_ iso: RufusISO, _ e: RufusEmitter, op: RufusOp) {
        iso.log = { e.log($0) }
        iso.sizeUnits = e.sizeUnits
        iso.status = { e.status("MSG_000", [$0]) }
        iso.progress = { e.progressInfo(op, "MSG_231", $0, $1) }
        iso.progressInit = { e.progressInfo(op, "MSG_231", 0, iso.totalBlocks + iso.extraBlocks, force: true) }
        var last = Date.distantPast, cancelled = false
        iso.isCancelled = {
            // e.cancelled may look for the cancel file (unprivileged runs): at most every 50 ms
            let now = Date()
            if !cancelled && now.timeIntervalSince(last) > 0.05 { last = now; cancelled = e.cancelled }
            return cancelled
        }
    }

    // MARK: WimSplitFile()

    private func splitWim(_ ctx: FormatContext, isoPath: String, dstRel: String,
                          md5Line: ((String, Data) -> Void)?, progress: @escaping (UInt64) -> Void) throws {
        guard let volume = ctx.volume else { throw ISOTargetError("No target volume") }
        // WimSplitFile(image_path|/sources/install.wim): wimlib reads the WIM inside the ISO through libcdio (Rufus'
        // wimlib patch), not through a mount of the ISO, where cd9660 shows a multi-extent file as one 4 GB extent
        let input = try imageInput(ctx)
        let src = input.path + "|" + isoPath, shown = input.name + "|" + isoPath
        let partSize: UInt64 = 4094 << 20
        // Write straight into the mounted volume; otherwise split to a temporary directory and move each part onto
        // the volume as soon as wimlib has written it, so that at most one part is staged
        let mounted = volume as? MountedVolumeWriter
        let tmp: URL? = mounted == nil ? try ISOSource.tempDir("split") : nil
        defer { if let tmp { try? FileManager.default.removeItem(at: tmp) } }
        if let tmp {
            let size = ISOImage.fileSize(image: input.path, path: isoPath) ?? partSize
            try HelperTemp.requireFreeSpace(min(size, partSize), at: tmp.path, for: "split '\(isoPath)'", log: { ctx.e.log($0) })
        }
        func localPath(_ rel: String) throws -> String {
            if let tmp { return tmp.appendingPathComponent((try VolumePath.checked(rel) as NSString).lastPathComponent).path }
            return try mounted!.path(rel)
        }
        let dstPath = try localPath(dstRel)
        var partsSeen = 0
        let base = (dstRel as NSString).deletingPathExtension
        func partName(_ n: Int) -> String { n == 1 ? dstRel : "\(base)\(n).swm" }
        let display = RufusImage.displayRoot
        // WimSplitFile(): wimlib_split(wim, dst, 4094 MB, WIMLIB_WRITE_FLAG_FSYNC) with WimProgressFunc()
        let wim: WimFile
        do { wim = try WimFile(src) } catch let w as WimError { throw ISOTargetError("Could not open '\(shown)': \(w.message)") }
        // The parts (install.swm, install2.swm, …), copied onto the volume when staged. extract_files() writes no
        // md5sum.txt line for them (iso.c:304-324), but WimProgressFunc() does, at the end of each part, when
        // Rufus creates md5sum.txt (vhd.c:254-267)
        var collected = 0
        func collect(_ n: Int) throws {
            let rel = partName(n), local = try localPath(rel)
            if partsSeen < n { partsSeen = n; ctx.e.log("● \(display)/\(rel)") }
            // Don't bother computing the hash at write time - just do it post creation
            if let md5Line, let h = md5(ofLocal: local) { md5Line(rel, h) }
            if tmp != nil {
                try RufusImageCopy.copy(volume, local: local, rel: rel)
                unlink(local)
            }
            collected = n
        }
        var partStart: UInt64 = 0
        var failure: Error?
        wim.setProgress { msg, info in
            switch msg {
            case WIMLIB_PROGRESS_MSG_SPLIT_BEGIN_PART:
                partStart = info.pointee.split.completed_bytes
                let n = Int(info.pointee.split.cur_part_number)
                if n > partsSeen { partsSeen = n; ctx.e.log("● \(display)/\(partName(n))") }
            case WIMLIB_PROGRESS_MSG_SPLIT_END_PART:
                do { try collect(Int(info.pointee.split.cur_part_number)) } catch {
                    failure = error
                    return WIMLIB_PROGRESS_STATUS_ABORT
                }
            case WIMLIB_PROGRESS_MSG_WRITE_STREAMS:
                progress(partStart + info.pointee.write_streams.completed_compressed_bytes)
            default: break
            }
            return ctx.e.cancelled ? WIMLIB_PROGRESS_STATUS_ABORT : WIMLIB_PROGRESS_STATUS_CONTINUE
        }
        // A cancel aborts wimlib_split() through WimProgressFunc(); check_iso_props() then stops quietly, as
        // extract_files() does at its next IS_ERROR(ErrorStatus) check
        do { try wim.split(to: dstPath, partSize: partSize, flags: WimFlags.writeFsync) } catch let w as WimError {
            if ctx.e.cancelled { throw ISOCancelled() }
            if let failure { throw failure }
            throw ISOTargetError("Could not split '\(shown)': \(w.message)")
        }
        if ctx.e.cancelled { throw ISOCancelled() }
        if let failure { throw failure }
        // A part not reported through WIMLIB_PROGRESS_MSG_SPLIT_END_PART (wimlib 1.14 reports each one)
        var n = collected + 1
        while FileManager.default.fileExists(atPath: try localPath(partName(n))) {
            try collect(n)
            n += 1
        }
    }

    /// The MD5 of a file the helper wrote itself, not through a symbolic link
    private func md5(ofLocal path: String) -> Data? {
        let fd = RegularFile.open(path)
        guard fd >= 0 else { return nil }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var c = MD5Context()
        while let d = try? fh.read(upToCount: 1 << 20), !d.isEmpty { c.update(d) }
        return Data(c.finalBytes())
    }

    /// The image, opened with the user's permissions once for this run; libcdio and wimlib open it as "/dev/fd/N"
    /// ("/dev/fd/N|/sources/install.wim" for a WIM inside it).
    func imageInput(_ ctx: FormatContext) throws -> UserInput {
        if let i = input { return i }
        guard let p = ctx.job.imagePath else { throw ISOTargetError("No image") }
        let i = try UserInput(p, owner: Invoker.owner(ctx.job))
        input = i
        return i
    }

    // MARK: format.c: KolibriOS loader

    func installKolibriOSLoader(_ ctx: FormatContext) throws {
        let dst = "MTLD_F32"
        ctx.e.log("Installing: \(RufusImage.displayRoot)/\(dst) (KolibriOS loader)")
        guard let v = ctx.volume else { throw ISOTargetError("No target volume") }
        // ExtractISOFile(image_path, "HD_Load/USB_Boot/MTLD_F32", kolibri_dst, HIDDEN | SYSTEM)
        guard let d = ISOImage.readFile(image: try imageInput(ctx).path, path: "/HD_Load/USB_Boot/MTLD_F32",
                                        mask: iso?.extensionMask ?? ISOExtension.all) else {
            ctx.e.log("Could not locate file HD_Load/USB_Boot/MTLD_F32 in ISO image")
            throw ISOTargetError("MTLD_F32")
        }
        let t = VolumeTarget(v, displayRoot: RufusImage.displayRoot)
        try t.writeFile(dst, d)
        try? v.setCreateAttributes(dst, 0x06)
    }

    // MARK: format.c: Win7 EFI boot setup

    func setupWin7EFI(_ ctx: FormatContext) throws {
        guard let v = ctx.volume, let inst = ctx.report.wininstPath.first else { throw ISOTargetError("No target volume") }
        let root = RufusImage.displayRoot
        // CreateDirectoryA("?:\efi\boot") fails when the directory already exists
        if v.exists("efi/boot") {
            ctx.e.log("Could not create directory '\(root)/efi/boot': File exists")
            throw ISOTargetError("efi/boot exists")
        }
        v.makeDirectories("efi/boot")
        // WimExtractFile(wininst_path[0], 1, "Windows\Boot\EFI\bootmgfw.efi", efi_dst). Rufus reads the copy on
        // the target drive; the ISO's copy has the same content (and is never split).
        let wim = try imageInput(ctx).path + "|" + String(inst.dropFirst(2))
        let tmp = try ISOSource.tempDir("win7efi")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try WimFile(wim).extractPaths(image: 1, target: tmp.path, paths: ["/Windows/Boot/EFI/bootmgfw.efi"],
                                          flags: WimFlags.extractNoPreserveDirStructure)
            try RufusImageCopy.copy(v, local: tmp.appendingPathComponent("bootmgfw.efi").path, rel: "efi/boot/bootx64.efi",
                                    within: tmp.path)
        } catch {
            ctx.e.log("  \(error)")
            throw error
        }
    }

    // MARK: wue.c SetupWinPE()

    func setupWinPE(_ ctx: FormatContext) throws {
        guard let v = ctx.volume else { throw ISOTargetError("No target volume") }
        let t = VolumeTarget(v, displayRoot: RufusImage.displayRoot)
        if try !WinPE.setup(t, report: ctx.report, log: { ctx.e.log($0) }) { throw ISOTargetError("SetupWinPE failed") }
    }

    // MARK: wue.c ApplyWindowsCustomization()

    func applyWindowsCustomization(_ ctx: FormatContext, windowsToGo: Bool) throws {
        guard let v = ctx.volume, let xml = ctx.job.unattendXML else { throw ISOTargetError("No target volume") }
        let w = WindowsCustomization(ctx: ctx, volume: v, iso: iso, unattendXML: xml)
        let flags = ctx.job.unattendFlags | (windowsToGo ? WindowsCustomization.windowsToGo : 0)
        if try !w.apply(flags: flags) { throw ISOTargetError("ApplyWindowsCustomization failed") }
    }

    // MARK: wue.c SetupWinToGo()

    func setupWinToGo(_ ctx: FormatContext, fs: FileSystemComponent, useESP: Bool) throws {
        let r = ctx.report, job = ctx.job
        guard let image = job.imagePath else { throw ISOTargetError("No image") }
        // wim_path: the image itself, or "image|wininst_path[wininst_index]" for an install.wim inside an ISO
        let source = try imageInput(ctx).path
        var wim = source, display = image
        if !r.isWindowsImg {
            let i = job.wininstSelection < r.wininstPath.count ? job.wininstSelection : 0
            guard i < r.wininstPath.count else { throw ISOTargetError("No install image") }
            let inside = String(r.wininstPath[i].dropFirst(2))
            wim = source + "|" + inside
            display = image + "|" + inside.drop { $0 == "/" }
        }
        try WinToGo(ctx: ctx, fs: fs).setup(wim: wim, display: display, index: max(job.winToGoIndex, 1), useESP: useESP)
    }

    // MARK: hash.c UpdateMD5Sum()

    func updateMD5Sum(_ ctx: FormatContext) throws {
        guard let v = ctx.volume else { return }
        let r = ctx.report
        let name = RufusISO.md5sumName[r.hasMD5sum != 0 ? Int(r.hasMD5sum) - 1 : 0]
        MD5Sum.update(VolumeTarget(v, displayRoot: RufusImage.displayRoot), name: name, report: r,
                      validate: ctx.job.uefiMediaValidation, modifiedFiles: iso?.modifiedFiles ?? [],
                      totalBytes: iso?.md5sumTotalBytes ?? 0, size: ctx.e.sizeUnits, log: { ctx.e.log($0) })
    }

    // MARK: stdio.c ExtractZip()

    /// MacRufus deviation: Bled extracts to a temporary directory (an NTFS volume is not mounted on macOS) and each
    /// file is moved onto the volume as soon as Bled starts the next one, in archive order (a later entry of the
    /// same name replaces the earlier one, as on Windows). Entry names get the normalisation Windows gives them
    /// under "D:" (bled_mac_path.c), so nothing can be written outside the volume; the staged files are named by
    /// their position in the archive, so names APFS would merge (NFC and NFD) stay apart. The archive is opened
    /// with the user's permissions, and the largest file it declares must fit in the temporary directory.
    func extractZip(_ ctx: FormatContext, archive: String) throws {
        guard let v = ctx.volume else { throw ISOTargetError("No target volume") }
        let input: UserInput
        do { input = try UserInput(archive, owner: Invoker.owner(ctx.job)) } catch {
            ctx.e.log("\(error)")   // "Could not open '…': …"
            throw error
        }
        let tmp = try ISOSource.tempDir("zip")
        defer { try? FileManager.default.removeItem(at: tmp) }
        if let d = ZipDirectory.read(fd: input.fd) {
            try HelperTemp.requireFreeSpace(d.largestFile, at: tmp.path, for: "extract '\(archive)'", log: { ctx.e.log($0) })
        }
        let root = RufusImage.displayRoot
        var total: UInt64 = 0, pending: (rel: String, staged: String)?, failure: Error?, lastCheck: Int64 = 0
        let cancelled = { failure != nil || ctx.e.cancelled }
        /// The previous file is complete: onto the volume with it
        func flush() {
            guard let f = pending, failure == nil else { return }
            pending = nil
            defer { unlink(f.staged) }
            var st = stat()
            guard lstat(f.staged, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
            do {
                try ctx.e.checkCancel()
                try RufusImageCopy.copy(v, local: f.staged, rel: f.rel)
            } catch { failure = error }
        }
        ctx.e.log("● Copying files from '\(archive)'")
        let n = withExtendedLifetime(input) {
            Bled.uncompressZipStaged(input.path, toDirectory: tmp.path, progress: { p in
                // update_progress()
                if p < 0 { total = UInt64(-p); ctx.e.progressInfo(.extractZip, "MSG_348", 0, total, force: true) }
                else { ctx.e.progressInfo(.extractZip, "MSG_348", UInt64(p), total) }
                // An entry larger than it declared (Bled reads 256 KB at a time, which inflates to less than the
                // reserve): stop before the temporary directory's volume is full
                if failure == nil && p > lastCheck {
                    lastCheck = p
                    do { try HelperTemp.requireFreeSpace(0, at: tmp.path, for: "extract '\(archive)'", log: { ctx.e.log($0) }) }
                    catch { if failure == nil { failure = error } }
                }
            }, isCancelled: cancelled, log: { ctx.e.log($0) }, fileStarted: { rel, size, staged in
                flush()
                // print_extracted_file()
                let s = "\(root)/\(rel) (\(SizeUnits.english.format(size)))"   // stdio.c:962, TRUE for both
                ctx.e.log("Extracting: \(s)")
                ctx.e.status("MSG_000", [s])
                pending = (rel, staged)
            })
        }
        // What Bled wrote before an error stays on the drive, as it does when Rufus extracts to it directly
        flush()
        if let failure { throw failure }
        try ctx.e.checkCancel()
        guard n > 0 else { throw ISOTargetError("ExtractZip failed") }
    }
}

extension VolumeWriter {
    /// _mkdirExU() (ISOExtractTarget.makeDirectories())
    func makeDirectories(_ rel: String) { VolumeTarget(self, displayRoot: "").makeDirectories(rel) }
}

/// ISOExtractTarget over the helper's VolumeWriter
final class VolumeTarget: ISOExtractTarget {
    let v: VolumeWriter
    let displayRoot: String
    init(_ v: VolumeWriter, displayRoot: String) { self.v = v; self.displayRoot = displayRoot }

    final class Sink: ISOFileSink {
        let s: FileSink
        init(_ s: FileSink) { self.s = s }
        func write(_ data: UnsafeRawBufferPointer) throws { try s.write(data) }
        func close() throws { try s.close() }
    }

    func makeDirectory(_ rel: String) throws { try v.makeDirectory(rel) }
    func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink { Sink(try v.createFile(rel, size: size)) }
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {
        try v.setTimes(rel, created: created, modified: modified, accessed: accessed)
    }
    func exists(_ rel: String) -> Bool { v.exists(rel) }
    func remove(_ rel: String) throws { try v.remove(rel) }
    func setAttributes(_ rel: String, _ attributes: UInt8) { try? v.setCreateAttributes(rel, attributes) }
    func rename(_ from: String, _ to: String) throws { try v.rename(from, to) }
    func readFile(_ rel: String) throws -> Data? {
        var d = Data()
        return try v.read(rel) { d.append(contentsOf: $0) } ? d : nil
    }
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {
        guard let s = v as? SymlinkCapableVolume else { throw ISOTargetError("Symbolic links are not supported by this volume writer") }
        try s.createSymlink(rel, target: target, isDirectory: isDirectory)
    }
    func listDirectory(_ rel: String) -> [(name: String, hidden: Bool)]? {
        guard let n = NTFSVolumeWriter.of(v), n.exists(rel) else { return nil }
        return (try? n.list(rel))?.filter { !$0.isDir }.map { e in
            let a = n.attributes(rel.isEmpty ? e.name : rel + "/" + e.name) ?? 0
            return (e.name, a & 0x6 != 0)   // FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM
        }
    }
    func uncompress(_ rel: String) throws -> Bool {
        guard let n = NTFSVolumeWriter.of(v) else { return false }
        return try n.uncompress(rel)
    }
    /// _filesizeU()
    func size(_ rel: String) -> UInt64 {
        // A mounted volume answers with stat(); the writers have no size query and the file is read through
        if let m = v as? MountedVolumeWriter {
            var st = stat()
            guard let p = try? m.path(rel), lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return 0 }
            return UInt64(st.st_size)
        }
        var n: UInt64 = 0
        _ = try? v.read(rel) { n += UInt64($0.count) }
        return n
    }
}

/// The helper's private temporary directories (MacRufus deviation: Rufus extracts to the drive letter directly)
enum ISOSource {
    /// A private directory in the helper's root-owned temporary directory
    static func tempDir(_ tag: String) throws -> URL {
        URL(fileURLWithPath: try HelperTemp.makeDirectory(tag), isDirectory: true)
    }
}
