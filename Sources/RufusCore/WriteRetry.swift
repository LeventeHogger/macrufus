import Foundation

/// Rufus' write retries on a file descriptor, for every Swift caller (the C ms-sys has its own copy of
/// WriteFileWithRetry() in CMsSys/file.c):
/// - stdio.c WriteFileWithRetry(), and ms-sys file.c write_sectors() / read_sectors() on top of it;
/// - format.c WriteDrive()'s own loop around WriteFile().
/// WindowsErrorString() is rendered as strerror(), as in the rest of the port.
public struct WriteRetry {
    public static let writeRetries = 4                 // WRITE_RETRIES (rufus.h)
    public static let writeTimeout: UInt32 = 5000      // WRITE_TIMEOUT (rufus.h), in ms

    /// uprintf()
    public var log: (String) -> Void
    /// HRESULT_CODE(ErrorStatus) == ERROR_CANCELLED
    public var cancelled: () -> Bool
    /// Sleep(ms)
    public var sleep: (UInt32) -> Void
    /// WriteFile() at an offset (WriteFileWithRetry() takes it from the file pointer, for every try)
    public var pwrite: (Int32, UnsafeRawPointer, Int, off_t) -> Int

    public init(log: @escaping (String) -> Void, cancelled: @escaping () -> Bool,
                sleep: @escaping (UInt32) -> Void = { usleep($0 * 1000) },
                pwrite: @escaping (Int32, UnsafeRawPointer, Int, off_t) -> Int = { Darwin.pwrite($0, $1, $2, $3) }) {
        self.log = log; self.cancelled = cancelled; self.sleep = sleep; self.pwrite = pwrite
    }

    /// WriteFileWithRetry() (stdio.c): up to `retries` tries of the whole buffer, WRITE_TIMEOUT apart, no retry when
    /// the disk is full, no (further) try once the user cancelled. Returns 0, or the errno of the last try
    /// (GetLastError()): EIO (ERROR_WRITE_FAULT) after a short write, ECANCELED when cancelled before the first try.
    public func writeFileWithRetry(fd: Int32, _ buf: UnsafeRawBufferPointer, at offset: UInt64,
                                   retries: Int = WriteRetry.writeRetries) -> Int32 {
        let tries = max(retries, 1)
        var err = ECANCELED
        var nTry = 1
        while nTry <= tries && !cancelled() {
            let n = buf.isEmpty ? 0 : pwrite(fd, buf.baseAddress!, buf.count, off_t(offset))
            if n >= 0 {
                if n == buf.count { return 0 }
                // NB: Rufus' "WARNING: Possible short write" (large drives returning 0, github #787) is a Windows case
                log("Wrote \(n) bytes but requested \(buf.count)")
                err = EIO
            } else {
                err = errno
                log("Write error \(String(cString: strerror(err)))")
                if err == ENOSPC || cancelled() { break }      // ERROR_DISK_FULL
            }
            if nTry < tries {
                log("Retrying in \(WriteRetry.writeTimeout / 1000) seconds...")
                sleep(WriteRetry.writeTimeout)
            }
            nTry += 1
        }
        return err
    }

    /// ms-sys write_sectors(): WriteFileWithRetry() of nSectors from startSector. Returns 0 or its error, logged here
    /// too.
    public func writeSectors(fd: Int32, sectorSize: UInt64, startSector: UInt64, _ buf: UnsafeRawBufferPointer) -> Int32 {
        let nSectors = UInt64(buf.count) / sectorSize
        guard UInt64(buf.count) <= 0xFFFF_FFFF else {
            log("write_sectors: nSectors x SectorSize is too big")
            return EINVAL
        }
        let err = writeFileWithRetry(fd: fd, buf, at: startSector * sectorSize)
        if err != 0 {
            log("write_sectors: Write error \(String(cString: strerror(err)))")
            log(String(format: "  StartSector: 0x%08llx, nSectors: 0x%llx, SectorSize: 0x%llx", startSector, nSectors, sectorSize))
        }
        return err
    }

    /// ms-sys read_sectors(): the number of bytes read, with its log lines when that is short of the buffer.
    public func readSectors(fd: Int32, sectorSize: UInt64, startSector: UInt64, into buf: UnsafeMutableRawBufferPointer) -> Int64 {
        let nSectors = UInt64(buf.count) / sectorSize
        guard UInt64(buf.count) <= 0xFFFF_FFFF else {
            log("read_sectors: nSectors x SectorSize is too big")
            return -1
        }
        var done = 0
        while done < buf.count {
            let n = Darwin.pread(fd, buf.baseAddress! + done, buf.count - done, off_t(startSector * sectorSize) + off_t(done))
            if n <= 0 {
                log("read_sectors: Read error \(n < 0 ? String(cString: strerror(errno)) : "")")
                log("  Read: \(done), Expected: \(buf.count)")
                log(String(format: "  StartSector: 0x%08llx, nSectors: 0x%llx, SectorSize: 0x%llx", startSector, nSectors, sectorSize))
                break
            }
            done += n
        }
        return Int64(done)
    }

    public enum DriveWrite: Equatable { case written, cancelled, writeFault }

    /// format.c WriteDrive()'s loop around WriteFile() (not WriteFileWithRetry()): CHECK_FOR_USER_CANCEL before each
    /// try, WRITE_TIMEOUT then 200 ms between tries, no full-disk case; ERROR_WRITE_FAULT after the last try.
    public func writeDrive(fd: Int32, _ buf: UnsafeRawBufferPointer, at offset: UInt64, sectorSize: UInt64) -> DriveWrite {
        for i in 1...WriteRetry.writeRetries {
            if cancelled() { return .cancelled }
            let n = pwrite(fd, buf.baseAddress!, buf.count, off_t(offset))
            let err = errno
            if n == buf.count { return .written }
            if n >= 0 { log("\nWrite error: Wrote \(n) bytes, expected \(buf.count) bytes") }
            else { log("\nWrite error at sector \(offset / sectorSize): \(String(cString: strerror(err)))") }
            if i < WriteRetry.writeRetries {
                log("Retrying in \(WriteRetry.writeTimeout / 1000) seconds...")
                sleep(WriteRetry.writeTimeout)
            } else {
                return .writeFault
            }
            sleep(200)
        }
        return .writeFault
    }
}
