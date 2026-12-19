import Foundation
import CNTFS3G
import RufusCore

/// Routes libntfs-3g's log output to a Swift closure for the duration of a call.
final class NTFSLog {
    // NTFS_LOG_LEVEL_* (logging.h)
    static let quiet: UInt32 = 1 << 2, info: UInt32 = 1 << 3, verbose: UInt32 = 1 << 4, progress: UInt32 = 1 << 5
    static let warning: UInt32 = 1 << 6, error: UInt32 = 1 << 7, perror: UInt32 = 1 << 8, critical: UInt32 = 1 << 9

    private static let lock = NSLock()
    #if DEBUG
    /// MACRUFUS_NTFS_TRACE=1 (debug builds): every libntfs-3g message goes to the log
    static let trace = getenv("MACRUFUS_NTFS_TRACE") != nil
    #else
    static let trace = false
    #endif
    private let handler: (UInt32, String) -> Void

    private init(_ handler: @escaping (UInt32, String) -> Void) { self.handler = handler }

    /// Runs `body` with libntfs-3g messages going to `handler` (serialized: the library's log state is global).
    static func with<T>(_ handler: @escaping (UInt32, String) -> Void, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        let box = NTFSLog(handler)
        let ctx = Unmanaged.passRetained(box).toOpaque()
        mr_ntfs_set_log({ ctx, level, msg in
            guard let ctx, let msg else { return }
            Unmanaged<NTFSLog>.fromOpaque(ctx).takeUnretainedValue().handler(level, String(cString: msg))
        }, ctx)
        if trace { mr_ntfs_add_log_levels(0xFFFF) }
        defer {
            mr_ntfs_set_log(nil, nil)
            Unmanaged<NTFSLog>.fromOpaque(ctx).release()
            lock.unlock()
        }
        return try body()
    }

    /// Errors and warnings to the Rufus log, everything else dropped.
    static func toLog(_ e: RufusEmitter?) -> (UInt32, String) -> Void {
        { level, msg in
            if level & (warning | error | perror | critical) != 0 || trace {
                let s = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { e?.log(s) }
            }
        }
    }
}

/// FormatEx("NTFS"): the structures FormatExNTFS builds, written where untfs writes them, with FormatEx' 11
/// FCC_STRUCTURE_PROGRESS steps. The root gets FILE_ATTRIBUTE_NOT_CONTENT_INDEXED unless file indexing is enabled:
/// format.c sets it with SetFileAttributes() once the volume is remounted. NTFS compression is FormatNative()'s
/// EnableVolumeCompression() step.
/// Then the NTFS 1.2 -> 3.1 upgrade ntfs.sys makes when format.c remounts the volume (FormatExNTFS.upgrade()), so
/// libntfs-3g writes to the NTFS 3.1 volume Windows would: compression, $Secure.
struct NTFSFormatter {
    let e: RufusEmitter
    var enableFileIndexing = false
    /// false: leave FormatEx' NTFS 1.2 volume as it is (--ntfsformatex, to compare with an unmounted Windows volume)
    var upgrade = true
    /// FormatEx' media type is FixedMedia
    var fixedMedia = false

