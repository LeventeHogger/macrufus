import Foundation
import RufusCore

/// Port of Rufus badblocks.c (itself derived from e2fsprogs): destructive write/read/compare test with the
/// Rufus pattern tables, 512 KB blocks, 64 blocks at once, fake-capacity detection on the first pass.
final class BadBlocks {
    struct Report { var bbCount: UInt32 = 0, readErrors: UInt32 = 0, writeErrors: UInt32 = 0, corruptionErrors: UInt32 = 0 }

    // rufus.h
    static let blockSize: UInt64 = 512 * 1024            // BADBLOCK_BLOCK_SIZE
    static let blocksAtOnce: UInt64 = 64                 // BB_BLOCKS_AT_ONCE
    static let maxBB: UInt32 = 256                       // BB_BAD_BLOCKS_THRESHOLD
    static let patterns: [[UInt32]] = [
        [0x55, 0x00, 0x00, 0x00],                        // BADBLOCK_PATTERN_ONE_PASS
        [0x55, 0xaa, 0x00, 0x00],                        // BADBLOCK_PATTERN_TWO_PASSES
        [0x00, 0xff, 0x55, 0xaa],                        // BADBLOCK_PATTERN_SLC
        [0x00, 0xff, 0x33, 0xcc],                        // BADCLOCK_PATTERN_MLC
        [0x00, 0xff, 0x1c71c7, 0xe38e38],                // BADBLOCK_PATTERN_TLC
    ]
    static let prefix = "Bad Blocks: "

    private enum Op { case read, write }
    private enum ErrType { case read, write, corruption }

    private let fd: Int32
    private let e: RufusEmitter
    private let logFile: FileHandle?
    private var bbList = Set<UInt64>()
    private var report = Report()
    private var currentlyTesting: UInt64 = 0
    private var numBlocks: UInt64 = 0
    private var curPattern = 0
    private var nrPattern = 0
    private var curOp = Op.write
    private var lastStatus = Date()
    private var cancelOps = false
    let detectFakes: Bool

    init(fd: Int32, emitter: RufusEmitter, logFile: FileHandle?, detectFakes: Bool) {
        self.fd = fd; self.e = emitter; self.logFile = logFile; self.detectFakes = detectFakes
    }

    /// The bad blocks log; a write error (a full volume) is reported once and the check goes on, as fprintf()
    private var logFailed = false
    private func logLine(_ s: String) {
        guard let f = logFile, !logFailed else { return }
        do { try f.write(contentsOf: Data(s.utf8)) } catch {
            logFailed = true
            e.log("Could not write the bad blocks log: \(error.localizedDescription)")
        }
    }

    /// bb_output()
    private func output(_ bad: UInt64, _ type: ErrType) -> UInt32 {
        if bbList.contains(bad) { return 0 }
        e.log("\(BadBlocks.prefix)\(bad)")
        logLine("Block \(bad): \(type == .read ? "read" : (type == .write ? "write" : "corruption")) error\n")
        bbList.insert(bad)
        switch type {
        case .read: report.readErrors += 1
        case .write: report.writeErrors += 1
        case .corruption: report.corruptionErrors += 1
        }
        return 1
    }

    /// calc_percent() + print_status(), called once per second (TID_BADBLOCKS_UPDATE)
    private func printStatus() {
        var percent: Float = 0
        if numBlocks > 0 {
            percent = currentlyTesting >= numBlocks ? 100 : 100 * Float(currentlyTesting) / Float(numBlocks)
        }
        e.info("MSG_235", ["@MSG_\(curOp == .write ? 191 : 192)", "\(curPattern)", "\(nrPattern)",
                           String(format: "%0.2f", percent), "\(report.readErrors)", "\(report.writeErrors)",
                           "\(report.corruptionErrors)"])
        let p = percent / 2 + (curOp == .read ? 50 : 0)
        e.progress(.badBlocks, Double((Float(curPattern - 1) * 100 + p) / Float(nrPattern)))
    }

