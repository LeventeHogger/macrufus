import Foundation
import RufusCore

// <sys/disk.h> ioctls (not imported into Swift)
private let DKIOCGETBLOCKSIZE: UInt = 0x40046418      // _IOR('d', 24, uint32_t)
private let DKIOCGETBLOCKCOUNT: UInt = 0x40086419     // _IOR('d', 25, uint64_t)
private let DKIOCSYNCHRONIZECACHE: UInt = 0x20006416  // _IO('d', 22)

struct IOErr: Error, CustomStringConvertible, ErrnoCarrying {
    let description: String
    /// The errno of a failed system call (errno()), nil for the writers' own errors
    var errnoCode: Int32? = nil
    init(_ s: String) { description = s }
    static func errno(_ what: String) -> IOErr {
        let e = Foundation.errno
        var x = IOErr("\(what): \(String(cString: strerror(e)))")
        x.errnoCode = e
        return x
    }
}

/// Arithmetic on values read from a drive or an image: nil on overflow instead of a trap.
enum Checked {
    static func mul(_ a: UInt64, _ b: UInt64) -> UInt64? {
        let (r, o) = a.multipliedReportingOverflow(by: b)
        return o ? nil : r
    }
    static func add(_ a: UInt64, _ b: UInt64) -> UInt64? {
        let (r, o) = a.addingReportingOverflow(b)
        return o ? nil : r
    }
}

/// Unbuffered access to /dev/rdiskN (or a partition). All I/O is sector aligned.
final class RawDevice {
    let path: String
    private(set) var fd: Int32
    private(set) var sectorSize: UInt64
    let size: UInt64

    init(_ path: String, write: Bool) throws {
        self.path = path
        fd = try RawDevice.openNode(path, write: write)
        var bs: UInt32 = 0, count: UInt64 = 0
        guard ioctl(fd, DKIOCGETBLOCKSIZE, &bs) == 0, ioctl(fd, DKIOCGETBLOCKCOUNT, &count) == 0 else {
            Darwin.close(fd); throw IOErr.errno("Cannot get the device size of \(path)")
        }
        sectorSize = UInt64(bs)
        size = UInt64(bs) * count
        #if DEBUG
        if let s = Self.debugSectorSize, s > sectorSize, s % sectorSize == 0, size % s == 0 {
            sectorSize = s
        }
        #endif
    }

    #if DEBUG
    /// MACRUFUS_DEBUG_SECTOR_SIZE=4096 (docs/TESTING.md): macOS attaches disk images with 512-byte sectors only, so a
    /// disk image stands in for a 4K-native drive: its nodes report 4096-byte sectors, and I/O a 4Kn drive refuses
    /// (an offset or a length that is not a multiple of 4096: EINVAL) fails here too.
    static let debugSectorSize: UInt64? = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_SECTOR_SIZE"].flatMap(UInt64.init)

    private func checkAlignment(_ offset: UInt64, _ count: Int) throws {
        guard let s = Self.debugSectorSize, s == sectorSize else { return }
        guard offset % s == 0 && UInt64(count) % s == 0 else {
            throw IOErr("Unaligned I/O on a \(s)-byte sector device: \(count) bytes @\(offset)")
        }
    }
    #else
    @inline(__always) private func checkAlignment(_ offset: UInt64, _ count: Int) throws {}
    #endif

    /// open(2) of a device node, through authopen when macOS refuses it with EPERM (the Removable Volumes privacy
    /// permission, see AuthOpen); uncached.
    static func openNode(_ path: String, write: Bool) throws -> Int32 {
        let flags = write ? O_RDWR : O_RDONLY
        var fd = open(path, flags | O_CLOEXEC)
        if fd < 0 && errno == EPERM {
            fd = AuthOpen.open(path, flags: flags) ?? -1
            if fd < 0 { errno = EPERM }
            if fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        }
        guard fd >= 0 else {
            if errno == EPERM {
                RufusEmitter.current?.privacy(.removableVolumes, path)
                throw IOErr(RawDevice.permissionHint(path))
            }
            throw IOErr.errno("Cannot open \(path)")
        }
        _ = fcntl(fd, F_NOCACHE, 1)
        // The node opened must still be the target TargetCheck accepted (it may have been replugged meanwhile)
        do { try TargetIdentity.verify(path, opened: fd) } catch { Darwin.close(fd); throw error }
        return fd
    }