    func format(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, clusterSize: UInt32, label: String,
                quick: Bool, progress: FormatExProgress, fileTime: UInt64 = FormatEx.fileTime(Date()),
                mountTimes: FormatExNTFS.MountTimes? = nil) throws {
        // FormatEx lays a 4K-native drive out as a 512-byte one, in bytes (Windows 11, build 26300: 1 KB records, the
        // MFT a third of the way in, its mirror at cluster 2, the same MFT zone)
        guard sectorSize == 512 || sectorSize == 4096 else {
            // MacRufus deviation: FormatEx' layout was measured on 512 and 4096-byte sectors only; other drives get
            // mkntfs (NativeFormatter has zeroed the volume of a full format already). The label is still FormatEx' to
            // refuse (FCC_BAD_LABEL after the first FCC_STRUCTURE_PROGRESS), before mkntfs would cut it
            // A cluster size that is not a power of two is refused as on 512-byte sectors (layout())
            if clusterSize != 0 { _ = try FormatEx.sectorsPerCluster(clusterSize, sectorSize) }
            guard FormatExNTFS.validLabel(label) else {
                progress.structureStep()
                throw FormatEx.Failure.badLabel
            }
            try mkntfs(device: device, offset: offset, sectorSize: sectorSize, clusterSize: clusterSize, label: label,
                       progress: progress)
            return
        }
        let l = try FormatExNTFS.layout(partitionSize: size, sectorSize: UInt32(sectorSize), clusterSize: clusterSize)
        progress.structureStep()
        guard FormatExNTFS.validLabel(label) else { throw FormatEx.Failure.badLabel }
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        let parts = FormatExNTFS.structures(l, hiddenSectors: UInt32(truncatingIfNeeded: offset / sectorSize), label: label,
                                            fileTime: fileTime, notContentIndexed: !enableFileIndexing, fixedMedia: fixedMedia)
        // $LogFile: all 0xFF (NTFS_LOG_FILE::CreateDataAttribute()); ntfs.sys writes its restart areas at mount (below,
        // with the upgrade)
        let ff = Data(repeating: 0xFF, count: Int(min(l.logFileBytes, 1 << 20)))
        var o: UInt64 = 0
        while o < l.logFileBytes {
            let n = Int(min(UInt64(ff.count), l.logFileBytes - o))
            try dev.writeOnce(ff.prefix(n), at: l.logFileLCN * l.clusterBytes + o)
            o += UInt64(n)
        }
        progress.structureStep()
        for p in parts {
            try e.checkCancel()
            try dev.writeOnce(Data(p.data), at: p.offset)
            progress.structureStep()
        }
        if upgrade {
            // ntfs.sys' clock readings as it mounts the volume after the format, and its time-based GUIDs (the Mac's
            // network address, as Windows uses the PC's)
            let times = mountTimes ?? FormatExNTFS.MountTimes.reading { FormatEx.fileTime(Date()) }
            let guid = MachineIdentity.timeGUID(fileTime: times.log, clockSequence: MachineIdentity.clockSequence,
                                                node: MachineIdentity.node)
            if let writes = FormatExNTFS.upgrade(l, label: label, fileTime: fileTime, notContentIndexed: !enableFileIndexing,
                                                 mount: times, guid: guid, fixedMedia: fixedMedia) {
                for p in writes {
                    try e.checkCancel()
                    try dev.writeOnce(Data(p.data), at: p.offset)
                }
                // $LogFile as ntfs.sys leaves it when it dismounts the volume: clean, a checkpoint, no client
                // records to replay (libntfs-3g, which writes the files next, keeps a clean log as it is)
                try dev.writeOnce(Data(FormatExNTFS.logFileStart(logFileBytes: l.logFileBytes, openCount: .random(in: 0...UInt32.max))),
                                  at: l.logFileLCN * l.clusterBytes)
            } else {
                e.log("NTFS: left at version 1.2 (Windows upgrades it when it first mounts it)")
            }
        }
        dev.sync()
        progress.structureSteps(upTo: progress.steps - 1)
    }

    /// mkntfs with Windows' BPB geometry, for drives that do not have 512-byte sectors. Always quick: NativeFormatter
    /// has zeroed the volume of a full format already.
    private func mkntfs(device: String, offset: UInt64, sectorSize: UInt64, clusterSize: UInt32, label: String,
                        progress: FormatExProgress) throws {
        let args = FormatExNTFS.mkntfsArguments(device: device, offset: offset, sectorSize: sectorSize, clusterSize: clusterSize,
                                                label: label, quick: true, disableIndexing: !enableFileIndexing)
        var lastPercent = -1
        let rc: Int32 = NTFSLog.with({ level, msg in
            if level & NTFSLog.progress != 0 {
                // "Initializing device with zeroes:  42%" / "\b\b\b\b 43%": the full format's FCC_PROGRESS
                let digits = msg.reversed().drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
                if let p = Double(String(digits.reversed())) {
                    let i = Int(p)
                    if i != lastPercent { progress.formatPercent(i); lastPercent = i }
                }
                return
            }
            let s = msg.trimmingCharacters(in: .whitespacesAndNewlines)
            if level & NTFSLog.verbose != 0 {
                // mkntfs' stages ("Creating $MFT (mft record 0)", …) are FormatEx' FCC_STRUCTURE_PROGRESS
                if s.hasPrefix("Creating $") || s.hasPrefix("Creating root") { progress.structureStep() }
                return
            }
            let shown = NTFSLog.quiet | NTFSLog.info | NTFSLog.warning | NTFSLog.error | NTFSLog.perror | NTFSLog.critical
            if level & shown != 0 && !s.isEmpty && !s.contains("Have a nice day") { e.log(s) }
        }) {
            var cargs = args.map { strdup($0) }
            defer { cargs.forEach { free($0) } }
            return mr_mkntfs(Int32(cargs.count), &cargs)
        }
        guard rc == 0 else {
            throw FSErr.fail(RufusError.rufus(RufusError.genFailure), "mkntfs failed (\(rc))", e)
        }
    }
}

