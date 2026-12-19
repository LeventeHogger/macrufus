import Foundation
import RufusCore

/// Port of format.c WriteDrive(): zero / fast-zero the drive, or write a DD image (raw, Bled-compressed,
/// VHD/VHDX). Same buffer size (32 MB), retries (4 × 5 s) and progress messages (MSG_261/286/306).
struct DriveWriter {
    static let ddBufferSize = 32 * Int(MB)        // DD_BUFFER_SIZE
    static let writeRetries = WriteRetry.writeRetries                    // WRITE_RETRIES
    static let writeTimeout: UInt32 = WriteRetry.writeTimeout * 1000     // WRITE_TIMEOUT (µs)

    let dev: RawDevice
    let job: FormatJob
    let e: RufusEmitter

    private var sector: Int { Int(dev.sectorSize) }

    /// uprint_progress(): '+' markers in the log, at most 80 per operation.
    final class LogProgress {
        var last: UInt64 = 0
        let e: RufusEmitter
        init(_ e: RufusEmitter) { self.e = e }
        func update(_ cur: UInt64, _ max: UInt64) {
            guard cur > 0, max > 0 else { last = 0; return }
            let v = UInt64(Float(cur) / Float(max) * min(80, Float(max)))
            if v > last && last < 80 {
                e.logRaw(String(repeating: "+", count: Int(min(v, 80) - last)))
                last = min(v, 80)
            }
        }
    }

    /// format.c WriteDrive()'s write loop (WriteFile(), not WriteFileWithRetry())
    private func writeWithRetries(_ p: UnsafeRawBufferPointer, at off: UInt64) throws {
        let retry = WriteRetry(log: e.log, cancelled: { e.cancelled })
        switch retry.writeDrive(fd: dev.fd, p, at: off, sectorSize: dev.sectorSize) {
        case .written: return
        case .cancelled: throw OperationCancelled()
        case .writeFault: throw RufusFailure(RufusError.rufus(RufusError.writeFault), "write fault")
        }
    }

