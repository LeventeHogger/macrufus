import Foundation
import Testing
@testable import RufusCore

/// stdio.c WriteFileWithRetry(), ms-sys write_sectors()/read_sectors() and format.c WriteDrive()'s loop: tries,
/// waits, log lines and cancel checks as in the Rufus source. Sleep() is recorded, not slept.
@Suite struct WriteRetryTests {
    final class Run {
        var lines: [String] = []
        var sleeps: [UInt32] = []
        var tries = 0
        var cancelAfterTry: Int?
        /// what pwrite does on try n (1-based): bytes written, or -errno
        var outcome: (Int) -> Int = { _ in -Int(EIO) }

        var retry: WriteRetry {
            WriteRetry(log: { self.lines.append($0) },
                       cancelled: { self.cancelAfterTry.map { self.tries >= $0 } ?? false },
                       sleep: { self.sleeps.append($0) },
                       pwrite: { _, _, _, _ in
                           self.tries += 1
                           let r = self.outcome(self.tries)
                           if r < 0 { errno = Int32(-r); return -1 }
                           return r
                       })
        }
    }

    private static let buf = [UInt8](repeating: 0xAA, count: 1024)
    private static func err(_ e: Int32) -> String { String(cString: strerror(e)) }

    /// WRITE_RETRIES tries of the whole buffer, "Retrying in 5 seconds..." and Sleep(WRITE_TIMEOUT) between them,
    /// none after the last one; GetLastError() of the last try.
    @Test func retriesFourTimes() {
        let r = Run()
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == EIO && r.tries == 4)
        #expect(r.sleeps == [5000, 5000, 5000])
        let error = "Write error \(Self.err(EIO))"
        let lines: [String] = Array(repeating: [error, "Retrying in 5 seconds..."], count: 3).flatMap { $0 } + [error]
        #expect(r.lines == lines)
    }

    @Test func succeedsOnALaterTry() {
        let r = Run()
        r.outcome = { $0 == 3 ? 1024 : -Int(ETIMEDOUT) }
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 4096) }
        #expect(e == 0 && r.tries == 3 && r.sleeps == [5000, 5000])
        #expect(r.lines == Array(repeating: ["Write error \(Self.err(ETIMEDOUT))", "Retrying in 5 seconds..."], count: 2).flatMap { $0 })
    }

    /// ERROR_DISK_FULL: no retry.
    @Test func diskFullStopsAtOnce() {
        let r = Run()
        r.outcome = { _ in -Int(ENOSPC) }
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == ENOSPC && r.tries == 1 && r.sleeps.isEmpty)
        #expect(r.lines == ["Write error \(Self.err(ENOSPC))"])
    }

    /// A short write is logged and retried; the result is ERROR_WRITE_FAULT.
    @Test func shortWrites() {
        let r = Run()
        r.outcome = { _ in 512 }
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == EIO && r.tries == 4 && r.sleeps == [5000, 5000, 5000])
        #expect(r.lines == Array(repeating: ["Wrote 512 bytes but requested 1024", "Retrying in 5 seconds..."], count: 3).flatMap { $0 }
                + ["Wrote 512 bytes but requested 1024"])
    }

    /// The loop condition checks ErrorStatus: once cancelled nothing is written, not even a first try.
    @Test func cancelledBeforeTheFirstTry() {
        let r = Run()
        r.cancelAfterTry = 0
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == ECANCELED && r.tries == 0 && r.lines.isEmpty && r.sleeps.isEmpty)
    }

    /// A write error checks ErrorStatus too: no "Retrying" line and no wait after it once cancelled.
    @Test func cancelledAfterAWriteError() {
        let r = Run()
        r.cancelAfterTry = 2
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == EIO && r.tries == 2 && r.sleeps == [5000])
        #expect(r.lines == ["Write error \(Self.err(EIO))", "Retrying in 5 seconds...", "Write error \(Self.err(EIO))"])
    }

    /// A short write does not check ErrorStatus: the wait still comes, the loop condition then stops.
    @Test func cancelledAfterAShortWrite() {
        let r = Run()
        r.cancelAfterTry = 1
        r.outcome = { _ in 0 }
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0) }
        #expect(e == EIO && r.tries == 1 && r.sleeps == [5000])
        #expect(r.lines == ["Wrote 0 bytes but requested 1024", "Retrying in 5 seconds..."])
    }

    /// nNumRetries 0 means one try.
    @Test func zeroRetriesIsOneTry() {
        let r = Run()
        let e = Self.buf.withUnsafeBytes { r.retry.writeFileWithRetry(fd: 3, $0, at: 0, retries: 0) }
        #expect(e == EIO && r.tries == 1 && r.sleeps.isEmpty)
    }

    /// The real pwrite(): a descriptor open read-only fails with EBADF on every try.
    @Test func realDescriptor() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("w.img").path
        FileManager.default.createFile(atPath: p, contents: Data(count: 4096))
        var lines: [String] = [], sleeps: [UInt32] = []
        let retry = WriteRetry(log: { lines.append($0) }, cancelled: { false }, sleep: { sleeps.append($0) })
        let ro = open(p, O_RDONLY)
        let e = Self.buf.withUnsafeBytes { retry.writeFileWithRetry(fd: ro, $0, at: 512) }
        close(ro)
        #expect(e == EBADF && sleeps == [5000, 5000, 5000] && lines.count == 7)
        let rw = open(p, O_RDWR)
        let ok = Self.buf.withUnsafeBytes { retry.writeFileWithRetry(fd: rw, $0, at: 512) }
        close(rw)
        let d = FileManager.default.contents(atPath: p)!
        #expect(ok == 0 && lines.count == 7 && d[512..<1536].allSatisfy { $0 == 0xAA } && d[0..<512].allSatisfy { $0 == 0 })
    }

    /// write_sectors(): WriteFileWithRetry()'s lines, then its own two.
    @Test func writeSectorsLines() {
        let r = Run()
        r.outcome = { _ in -Int(ENOSPC) }
        let e = Self.buf.withUnsafeBytes { r.retry.writeSectors(fd: 3, sectorSize: 512, startSector: 0x40, $0) }
        #expect(e == ENOSPC)
        #expect(r.lines == ["Write error \(Self.err(ENOSPC))", "write_sectors: Write error \(Self.err(ENOSPC))",
                            "  StartSector: 0x00000040, nSectors: 0x2, SectorSize: 0x200"])
    }

    /// read_sectors(): the bytes read, and its three lines when short (EOF: no error text).
    @Test func readSectorsShort() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("r.img").path
        FileManager.default.createFile(atPath: p, contents: Data(repeating: 7, count: 1536))
        let fd = open(p, O_RDONLY)
        defer { close(fd) }
        var lines: [String] = []
        let retry = WriteRetry(log: { lines.append($0) }, cancelled: { false })
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 1024, alignment: 16)
        defer { buf.deallocate() }
        #expect(retry.readSectors(fd: fd, sectorSize: 512, startSector: 0, into: buf) == 1024 && lines.isEmpty)
        #expect(retry.readSectors(fd: fd, sectorSize: 512, startSector: 2, into: buf) == 512)
        #expect(lines == ["read_sectors: Read error ", "  Read: 512, Expected: 1024",
                          "  StartSector: 0x00000002, nSectors: 0x2, SectorSize: 0x200"])
    }

    /// format.c WriteDrive(): its own lines, WRITE_TIMEOUT then 200 ms between tries, nothing after the last one,
    /// no full-disk shortcut.
    @Test func writeDriveLoop() {
        let r = Run()
        r.outcome = { _ in -Int(ENOSPC) }
        let res = Self.buf.withUnsafeBytes { r.retry.writeDrive(fd: 3, $0, at: 65536 * 512, sectorSize: 512) }
        #expect(res == .writeFault && r.tries == 4)
        #expect(r.sleeps == [5000, 200, 5000, 200, 5000, 200])
        let error = "\nWrite error at sector 65536: \(Self.err(ENOSPC))"
        let lines: [String] = Array(repeating: [error, "Retrying in 5 seconds..."], count: 3).flatMap { $0 } + [error]
        #expect(r.lines == lines)
    }

    @Test func writeDriveShortWriteThenSuccess() {
        let r = Run()
        r.outcome = { $0 == 1 ? 512 : 1024 }
        let res = Self.buf.withUnsafeBytes { r.retry.writeDrive(fd: 3, $0, at: 0, sectorSize: 512) }
        #expect(res == .written && r.tries == 2 && r.sleeps == [5000, 200])
        #expect(r.lines == ["\nWrite error: Wrote 512 bytes, expected 1024 bytes", "Retrying in 5 seconds..."])
    }

    /// CHECK_FOR_USER_CANCEL before every try, the first one included.
    @Test func writeDriveCancel() {
        let r = Run()
        r.cancelAfterTry = 1
        let res = Self.buf.withUnsafeBytes { r.retry.writeDrive(fd: 3, $0, at: 0, sectorSize: 512) }
        #expect(res == .cancelled && r.tries == 1 && r.sleeps == [5000, 200])
    }

    /// WriteDrive()'s compressed branch: bled's gunzip ends with a 0-byte write when the data ends on its window (the
    /// 256 KB buffer). _write() takes that on Windows; a macOS raw device fails it with EINVAL, so every .gz image
    /// sized in whole 256 KB failed after writing all of its data.
    @Test func gzipEndingOnTheWindowWritesNothingAtTheEnd() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data((0..<(512 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) })
        let raw = dir.appendingPathComponent("d.img"), out = dir.appendingPathComponent("out.bin")
        try data.write(to: raw)
        let gz = Process()
        gz.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gz.arguments = ["-k", raw.path]
        try gz.run(); gz.waitUntilExit()
        let src = open(raw.path + ".gz", O_RDONLY), dst = open(out.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        defer { close(src); close(dst) }
        var sizes: [Int] = []
        Bled.deviceWrite = { fd, buf, n in
            sizes.append(n)
            if n == 0 { errno = EINVAL; return -1 }      // what /dev/rdiskN does
            return write(fd, buf, n)
        }
        defer { Bled.deviceWrite = { write($0, $1, $2) } }
        var lines: [String] = []
        let r = Bled.uncompress(srcFD: src, dstFD: dst, type: Bled.gzip, sectorSize: 512, progress: { _ in },
                                isCancelled: { false }, log: { lines.append($0) })
        #expect(r == Int64(data.count), "\(lines)")
        #expect(!sizes.contains(0))
        #expect(try Data(contentsOf: out) == data)
    }
}