// MARK: - VolumeWriter

/// The Windows error code a failed EnableVolumeCompression() leaves (GetLastError()).
struct NTFSCompressionError: Error { let code: UInt32 }

/// Writes files into an (unmounted) NTFS partition through libntfs-3g: no FUSE, no kernel extension.

final class NTFSVolumeWriter: VolumeWriter, DOSAttributesVolume {
    private var vol: OpaquePointer?
    let device: String
    private let e: RufusEmitter?

    // FILE_ATTRIBUTE_*
    static let hidden: UInt32 = 0x02

    init(device: String, readOnly: Bool, e: RufusEmitter? = nil) throws {
        self.device = device
        self.e = e
        // ntfs.sys writes Rufus' files; a failed write is retried by WriteFileWithRetry(), here at the device.
        mr_ntfs_set_write { fd, buf, count, off in
            RawDevice.retry.writeFileWithRetry(fd: fd, UnsafeRawBufferPointer(start: buf, count: Int(count)),
                                               at: UInt64(off))
        }
        // New files' group: the Mac's machine SID, as Windows uses the PC's
        let sid = MachineIdentity.machineSID
        mr_ntfs_set_machine_sid(sid[0], sid[1], sid[2])
        let v: OpaquePointer? = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_mount(device, readOnly ? 1 : 0) }
        guard let v else { throw IOErr.errno("NTFS mount \(device)") }
        vol = v
    }

    deinit { if let v = vol { _ = mr_ntfs_umount(v) } }

    private func call(_ what: String, _ rel: String, _ body: () -> Int32) throws {
        let r = NTFSLog.with(NTFSLog.toLog(e), body)
        guard r == 0 else { throw IOErr.errno("\(what) \(rel)") }
    }

    fileprivate func callVolume(_ what: String, _ rel: String, _ body: (OpaquePointer?) -> Int32) throws {
        try call(what, rel) { body(vol) }
    }

    fileprivate func withVolume<T>(_ body: (OpaquePointer?) -> T) -> T { body(vol) }

    /// The NTFS writer behind v (debug builds may wrap it in a TracingVolumeWriter).
    static func of(_ v: VolumeWriter) -> NTFSVolumeWriter? {
        #if DEBUG
        if let t = v as? TracingVolumeWriter { return t.inner as? NTFSVolumeWriter }
        #endif
        return v as? NTFSVolumeWriter
    }

    static func ntfsTime(_ d: Date) -> Int64 {
        Int64(((d.timeIntervalSince1970 + 11_644_473_600) * 10_000_000).rounded())
    }

    static func label(device: String) throws -> String? {
        let w = try NTFSVolumeWriter(device: device, readOnly: true)
        defer { try? w.finish() }
        return mr_ntfs_label(w.vol).map { String(cString: $0) } ?? ""
    }

    /// The path CreateFile() opens: checked (VolumePath), with Win32 path normalisation of every component (trailing
    /// dots and spaces dropped: CreateFile("a.") opens "a"), as on FAT and exFAT.
    static func win32Path(_ rel: String, root: Bool = false) throws -> String {
        let c = VolumePath.split(try VolumePath.checked(rel, root: root)).map(FATNames.win32Component)
        // A component of dots only normalises to nothing; the FAT writers do not find such a name either
        if c.contains(where: \.isEmpty) || (!root && c.isEmpty) { throw ISOTargetError("No file name") }
        return c.joined(separator: "/")
    }

    func makeDirectory(_ rel: String) throws {
        var path = ""
        for comp in VolumePath.split(try Self.win32Path(rel, root: true)) {
            path = path.isEmpty ? comp : path + "/" + comp
            if mr_ntfs_exists(vol, path) == 0 {
                try call("mkdir", path) { mr_ntfs_mkdir(vol, path) }
            }
        }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        let rel = try Self.win32Path(rel)
        let parent = (rel as NSString).deletingLastPathComponent
        if !parent.isEmpty { try makeDirectory(parent) }
        let f: OpaquePointer? = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_create(vol, rel, size) }
        guard let f else { throw IOErr.errno("create \(rel)") }
        return NTFSFileSink(f, name: rel, e: e)
    }

    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {
        let rel = try Self.win32Path(rel)
        try call("set times", rel) {
            mr_ntfs_set_times(vol, rel, created.map(NTFSVolumeWriter.ntfsTime) ?? -1,
                              modified.map(NTFSVolumeWriter.ntfsTime) ?? -1, accessed.map(NTFSVolumeWriter.ntfsTime) ?? -1)
        }
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {
        let rel = try Self.win32Path(rel)
        try call("set attributes", rel) {
            mr_ntfs_set_attributes(vol, rel, hidden ? NTFSVolumeWriter.hidden : 0, hidden ? 0 : NTFSVolumeWriter.hidden)
        }
    }

    /// CreateFile(..., attributes, ...) on NTFS: the read-only, hidden and system bits are added to what the new file has,
    /// in its standard information, its index entry and (as ntfs.sys records them at creation) its file name.
    func setDOSAttributes(_ rel: String, _ attributes: UInt8) throws {
        let rel = try Self.win32Path(rel)
        try call("set attributes", rel) { mr_ntfs_set_create_attributes(vol, rel, UInt32(attributes & 0x07)) }
    }

    func attributes(_ rel: String) -> UInt32? {
        guard let rel = try? Self.win32Path(rel) else { return nil }
        var a: UInt32 = 0
        return mr_ntfs_get_attributes(vol, rel, &a) == 0 ? a : nil
    }

    func exists(_ rel: String) -> Bool {
        guard let rel = try? Self.win32Path(rel, root: true) else { return false }
        return NTFSLog.with({ _, _ in }) { mr_ntfs_exists(vol, rel) == 1 }
    }

    /// EnableVolumeCompression(volume, COMPRESSION_FORMAT_DEFAULT): compress what is created on the volume.
    /// Throws the Windows error FSCTL_SET_COMPRESSION returns (ERROR_INVALID_FUNCTION for clusters over 4 KB).
    func enableCompression() throws {
        let r = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_enable_compression(vol) }
        guard r == 0 else {
            throw errno == EOPNOTSUPP ? NTFSCompressionError(code: 1) : NTFSCompressionError(code: RufusError.genFailure)
        }
    }

    /// compact.exe /u on one file: true if it was compressed.
    func uncompress(_ rel: String) throws -> Bool {
        let rel = try Self.win32Path(rel)
        let r = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_uncompress(vol, rel) }
        guard r >= 0 else { throw IOErr.errno("uncompress \(rel)") }
        return r == 1
    }

    func list(_ rel: String) throws -> [(name: String, isDir: Bool)] {
        final class Box { var items: [(name: String, isDir: Bool)] = [] }
        let box = Box()
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let rel = try Self.win32Path(rel, root: true)
        try call("list", rel) {
            mr_ntfs_list(vol, rel, { ctx, name, isDir in
                guard let ctx, let name else { return 0 }
                Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().items.append((String(cString: name), isDir != 0))
                return 0
            }, ctx)
        }
        return box.items
    }

    func remove(_ rel: String) throws {
        let rel = try Self.win32Path(rel)
        if let a = attributes(rel), a & 0x10 != 0 {
            for c in try list(rel) { try remove(rel + "/" + c.name) }
        }
        try call("remove", rel) { mr_ntfs_unlink(vol, rel) }
    }

    func rename(_ from: String, _ to: String) throws {
        let from = try Self.win32Path(from), to = try Self.win32Path(to)
        let parent = (to as NSString).deletingLastPathComponent
        if !parent.isEmpty { try makeDirectory(parent) }
        try call("rename", from) { mr_ntfs_rename(vol, from, to) }
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let rel = try Self.win32Path(rel)
        guard exists(rel) else { return false }
        guard let f = mr_ntfs_open(vol, rel) else { throw IOErr.errno("open \(rel)") }
        defer { _ = mr_ntfs_close(f) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 8 << 20, alignment: 4096)
        defer { buf.deallocate() }
        while true {
            let n = mr_ntfs_read(f, buf.baseAddress, Int64(buf.count))
            guard n >= 0 else { throw IOErr.errno("read \(rel)") }
            if n == 0 { break }
            try body(UnsafeRawBufferPointer(rebasing: buf[0..<Int(n)]))
        }
        return true
    }

    /// ntfs_umount(): flushes everything and marks the volume clean.
    func finish() throws {
        guard let v = vol else { return }
        vol = nil
        let r = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_umount(v) }
        guard r == 0 else { throw IOErr.errno("NTFS unmount \(device)") }
    }
}

