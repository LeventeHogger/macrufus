import Foundation
import CWimlib

/// The in-process wimlib (Sources/CWimlib), as Rufus uses it (vhd.c, wue.c): open, extract, update, split and
/// apply images, including straight onto an NTFS volume through libntfs-3g (WIMLIB_EXTRACT_FLAG_NTFS).
/// Paths inside an image use '/' (the UNIX build of wimlib).
public final class WimFile {
    public typealias Progress = (wimlib_progress_msg, UnsafeMutablePointer<wimlib_progress_info>) -> wimlib_progress_status

    let wim: OpaquePointer
    public let path: String
    private var progressBox: ProgressBox?

    /// wimlib_global_init(0) + wimlib_set_print_errors(true), once per process. wimlib's error messages go to
    /// `WimFile.errorLog` (the helper sends them to the Rufus log) instead of stderr.
    /// MacRufus deviation: WIMLIB_INIT_FLAG_DEFAULT_CASE_INSENSITIVE, the default of wimlib's Windows build that Rufus
    /// uses: paths such as "Windows/System32/config/SYSTEM" are looked up case-insensitively, as on Windows.
    nonisolated(unsafe) public static var errorLog: ((String) -> Void)?
    private static let initialized: Bool = {
        _ = wimlib_global_init(Int32(WIMLIB_INIT_FLAG_DEFAULT_CASE_INSENSITIVE))
        wimlib_set_print_errors(true)
        if let fp = funopen(nil, nil, { _, buf, len in
            if let buf, len > 0 {
                let s = String(decoding: UnsafeRawBufferPointer(start: buf, count: Int(len)), as: UTF8.self)
                for l in s.split(separator: "\n") where !l.isEmpty { WimFile.errorLog?(String(l)) }
            }
            return len
        }, nil, nil) {
            setvbuf(fp, nil, _IOLBF, 4096)
            _ = wimlib_set_error_file(fp)
        }
        mr_wim_set_resolver(isoResolver)
        return true
    }()

    /// Rufus' wimlib patch (wim.c open_iso_wim_file()): "image|path" names a WIM inside an ISO image, read with
    /// libcdio (UDF first, then ISO9660, multi-extent files included) instead of through a mount of the image.
    private final class ISOWimSource {
        let reader: ISOFileReader
        let lock = NSLock()
        init(_ r: ISOFileReader) { reader = r }
    }

    private static let isoResolver: mr_wim_resolver = { name, src in
        guard let name, let src else { return 1 }
        let s = String(cString: name)
        guard let bar = s.firstIndex(of: "|") else { return 1 }
        let image = String(s[..<bar]), inside = String(s[s.index(after: bar)...])
        guard !image.isEmpty, !inside.isEmpty, let r = ISOFileReader(image: image, path: inside, mask: ISOExtension.all) else {
            return 1
        }
        src.pointee.ctx = Unmanaged.passRetained(ISOWimSource(r)).toOpaque()
        src.pointee.size = r.size
        src.pointee.pread = { ctx, buf, count, offset in
            guard let ctx, let buf else { return -1 }
            let box = Unmanaged<ISOWimSource>.fromOpaque(ctx).takeUnretainedValue()
            box.lock.lock(); defer { box.lock.unlock() }
            guard let d = box.reader.read(offset: offset, count: min(count, 1 << 24)) else { return -1 }
            d.copyBytes(to: buf.assumingMemoryBound(to: UInt8.self), count: d.count)
            return d.count
        }
        src.pointee.close = { ctx in
            if let ctx { Unmanaged<ISOWimSource>.fromOpaque(ctx).release() }
        }
        return 0
    }

    /// wimlib_open_wim(). `write` = WIMLIB_OPEN_FLAG_WRITE_ACCESS. `path` may be "image|path inside the ISO".
    public init(_ path: String, write: Bool = false) throws {
        _ = Self.initialized
        var w: OpaquePointer?
        let r = wimlib_open_wim(path, write ? WIMLIB_OPEN_FLAG_WRITE_ACCESS : 0, &w)
        guard r == 0, let w else { throw WimError(code: r) }
        wim = w
        self.path = path
    }

    deinit { wimlib_free(wim) }

    public var info: wimlib_wim_info {
        var i = wimlib_wim_info()
        _ = wimlib_get_wim_info(wim, &i)
        return i
    }
    public var imageCount: Int { Int(info.image_count) }

    /// wimlib_resolve_image(): the image number for a name or number, 0 (WIMLIB_NO_IMAGE) if there is none.
    public func resolveImage(_ nameOrNumber: String) -> Int { Int(wimlib_resolve_image(wim, nameOrNumber)) }

    /// wimlib_register_progress_function()
    public func setProgress(_ fn: Progress?) {
        progressBox = fn.map { ProgressBox($0) }
        guard let box = progressBox else { wimlib_register_progress_function(wim, nil, nil); return }
        wimlib_register_progress_function(wim, { msg, info, ctx in
            guard let ctx, let info else { return WIMLIB_PROGRESS_STATUS_CONTINUE }
            return Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().fn(msg, info)
        }, Unmanaged.passUnretained(box).toOpaque())
    }

