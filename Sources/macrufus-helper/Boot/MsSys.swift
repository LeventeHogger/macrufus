import Foundation
import CMsSys
import CSyslinux

/// The FAKE_FD that Rufus passes to ms-sys as a FILE* (`_handle` = file descriptor, `_offset` = byte offset).
struct MsSysTarget {
    let fd: Int32
    var offset: UInt64 = 0

    /// set_bytes_per_sector(SelectedDrive.SectorSize) + the call with the hijacked FILE*.
    func call(sectorSize: UInt64, _ body: (UnsafeMutablePointer<FILE>) -> Int32) -> Bool {
        set_bytes_per_sector(UInt(sectorSize))
        var f = ms_sys_fd(fd, offset)
        return withUnsafeMutablePointer(to: &f) { body(ms_sys_fp($0)) } != 0
    }

    func writeData(_ position: UInt64, _ data: Data, sectorSize: UInt64) -> Bool {
        data.withUnsafeBytes { p in call(sectorSize: sectorSize) { write_data($0, position, p.baseAddress, UInt64(data.count)) } }
    }
}

/// Routes the uprintf() output of the C libraries to the current emitter.
enum BootCLog {
    nonisolated(unsafe) static var sink: ((String) -> Void)?

    static func install(_ log: @escaping (String) -> Void) {
        sink = log
        ms_sys_log = { m in if let m { BootCLog.sink?(String(cString: m)) } }
        ms_sys_cancelled = { RufusEmitter.current?.cancelled == true ? 1 : 0 }
        syslinux_log = { m in if let m { BootCLog.sink?(String(cString: m)) } }
    }
}

/// Opens a raw device node (partition or whole disk) for the ms-sys / libfat calls.
final class RawNode {
    let fd: Int32
    let path: String
    init(_ path: String, write: Bool) throws {
        self.path = path
        // Same open as RawDevice: authopen when the Removable Volumes permission refuses a plain open
        fd = try RawDevice.openNode(path, write: write)
    }
    deinit { fsync(fd); close(fd) }

    func read(_ offset: UInt64, _ count: Int) throws -> Data {
        var d = Data(count: count)
        let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        guard n == count else { throw IOErr.errno("Could not read \(count) bytes at \(offset) of \(path)") }
        return d
    }

    /// WriteFileWithRetry() (syslinux.c writes ldlinux.sys and the boot record through it)
    func write(_ data: Data, at offset: UInt64) throws {
        let err = data.withUnsafeBytes { RawDevice.retry.writeFileWithRetry(fd: fd, $0, at: offset) }
        if err != 0 { throw RawDevice.writeError(err) }
    }

    /// A plain write, one try: the FAT directory entry that SetFileAttributes() changes on Windows
    func writeOnce(_ data: Data, at offset: UInt64) throws {
        let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, off_t(offset)) }
        guard n == data.count else { throw IOErr.errno("Could not write \(data.count) bytes at \(offset) of \(path)") }
    }
}