final class NTFSFileSink: FileSink {
    private var f: OpaquePointer?
    let name: String
    private let e: RufusEmitter?

    init(_ f: OpaquePointer, name: String, e: RufusEmitter?) { self.f = f; self.name = name; self.e = e }
    deinit { if let f { _ = mr_ntfs_close(f) } }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard let f, data.count > 0 else { return }
        let n = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_write(f, data.baseAddress, Int64(data.count)) }
        guard n == Int64(data.count) else { throw IOErr.errno("write \(name)") }
    }

    func close() throws {
        guard let h = f else { return }
        f = nil
        let r = NTFSLog.with(NTFSLog.toLog(e)) { mr_ntfs_close(h) }
        guard r == 0 else { throw IOErr.errno("close \(name)") }
    }
}

// MARK: - NTFS fixup

/// format.c CheckDisk() ("NTFS Fixup", run after an ISO was extracted to NTFS). Chkdsk does not exist on macOS;
/// instead: a chkdsk-like pass over the volume with libntfs-3g (every MFT record's runlists against $Bitmap,
/// every name against its parent index, $MFTMirr, dirty flag), then a read-only mount by macOS' own NTFS driver as
/// an independent reader. Read-only like Rufus' Chkdsk(…, CorrectErrors = FALSE, …): nothing is changed. Like Rufus,
/// problems are logged ("Error while checking disk", FCC_DONE(FALSE)) and never fail the operation.
struct NTFSFixup {
    let e: RufusEmitter