    static func permissionHint(_ path: String) -> String {
        "Cannot open \(path): macOS denied access to the removable drive. Allow MacRufus under System Settings > "
            + "Privacy & Security > Files & Folders (Removable Volumes) or Full Disk Access, then try again."
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// Release the device now (e.g. so macOS re-reads a freshly written partition table). Idempotent;
    /// any later I/O on this object fails with EBADF.
    func close() {
        if fd >= 0 { _ = ioctl(fd, DKIOCSYNCHRONIZECACHE); Darwin.close(fd); fd = -1 }
    }

    /// WriteFileWithRetry() (stdio.c) with this run's log and cancel request.
    static var retry: WriteRetry {
        WriteRetry(log: { m in
            if let e = RufusEmitter.current { e.log(m) } else { FileHandle.standardError.write(Data((m + "\n").utf8)) }
        }, cancelled: { RufusEmitter.current?.cancelled ?? false })
    }

    /// The error of a failed WriteFileWithRetry(): WindowsErrorString(), or the cancel request that stopped it
    /// (Rufus' ErrorStatus stays ERROR_CANCELLED).
    static func writeError(_ err: Int32) -> Error {
        RufusEmitter.current?.cancelled == true ? OperationCancelled() : IOErr(String(cString: strerror(err)))
    }

    /// WriteFileWithRetry(h, …, WRITE_RETRIES): where Rufus writes to a drive, a volume or a file through it.
    func write(_ buf: UnsafeRawBufferPointer, at offset: UInt64) throws {
        try checkAlignment(offset, buf.count)
        let err = RawDevice.retry.writeFileWithRetry(fd: fd, buf, at: offset)
        if err != 0 { throw RawDevice.writeError(err) }
    }

    func write(_ data: Data, at offset: UInt64) throws {
        precondition(offset % sectorSize == 0 && UInt64(data.count) % sectorSize == 0, "unaligned write")
        try data.withUnsafeBytes { try write($0, at: offset) }
    }

    /// ms-sys write_sectors(h, sectorSize, offset / sectorSize, …): WriteFileWithRetry() and its own log lines.
    func writeSectors(_ data: Data, at offset: UInt64, sectorSize: UInt64) throws {
        precondition(offset % sectorSize == 0 && UInt64(data.count) % sectorSize == 0, "unaligned write")
        try data.withUnsafeBytes { try writeSectors($0, at: offset, sectorSize: sectorSize) }
    }

    func writeSectors(_ buf: UnsafeRawBufferPointer, at offset: UInt64, sectorSize: UInt64) throws {
        try checkAlignment(offset, buf.count)
        let err = RawDevice.retry.writeSectors(fd: fd, sectorSize: sectorSize, startSector: offset / sectorSize, buf)
        if err != 0 { throw RawDevice.writeError(err) }
    }

    /// A plain WriteFile(): one try, nothing logged. For the writes Windows makes on Rufus' behalf (FormatEx(), the
    /// file system drivers' metadata, DISM) and for MacRufus' own steps: Rufus has no retry for them.
    func writeOnce(_ buf: UnsafeRawBufferPointer, at offset: UInt64) throws {
        try checkAlignment(offset, buf.count)
        let n = buf.isEmpty ? 0 : pwrite(fd, buf.baseAddress!, buf.count, off_t(offset))
        guard n == buf.count else { throw IOErr(String(cString: strerror(n < 0 ? errno : EIO))) }
    }

    func writeOnce(_ data: Data, at offset: UInt64) throws {
        precondition(offset % sectorSize == 0 && UInt64(data.count) % sectorSize == 0, "unaligned write")
        try data.withUnsafeBytes { try writeOnce($0, at: offset) }
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        var d = Data(count: count)
        try d.withUnsafeMutableBytes { p in
            try read(into: p, at: offset)
        }
        return d
    }

    func read(into p: UnsafeMutableRawBufferPointer, at offset: UInt64) throws {
        try checkAlignment(offset, p.count)
        var done = 0
        while done < p.count {
            let n = pread(fd, p.baseAddress! + done, p.count - done, off_t(offset) + off_t(done))
            guard n > 0 else { throw n == 0 ? IOErr("Unexpected end of device @\(offset + UInt64(done))") : IOErr.errno("Read error @\(offset + UInt64(done))") }
            done += n
        }
    }


    /// Zeroes with plain writes (FormatEx()'s).
    func zero(at offset: UInt64, count: UInt64) throws {
        let chunk = Data(count: Int(min(count, 4 * MB)))
        var done: UInt64 = 0
        while done < count {
            let n = min(UInt64(chunk.count), count - done)
            try writeOnce(chunk.prefix(Int(n)), at: offset + done)
            done += n
        }
    }

    func sync() {
        fsync(fd)
        _ = ioctl(fd, DKIOCSYNCHRONIZECACHE)
    }
}