    /// wimlib_extract_paths()
    public func extractPaths(image: Int, target: String, paths: [String], flags: Int32) throws {
        var cs = paths.map { strdup($0) }
        defer { cs.forEach { free($0) } }
        let r = cs.withUnsafeMutableBufferPointer { b -> Int32 in
            b.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: b.count) {
                wimlib_extract_paths(wim, Int32(image), target, $0, b.count, flags)
            }
        }
        guard r == 0 else { throw WimError(code: r) }
    }

    /// wimlib_extract_image(); `target` is a directory, or an NTFS volume (device) with WIMLIB_EXTRACT_FLAG_NTFS.
    public func extractImage(image: Int, target: String, flags: Int32) throws {
        let r = wimlib_extract_image(wim, Int32(image), target, flags)
        guard r == 0 else { throw WimError(code: r) }
    }

    /// wimlib_update_image() with WIMLIB_UPDATE_OP_ADD commands: (file system source, path in the image).
    public func addFiles(image: Int, _ adds: [(source: String, target: String)], flags: Int32 = 0) throws {
        var owned: [UnsafeMutablePointer<CChar>?] = []
        defer { owned.forEach { free($0) } }
        var cmds: [wimlib_update_command] = adds.map { a in
            var c = wimlib_update_command()
            c.op = WIMLIB_UPDATE_OP_ADD
            let s = strdup(a.source), t = strdup(a.target)
            owned += [s, t]
            c.add = wimlib_add_command(fs_source_path: s, wim_target_path: t, config_file: nil, add_flags: 0)
            return c
        }
        let r = wimlib_update_image(wim, Int32(image), &cmds, cmds.count, flags)
        guard r == 0 else { throw WimError(code: r) }
    }

    /// wimlib_overwrite()
    public func overwrite(flags: Int32, threads: UInt32 = 0) throws {
        let r = wimlib_overwrite(wim, flags, threads)
        guard r == 0 else { throw WimError(code: r) }
    }

    /// wimlib_split()
    public func split(to swmName: String, partSize: UInt64, flags: Int32) throws {
        let r = wimlib_split(wim, swmName, partSize, flags)
        guard r == 0 else { throw WimError(code: r) }
    }

    private final class ProgressBox {
        let fn: Progress
        init(_ fn: @escaping Progress) { self.fn = fn }
    }
}

extension WimError {
    /// wimlib_get_error_string()
    public var message: String {
        guard let s = wimlib_get_error_string(wimlib_error_code(rawValue: UInt32(bitPattern: code))) else { return "Wimlib error \(code)" }
        return String(cString: s)
    }
}

/// A file wimlib extracted into a directory of ours. wimlib recreates a WIM's symbolic link reparse points as real
/// symbolic links, so the name may be a link to any file (the helper runs as root), or a directory or a device: only
/// a regular file is read, through a descriptor opened without following a link, and it is replaced (never written
/// through) by a new file renamed over the name.
public enum WimExtractedFile {
    /// Larger than any file MacRufus reads this way (a SYSTEM hive is ~10-20 MB, boot files less)
    public static let maxSize = 256 << 20

    public static func read(_ path: String, maxSize: Int = WimExtractedFile.maxSize) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ISOTargetError("Cannot read '\(path)': \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw ISOTargetError("'\(path)' is not a file") }
        guard st.st_size <= off_t(maxSize) else { throw ISOTargetError("'\(path)' is too large (\(st.st_size) bytes)") }
        var d = Data(count: Int(st.st_size))
        var done = 0
        try d.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            while done < p.count {
                let n = pread(fd, p.baseAddress! + done, p.count - done, off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ISOTargetError("Cannot read '\(path)': \(n == 0 ? "short file" : String(cString: strerror(errno)))") }
                done += n
            }
        }
        return d
    }

    /// Writes `data` to a new file next to `path` (O_EXCL, so not through a link) and renames it over `path`.
    public static func replace(_ path: String, with data: Data) throws {
        var tmpl = Array((path + ".XXXXXX").utf8CString)
        let fd = tmpl.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw ISOTargetError("Cannot create a file next to '\(path)': \(String(cString: strerror(errno)))") }
        let tmp = String(cString: tmpl)
        var ok = false
        defer { if !ok { unlink(tmp) } }
        do {
            defer { close(fd) }
            var done = 0
            try data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                while done < p.count {
                    let n = write(fd, p.baseAddress! + done, p.count - done)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw ISOTargetError("Cannot write '\(tmp)': \(String(cString: strerror(errno)))") }
                    done += n
                }
            }
            guard fchmod(fd, 0o644) == 0 else { throw ISOTargetError("Cannot write '\(tmp)': \(String(cString: strerror(errno)))") }
        }
        guard rename(tmp, path) == 0 else { throw ISOTargetError("Cannot replace '\(path)': \(String(cString: strerror(errno)))") }
        ok = true
    }
}

/// WIMLIB_* flags Rufus uses (wimlib.h)
public enum WimFlags {
    public static let extractNTFS = Int32(WIMLIB_EXTRACT_FLAG_NTFS)
    public static let extractNoACLs = Int32(WIMLIB_EXTRACT_FLAG_NO_ACLS)
    public static let extractNoPreserveDirStructure = Int32(WIMLIB_EXTRACT_FLAG_NO_PRESERVE_DIR_STRUCTURE)
    public static let writeFsync = Int32(WIMLIB_WRITE_FLAG_FSYNC)
    public static let writeUnsafeCompact = Int32(WIMLIB_WRITE_FLAG_UNSAFE_COMPACT)
}