    @discardableResult
    func run(device: String, mountCheck: Bool = true) -> Bool {
        e.infoDebug("MSG_223")
        guard TargetIdentity.stillTarget(device) else { return false }
        var res = mr_ntfs_check_result()
        final class Box { let e: RufusEmitter; var last = -1; init(_ e: RufusEmitter) { self.e = e } }
        let box = Box(e)
        let ctx = Unmanaged.passUnretained(box).toOpaque()
        let rc = NTFSLog.with(NTFSLog.toLog(e)) {
            mr_ntfs_check(device, 0, &res, { ctx, p in
                guard let ctx else { return }
                let b = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
                if p != b.last { b.last = Int(p); b.e.info("MSG_219", ["\(p)"]) }
            }, ctx)
        }
        var ok = rc == 0
        if rc != 0 {
            e.log("NTFS check failed: \(String(cString: strerror(errno)))")
        } else {
            e.log("NTFS check: \(res.records) files, \(res.clusters_used) clusters in use")
            if res.dirty != 0 { e.log("Volume is marked dirty"); ok = false }
            if res.not_in_bitmap > 0 { e.log("\(res.not_in_bitmap) clusters in use but free in $Bitmap"); ok = false }
            if res.cross_linked > 0 { e.log("\(res.cross_linked) cross-linked clusters"); ok = false }
            if res.bad_names > 0 { e.log("\(res.bad_names) file names missing from their directory index"); ok = false }
            if res.bad_records > 0 { e.log("\(res.bad_records) unreadable MFT records"); ok = false }
            if res.lost > 0 { e.log("\(res.lost) lost clusters") }
        }
        if mountCheck {
            do {
                let m = try MountedVolumeWriter(device: device, readOnly: true, e: e)
                _ = MountedVolumeWriter.listTree(m.mountPoint)
                try m.finish()
                e.log("macOS mounted the NTFS volume read-only")
            } catch {
                e.log("macOS could not mount the NTFS volume read-only: \(error)")
            }
        }
        if !ok { e.log("Error while checking disk") }
        // ChkdskCallback() does not set ErrorStatus, so CheckDisk() completes either way
        e.log("NTFS Fixup completed.")
        return ok
    }
}

/// iso.c CreateSymbolicLinkU() for Rock Ridge symlinks: a Windows symbolic link (IO_REPARSE_TAG_SYMLINK,
/// relative, backslash separators), which Windows, NTFS-3G and macOS' NTFS driver all present as a symlink.
extension NTFSVolumeWriter: SymlinkCapableVolume {
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {
        let rel = try Self.win32Path(rel)
        if let slash = rel.lastIndex(of: "/") { try makeDirectory(String(rel[..<slash])) }
        try callVolume("symlink", rel) { mr_ntfs_symlink($0, rel, target, isDirectory ? 1 : 0) }
    }

    /// The link target as NTFS-3G resolves it, nil if `rel` is not a symlink.
    func readLink(_ rel: String) -> String? {
        guard let p = withVolume({ mr_ntfs_readlink($0, rel) }) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}