    /// alarm_intr(), which Rufus runs once a second
    private func tick() {
        if e.cancelled && !cancelOps {
            if numBlocks > 0 { e.log("\(BadBlocks.prefix)Interrupting at block \(currentlyTesting)") }
            cancelOps = true
        }
        if Date().timeIntervalSince(lastStatus) >= 1 { lastStatus = Date(); printStatus() }
    }

    /// pattern_fill()
    private func patternFill(_ buf: UnsafeMutableRawBufferPointer, _ pattern: UInt32) {
        e.info("MSG_237", ["\(pattern)"], timeoutMs: 3500)       // the GUI formats it with MSG_237's 0x%02X
        var bpattern = [UInt8](repeating: 0, count: 4)
        var p = pattern, i = 0
        while i < 4 {
            if p == 0 { break }
            bpattern[i] = UInt8(p & 0xFF)
            p >>= 8
            i += 1
        }
        let nb = i > 0 ? i - 1 : 0
        var j = nb
        for k in 0..<buf.count {
            buf[k] = bpattern[j]
            if j == 0 { j = nb } else { j -= 1 }
        }
        curPattern += 1
    }

    /// do_write()/do_read() through ms-sys write_sectors() (WriteFileWithRetry()) / read_sectors(): returns the number
    /// of whole blocks done.
    private func doIO(_ write: Bool, _ buf: UnsafeMutableRawBufferPointer, _ tryout: UInt64, _ block: UInt64) -> UInt64 {
        let io = UnsafeMutableRawBufferPointer(rebasing: buf[0..<Int(tryout * BadBlocks.blockSize)])
        let retry = WriteRetry(log: e.log, cancelled: { self.e.cancelled })
        var got: Int64
        if write {
            let err = retry.writeSectors(fd: fd, sectorSize: BadBlocks.blockSize, startSector: block, UnsafeRawBufferPointer(io))
            got = err == 0 ? Int64(io.count) : 0
        } else {
            got = max(retry.readSectors(fd: fd, sectorSize: BadBlocks.blockSize, startSector: block, into: io), 0)
        }
        if got & 511 != 0 { e.log("\(BadBlocks.prefix)Weird value (\(got)) in do_\(write ? "write" : "read")") }
        return UInt64(got) / BadBlocks.blockSize
    }

    /// test_rw()
    private func testRW(lastBlock: UInt64, firstBlock: UInt64, patternType: Int, nbPasses: Int) throws -> UInt32 {
        guard (0..<BadBlocks.patterns.count).contains(patternType) else {
            e.log("\(BadBlocks.prefix)Invalid pattern type"); cancelOps = true; return 0
        }
        guard (1...4).contains(nbPasses) else {
            e.log("\(BadBlocks.prefix)Invalid number of passes"); cancelOps = true; return 0
        }
        let bs = BadBlocks.blockSize, atOnce = BadBlocks.blocksAtOnce
        let all = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(2 * atOnce * bs), alignment: 4096)
        defer { all.deallocate() }
        let buffer = UnsafeMutableRawBufferPointer(rebasing: all[0..<Int(atOnce * bs)])
        let readBuffer = UnsafeMutableRawBufferPointer(rebasing: all[Int(atOnce * bs)...])
        var bbCount: UInt32 = 0
        var recoverBlock = UInt64.max
        var idOffset = 0

        e.log("\(BadBlocks.prefix)Checking from block \(firstBlock) to \(lastBlock - 1) (1 block = \(e.size(bs)))")
        nrPattern = nbPasses
        curPattern = 0

        func stampIDs() {
            for i in 0..<Int(atOnce) {
                let v = (currentlyTesting + UInt64(i)).littleEndian
                withUnsafeBytes(of: v) { src in
                    UnsafeMutableRawBufferPointer(rebasing: buffer[(idOffset + i * Int(bs))..<(idOffset + i * Int(bs) + 8)])
                        .copyMemory(from: src)
                }
            }
        }

