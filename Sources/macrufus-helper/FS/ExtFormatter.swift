import CExt2fs
import Foundation
import RufusCore

/// Routes Rufus' uprintf()/progress from the C ext2fs code to one emitter at a time.
enum ExtLog {
    private static let lock = NSLock()

    private final class Box {
        let log: (String) -> Void
        let progress: (UInt64, UInt64) -> Bool
        init(log: @escaping (String) -> Void, progress: @escaping (UInt64, UInt64) -> Bool) {
            self.log = log
            self.progress = progress
        }
    }

    static func with<T>(log: @escaping (String) -> Void, progress: @escaping (UInt64, UInt64) -> Bool = { _, _ in false },
                        _ body: () throws -> T) rethrows -> T {
        lock.lock()
        let box = Unmanaged.passRetained(Box(log: log, progress: progress))
        mr_ext_set_callbacks({ ctx, msg in
            guard let ctx, let msg else { return }
            Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().log(String(cString: msg))
        }, { ctx, cur, max in
            guard let ctx else { return 0 }
            return Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().progress(cur, max) ? 1 : 0
        }, box.toOpaque())
        defer {
            mr_ext_set_callbacks(nil, nil, nil)
            box.release()
            lock.unlock()
        }
        return try body()
    }

    static func message(_ code: Int) -> String { String(cString: mr_ext_error_message(code)) }
}

/// Port of format_ext.c FormatExtFs(), as FormatPartition() calls it.
struct ExtFormatter {
    let e: RufusEmitter

    func format(device: String, offset: UInt64, size: UInt64, sectorSize: UInt64, fs: FileSystemType,
                clusterSize: UInt32, label: String, flags: FormatFlags) throws {
        let (name, note) = FormatExtFs.effectiveName(fs)
        if let note { e.log(note) }
        e.infoDebug("MSG_222", [name])
        let progress = !flags.contains(.noProgress)
        var cFlags: UInt32 = 0
        if flags.contains(.quick) { cFlags |= UInt32(MR_EXT_FP_QUICK) }
        if flags.contains(.createPersistenceConf) { cFlags |= UInt32(MR_EXT_FP_CREATE_PERSISTENCE_CONF) }
        let e = self.e
        let status = ExtLog.with(log: { e.log($0) }, progress: { cur, max in
            if progress && max > 0 { e.progressInfo(.format, "MSG_217", cur, max, force: cur >= max) }
            return e.cancelled
        }) {
            mr_ext_format(device, clusterSize, name, label, cFlags)
        }
        if status != 0 {
            if e.cancelled { throw OperationCancelled() }
            throw RufusFailure(status, "\(name) format failed")
        }
    }
}

/// A VolumeWriter on an unmounted ext2/3/4 partition, through ext2fs (macOS has no ext driver).
final class ExtVolumeWriter: VolumeWriter {
    private var v: OpaquePointer?

    init(device: String, readOnly: Bool) throws {
        var err = 0
        v = ExtLog.with(log: { _ in }) { mr_ext_open(device, readOnly ? 1 : 0, &err) }
        if v == nil { throw IOErr("ext2fs open \(device): \(ExtLog.message(err))") }
    }

    deinit { if let v { _ = mr_ext_close(v) } }

    static func label(device: String) throws -> String? {
        var buf = [CChar](repeating: 0, count: 17)
        let r = ExtLog.with(log: { _ in }) { mr_ext_label(device, &buf) }
        if r != 0 { return nil }
        return String(cString: buf)
    }

    private func handle() throws -> OpaquePointer {
        guard let v else { throw IOErr("ext volume is closed") }
        return v
    }

    private func check(_ r: Int, _ what: String) throws {
        if r != 0 { throw IOErr("\(what): \(ExtLog.message(r))") }
    }

    private static func clean(_ rel: String, root: Bool = false) throws -> String {
        // ext has no Win32 name rules (ext volumes are written through ext2fs in Rufus too, not CreateFile())
        VolumePath.split(try VolumePath.checked(rel, root: root, win32: false)).filter { $0 != "." }.joined(separator: "/")
    }

    func makeDirectory(_ rel: String) throws {
        let v = try handle()
        var path = ""
        for part in try Self.clean(rel, root: true).split(separator: "/") {
            path += path.isEmpty ? String(part) : "/" + part
            try check(mr_ext_mkdir(v, path), "mkdir \(path)")
        }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        let path = try Self.clean(rel)
        if let slash = path.lastIndex(of: "/") { try makeDirectory(String(path[..<slash])) }
        var err = 0
        guard let f = mr_ext_create(try handle(), path, &err) else {
            throw IOErr("create \(path): \(ExtLog.message(err))")
        }
        return ExtFileSink(f: f, path: path)
    }

    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {
        func t(_ d: Date?) -> Int64 { d.map { Int64($0.timeIntervalSince1970) } ?? -1 }
        // ext2/3 have no creation time: ctime is the inode change time, so it follows the modification time
        try check(mr_ext_set_times(try handle(), try Self.clean(rel), t(accessed ?? modified), t(modified), t(modified)),
                  "times \(rel)")
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {}

    func exists(_ rel: String) -> Bool {
        guard let v, let path = try? Self.clean(rel, root: true) else { return false }
        return mr_ext_exists(v, path) != 0
    }

    func remove(_ rel: String) throws {
        let v = try handle(), path = try Self.clean(rel)
        if mr_ext_exists(v, path) == 0 { return }
        try check(mr_ext_unlink(v, path), "remove \(path)")
    }

    func rename(_ from: String, _ to: String) throws {
        try check(mr_ext_rename(try handle(), try Self.clean(from), try Self.clean(to)), "rename \(from)")
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let v = try handle()
        var err = 0
        guard let f = mr_ext_open_file(v, try Self.clean(rel), &err) else { return false }
        defer { _ = mr_ext_file_close(f) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(4 * MB), alignment: 16)
        defer { buf.deallocate() }
        while true {
            let n = mr_ext_read(f, buf.baseAddress, buf.count, &err)
            if n < 0 { throw IOErr("read \(rel): \(ExtLog.message(err))") }
            if n == 0 { return true }
            try body(UnsafeRawBufferPointer(rebasing: buf[0..<Int(n)]))
        }
    }

    func finish() throws {
        guard let v else { return }
        self.v = nil
        try check(mr_ext_close(v), "close")
    }
}

final class ExtFileSink: FileSink {
    private var f: OpaquePointer?
    let path: String
    init(f: OpaquePointer, path: String) { self.f = f; self.path = path }
    deinit { if let f { _ = mr_ext_file_close(f) } }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard let f, let base = data.baseAddress else { return }
        let r = mr_ext_write(f, base, data.count)
        if r != 0 { throw IOErr("write \(path): \(ExtLog.message(r))") }
    }

    func close() throws {
        guard let f else { return }
        self.f = nil
        let r = mr_ext_file_close(f)
        if r != 0 { throw IOErr("close \(path): \(ExtLog.message(r))") }
    }
}