    private func aligned(_ size: Int) -> UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: max(sector, 4096))
    }

    // MARK: Zero drive (Alt-Z / Ctrl-Alt-Z fast zeroing)

    func zeroDrive() throws {
        let fast = job.fastZeroing
        let target = dev.size
        e.log(fast ? "Fast-zeroing drive:" : "Zeroing drive:")
        let bufSize = (DriveWriter.ddBufferSize + sector - 1) / sector * sector
        let buf = aligned(bufSize); defer { buf.deallocate() }
        memset(buf.baseAddress!, fast ? 0xff : 0x00, bufSize)
        let cmp = fast ? aligned(bufSize) : nil
        defer { cmp?.deallocate() }
        let lp = LogProgress(e)
        var throttle = 0
        var wb: UInt64 = 0
        while wb < target {
            e.progressInfo(.format, fast ? "MSG_306" : "MSG_286", wb, target)
            lp.update(wb, target)
            var size = bufSize
            if wb + UInt64(size) > target { size = Int(target - wb) }
            if size % sector != 0 { size = (size + sector - 1) / sector * sector }
            if throttle > 0 {
                throttle -= 1
            } else if let cmp {
                try e.checkCancel()
                let r = pread(dev.fd, cmp.baseAddress!, size, off_t(wb))
                // MacRufus deviation: this is a failure. Rufus leaves ErrorStatus alone here (format.c:1229-1233), so
                // a drive that could not be read ends as a success.
                guard r == size else {
                    e.log("\nRead error: Could not read data for fast zeroing comparison - \(String(cString: strerror(errno)))")
                    throw RufusFailure(RufusError.rufus(RufusError.readFault), "read")
                }
                // A block is empty when all bits are either 0 (zeros) or 1 (erased flash)
                let words = cmp.baseAddress!.assumingMemoryBound(to: UInt32.self)
                let first = words[0]
                if first == 0 || first == 0xffff_ffff {
                    var i = 1
                    let n = size / 4
                    while i < n && words[i] == first { i += 1 }
                    if i >= n { wb += UInt64(size); continue }
                }
                throttle = 15
            }
            try writeWithRetries(UnsafeRawBufferPointer(rebasing: buf[0..<size]), at: wb)
            wb += UInt64(size)
        }
        e.progressInfo(.format, fast ? "MSG_306" : "MSG_286", target, target, force: true)
        e.logRaw("\n")
    }

    // MARK: DD image

    func writeImage() throws {
        guard let path = job.imagePath else { throw RufusFailure(RufusError.rufus(RufusError.openFailed), "no image") }
        let report = job.imgReport ?? ImgReport()
        let ctype = report.compressionType
        if ctype != Bled.none && ctype < Bled.max {
            try writeCompressed(path, ctype)
            if job.verify { try verifyCompressed(path, ctype) }
        } else if ctype == Bled.ffu {
            // format.c runs dism /Apply-Ffu here; MacRufus applies the image itself
            try FFUApply(dev: dev, path: path, e: e, owner: Invoker.owner(job)).run()
        } else if ctype == Bled.vhd || ctype == Bled.vhdx {
            let vd: VirtualDiskReader
            // The image and the parents its locators name are opened as the user (UserInput, which also refuses a
            // file swapped during the job); the reader keeps its own descriptor, and resolves a relative parent
            // path against the image's real path
            let o = Invoker.owner(job)
            do {
                vd = try VirtualDiskReader(path: path) { p in
                    let input = try UserInput(p, owner: o)
                    let fd = fcntl(input.fd, F_DUPFD_CLOEXEC, 0)
                    guard fd >= 0 else { throw IOErr.errno("Could not open '\(p)'") }
                    return fd
                }
            } catch {
                e.log("Could not mount '\(path)': \(error)")
                throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
            }
            let read: (UnsafeMutableRawBufferPointer, UInt64) throws -> Void = { buf, off in try vd.read(into: buf, at: off) }
            try writeRaw(size: vd.size, read: read)
            if job.verify { try verifyRaw(size: vd.size, read: read) }
        } else {
            let fd = try openImage(path)
            defer { close(fd) }
            _ = fcntl(fd, F_RDAHEAD, 1)
            var st = stat(); fstat(fd, &st)
            let read: (UnsafeMutableRawBufferPointer, UInt64) throws -> Void = { buf, off in
                var r = 0
                while r < buf.count {
                    let n = pread(fd, buf.baseAddress! + r, buf.count - r, off_t(off) + off_t(r))
                    if n == 0 { break }
                    guard n > 0 else { throw RufusFailure(RufusError.rufus(RufusError.readFault), String(cString: strerror(errno))) }
                    r += n
                }
                if r < buf.count { memset(buf.baseAddress! + r, 0, buf.count - r) }
            }
            try writeRaw(size: UInt64(st.st_size), read: read)
            if job.verify { try verifyRaw(size: UInt64(st.st_size), read: read) }
        }
    }

    /// The image, opened with the user's permissions (the helper is root, the path is the user's).
    private func openImage(_ path: String) throws -> Int32 {
        let o = Invoker.owner(job)
        do { return try UserFiles.openForReading(path, uid: o.uid, gid: o.gid) } catch {
            e.log("Could not open image '\(path)': \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), path)
        }
    }

    /// Raw branch: double buffering (the next read runs while the current buffer is written).
    private func writeRaw(size imageSize: UInt64, read: @escaping (UnsafeMutableRawBufferPointer, UInt64) throws -> Void) throws {
        let target = min(dev.size, imageSize)
        let bufSize = (DriveWriter.ddBufferSize + sector - 1) / sector * sector
        let bufs = [aligned(bufSize), aligned(bufSize)]
        defer { bufs.forEach { $0.deallocate() } }
        let lp = LogProgress(e)
        let q = DispatchQueue(label: "dd.read")
        var readError: Error?
        // The read that runs while a buffer is written: on any exit (write error, cancel) it must end before the
        // buffers are freed
        var pending = DispatchGroup()
        defer { pending.wait() }

        func startRead(_ idx: Int, _ off: UInt64, _ group: DispatchGroup) -> Int {
            let n = Int(min(UInt64(bufSize), target - off))
            group.enter()
            q.async {
                do { try read(UnsafeMutableRawBufferPointer(rebasing: bufs[idx][0..<n]), off) } catch { readError = error }
                group.leave()
            }
            return n
        }

        var wb: UInt64 = 0
        var cur = 0
        var g = DispatchGroup()
        var n = target > 0 ? startRead(cur, 0, g) : 0
        pending = g
        while wb < target {
            e.progressInfo(.format, "MSG_261", wb, target)
            lp.update(wb, target)
            g.wait()
            if let err = readError {
                e.log("\nRead error: \(err)")
                throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(err)")
            }
            // WriteFile fails unless the size is a multiple of sector size (zero padded above)
            var w = n
            if w % sector != 0 {
                let padded = (w + sector - 1) / sector * sector
                memset(bufs[cur].baseAddress! + w, 0, padded - w)
                w = padded
            }
            let next = 1 - cur
            let nextOff = wb + UInt64(n)
            let g2 = DispatchGroup()
            let nextN = nextOff < target ? startRead(next, nextOff, g2) : 0
            pending = g2
            try writeWithRetries(UnsafeRawBufferPointer(rebasing: bufs[cur][0..<w]), at: wb)
            wb = nextOff
            cur = next; n = nextN; g = g2
        }
        // The loop updates the progress once more before it ends (format.c:1359-1364)
        lp.update(wb, target)
        e.progressInfo(.format, "MSG_261", target, target, force: true)
        e.logRaw("\n")
    }

    private func writeCompressed(_ path: String, _ type: UInt8) throws {
        e.log("Writing compressed image:")
        let src = try openImage(path)
        defer { close(src) }
        guard lseek(dev.fd, 0, SEEK_SET) == 0 else {
            e.log("WARNING: Unable to rewind image position - wrong data might be copied!")
            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "seek")
        }
        let lp = LogProgress(e)
        var total: UInt64 = 0
        let r = Bled.uncompress(srcFD: src, dstFD: dev.fd, type: type, sectorSize: sector, progress: { n in
            // update_progress(): a negative value announces the total
            if n < 0 { total = UInt64(-n); e.progressInfo(.format, "MSG_261", 0, total); lp.update(0, total) }
            else { e.progressInfo(.format, "MSG_261", UInt64(n), total); lp.update(UInt64(n), total) }
        }, isCancelled: { e.cancelled }, log: { e.log($0) }, finished: { e.logRaw("\n") })
        try e.checkCancel()
        if r < 0 {
            e.log("Could not write compressed image: \(r)")
            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "bled \(r)")
        }
    }

    // MARK: Verify after write (MacRufus addition, Ctrl-Alt-V; Rufus has no such step)

    /// The data read back from the drive differs from the image.
    private func mismatch(at off: UInt64, _ a: UnsafeRawPointer, _ b: UnsafeRawPointer, _ n: Int) -> RufusFailure {
        var i = 0
        while i < n && a.load(fromByteOffset: i, as: UInt8.self) == b.load(fromByteOffset: i, as: UInt8.self) { i += 1 }
        e.logRaw("\n")
        e.log("Verification error: the data read back at offset \(off + UInt64(i)) differs from the image")
        return RufusFailure(RufusError.rufus(RufusError.writeFault), "verification mismatch @\(off + UInt64(i))")
    }

    private func readBack(into p: UnsafeMutableRawBufferPointer, at off: UInt64) throws {
        do { try dev.read(into: p, at: off) } catch {
            e.logRaw("\n")
            e.log("Read error: Could not read back the drive - \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
        }
    }

    private func verified(_ total: UInt64) {
        e.progressInfo(.format, DriveWriter.verifyMsg, total, total, force: true)
        e.logRaw("\n")
        e.log("Verification completed: \(e.size(total)) read back match the image")
    }

    static let verifyMsg = "macrufus:verifying"

    /// Reads the written range back and compares it with the image (random-access sources: raw, VHD/VHDX).
    func verifyRaw(size imageSize: UInt64, read: (UnsafeMutableRawBufferPointer, UInt64) throws -> Void) throws {
        dev.sync()
        let target = min(dev.size, imageSize)
        let bufSize = (DriveWriter.ddBufferSize + sector - 1) / sector * sector
        let a = aligned(bufSize), b = aligned(bufSize)
        defer { a.deallocate(); b.deallocate() }
        e.log("Verifying written data:")
        let lp = LogProgress(e)
        var off: UInt64 = 0
        while off < target {
            try e.checkCancel()
            e.progressInfo(.format, DriveWriter.verifyMsg, off, target)
            lp.update(off, target)
            let n = Int(min(UInt64(bufSize), target - off))
            do { try read(UnsafeMutableRawBufferPointer(rebasing: a[0..<n]), off) } catch {
                e.log("\nRead error: \(error)")
                throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
            }
            try readBack(into: UnsafeMutableRawBufferPointer(rebasing: b[0..<((n + sector - 1) / sector * sector)]), at: off)
            if memcmp(a.baseAddress!, b.baseAddress!, n) != 0 { throw mismatch(at: off, a.baseAddress!, b.baseAddress!, n) }
            off += UInt64(n)
        }
        verified(target)
    }

    /// Decompresses the image again (through a pipe, on its own thread) and compares the stream with the drive.
    func verifyCompressed(_ path: String, _ type: UInt8) throws {
        dev.sync()
        let src = try openImage(path)
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { close(src); throw RufusFailure(RufusError.rufus(RufusError.readFault), "pipe") }
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var total: UInt64 = 0
            var stop = false
            var result: Int64 = 0
        }
        let st = State()
        let done = DispatchSemaphore(value: 0)
        let wfd = fds[1], ss = sector, em = e
        Thread {
            let r = Bled.uncompress(srcFD: src, dstFD: wfd, type: type, sectorSize: ss, progress: { n in
                if n < 0 { st.lock.lock(); st.total = UInt64(-n); st.lock.unlock() }
            }, isCancelled: { st.lock.lock(); defer { st.lock.unlock() }; return st.stop || em.cancelled }, log: { _ in })
            st.lock.lock(); st.result = r; st.lock.unlock()
            close(wfd); close(src)
            done.signal()
        }.start()
        let rfd = fds[0]
        let bufSize = (DriveWriter.ddBufferSize + sector - 1) / sector * sector
        let a = aligned(bufSize), b = aligned(bufSize)
        func finish() {
            st.lock.lock(); st.stop = true; st.lock.unlock()
            close(rfd)                      // a blocked write in the decompressor fails (EPIPE)
            done.wait()
            a.deallocate(); b.deallocate()
        }
        e.log("Verifying written data:")
        let lp = LogProgress(e)
        var off: UInt64 = 0
        do {
            while true {
                try e.checkCancel()
                var n = 0
                while n < bufSize {
                    let k = Darwin.read(rfd, a.baseAddress! + n, bufSize - n)
                    if k < 0 && errno == EINTR { continue }
                    if k <= 0 { break }
                    n += k
                }
                if n == 0 { break }
                guard off + UInt64(n) <= dev.size else {
                    e.log("\nVerification error: the image is larger than the drive")
                    throw RufusFailure(RufusError.rufus(RufusError.writeFault), "image larger than the drive")
                }
                try readBack(into: UnsafeMutableRawBufferPointer(rebasing: b[0..<((n + sector - 1) / sector * sector)]), at: off)
                if memcmp(a.baseAddress!, b.baseAddress!, n) != 0 { throw mismatch(at: off, a.baseAddress!, b.baseAddress!, n) }
                off += UInt64(n)
                st.lock.lock(); let total = max(st.total, off); st.lock.unlock()
                e.progressInfo(.format, DriveWriter.verifyMsg, off, total)
                lp.update(off, total)
            }
        } catch { finish(); throw error }
        finish()
        try e.checkCancel()
        if st.result < 0 {
            e.log("Could not decompress the image for verification: \(st.result)")
            throw RufusFailure(RufusError.rufus(RufusError.readFault), "bled \(st.result)")
        }
        verified(off)
    }
}