        for patIdx in 0..<nbPasses {
            if cancelOps { break }
            if detectFakes && patIdx == 0 {
                idOffset = Int.random(in: 0...(Int(bs) - 8))
                e.log("\(BadBlocks.prefix)Using offset \(idOffset) for fake device check")
            }
            let pattern = BadBlocks.patterns[patternType][patIdx]
            patternFill(buffer, pattern)
            numBlocks = lastBlock - 1
            currentlyTesting = firstBlock
            e.log("\(BadBlocks.prefix)Writing test pattern 0x\(String(format: "%02X", pattern))")
            curOp = .write
            var tryout = atOnce
            while currentlyTesting < lastBlock {
                tick()
                if cancelOps { break }
                if bbCount >= BadBlocks.maxBB {
                    e.log("Too many bad blocks, aborting test"); logLine("Too many bad blocks, aborting test\n")
                    cancelOps = true; break
                }
                if currentlyTesting + tryout > lastBlock { tryout = lastBlock - currentlyTesting }
                if detectFakes && patIdx == 0 { stampIDs() }
                let got = doIO(true, buffer, tryout, currentlyTesting)
                if got == 0 && tryout == 1 { bbCount += output(currentlyTesting, .write); currentlyTesting += 1 }
                currentlyTesting += got
                if got != tryout {
                    tryout = 1
                    if recoverBlock == .max { recoverBlock = currentlyTesting - got + atOnce }
                    continue
                } else if currentlyTesting == recoverBlock {
                    tryout = atOnce
                    recoverBlock = .max
                }
            }
            if cancelOps { break }
            fsync(fd)

            e.log("\(BadBlocks.prefix)Reading and comparing")
            curOp = .read
            numBlocks = lastBlock
            currentlyTesting = firstBlock
            tryout = atOnce
            while currentlyTesting < lastBlock {
                tick()
                if cancelOps { break }
                if bbCount >= BadBlocks.maxBB {
                    e.log("Too many bad blocks, aborting test"); logLine("Too many bad blocks, aborting test\n")
                    cancelOps = true; break
                }
                if currentlyTesting + tryout > lastBlock { tryout = lastBlock - currentlyTesting }
                if detectFakes && patIdx == 0 { stampIDs() }
                let got = doIO(false, readBuffer, tryout, currentlyTesting)
                if got == 0 && tryout == 1 { bbCount += output(currentlyTesting, .read); currentlyTesting += 1 }
                currentlyTesting += got
                if got != tryout {
                    tryout = 1
                    if recoverBlock == .max { recoverBlock = currentlyTesting - got + atOnce }
                    continue
                } else if currentlyTesting == recoverBlock {
                    tryout = atOnce
                    recoverBlock = .max
                }
                for i in 0..<Int(got) {
                    let a = buffer.baseAddress! + i * Int(bs), b = readBuffer.baseAddress! + i * Int(bs)
                    if memcmp(b, a, Int(bs)) != 0 {
                        bbCount += output(currentlyTesting + UInt64(i) - got, .corruption)
                    }
                }
            }
            numBlocks = 0
        }
        return bbCount
    }

    /// BadBlocks(): returns nil when the check failed (cancelled with no bad block found).
    func run(diskSize: UInt64, nbPasses: Int, flashType: Int) throws -> Report? {
        report = Report()
        bbList = []
        cancelOps = false
        lastStatus = Date()
        report.bbCount = try testRW(lastBlock: diskSize / BadBlocks.blockSize, firstBlock: 0,
                                    patternType: flashType, nbPasses: nbPasses)
        if cancelOps && report.bbCount == 0 { return nil }
        return report
    }

    /// The format.c caller: log file, Abort/Retry/Ignore loop. Returns normally to continue formatting.
    /// `clearMBRGPT` is what format.c runs on the drive when the check fails (format.c:1641-1648).
    static func check(dev: RawDevice, passIndex: Int, job: FormatJob, e: RufusEmitter,
                      clearMBRGPT: () -> Void) throws {
        // %USERPROFILE%: the user's home directory, the file created with the user's credentials (UserFiles)
        let dir = job.badBlocksLogDir ?? FileManager.default.homeDirectoryForCurrentUser.path
        let owner = Invoker.owner(job)
        while true {
            let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"; df.locale = Locale(identifier: "en_US_POSIX")
            let now = Date()
            let logPath = (dir as NSString).appendingPathComponent("rufus_\(df.string(from: now)).log")
            guard let logFD = try? UserFiles.create(logPath, uid: owner.uid, gid: owner.gid, replace: false) else {
                e.log("Error: Could not create log file for bad blocks check")
                throw RufusFailure(RufusError.app(RufusError.badblocksFailure), "log file")
            }
            let log = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)
            // fclose() + DeleteFileU(): the file is removed with the user's credentials too
            func deleteLog() {
                try? log.close()
                _ = try? UserFiles.asUser(uid: owner.uid, gid: owner.gid) { unlink(logPath) }
            }
            let ts = DateFormatter(); ts.dateFormat = "yyyy.MM.dd HH:mm:ss"; ts.locale = Locale(identifier: "en_US_POSIX")
            // A log that cannot be written (a full volume) fails the check, as a log that cannot be created
            func write(_ s: String) throws {
                do { try log.write(contentsOf: Data(s.utf8)) } catch {
                    e.log("Error: Could not write log file for bad blocks check: \(error.localizedDescription)")
                    deleteLog()
                    throw RufusFailure(RufusError.app(RufusError.badblocksFailure), "log file")
                }
            }
            try write("Rufus bad blocks check started on: \(ts.string(from: now))")

            let bb = BadBlocks(fd: dev.fd, emitter: e, logFile: log, detectFakes: job.detectFakes)
            let sel = passIndex
            let r: Report?
            do { r = try bb.run(diskSize: dev.size, nbPasses: sel >= 2 ? 4 : sel + 1, flashType: sel) } catch {
                deleteLog(); throw error
            }
            guard let report = r else {
                // A cancelled check ends here too, with ErrorStatus already ERROR_CANCELLED
                e.log("Bad blocks: Check failed.")
                clearMBRGPT()
                deleteLog()
                if e.cancelled { throw OperationCancelled() }
                throw RufusFailure(RufusError.app(RufusError.badblocksFailure), "bad blocks check failed")
            }
            e.log("Bad Blocks: Check completed, \(report.bbCount) bad block\(report.bbCount == 1 ? "" : "s") found. (\(report.readErrors)/\(report.writeErrors)/\(report.corruptionErrors) errors)")
            if report.bbCount == 0 {
                deleteLog()
                return
            }
            // fprintf(log_fd, "%s", bb_msg), with no line break after it (format.c:1657-1663): MSG_011 in the
            // language of the interface, whose text the GUI put in the job. It is formatted by our own formatter.
            let english = "Check completed: %d bad block(s) found\n  %d read error(s)\n  %d write error(s)\n  %d corruption error(s)"
            let fmt = job.badBlocksReportFormat.flatMap { $0.utf8.count <= 2048 ? $0 : nil } ?? english
            try write(CFormat.format(fmt, [report.bbCount, report.readErrors, report.writeErrors, report.corruptionErrors]
                .map { .i(Int64($0)) }))
            try write("Rufus bad blocks check ended on: \(ts.string(from: Date()))")
            try? log.close()
            let answer = try e.ask("abortretryignore", titleID: "MSG_010", textID: "MSG_012",
                                   // lmprintf(MSG_012, lmprintf(MSG_011, …), path) (format.c:1657-1666)
                                   args: ["@MSG_011|\(report.bbCount)|\(report.readErrors)|\(report.writeErrors)|\(report.corruptionErrors)",
                                          logPath])
            switch answer {
            case "retry": continue
            case "abort": throw RufusFailure(RufusError.rufus(RufusError.cancelled), "aborted after bad blocks")
            default: return
            }
        }
    }
}
