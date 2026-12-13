import Foundation
import RufusCore

/// format.c FormatThread() FFU branch. Rufus runs `dism /Apply-Ffu /ApplyDrive:\\.\PhysicalDriveN /ImageFile:…`;
/// MacRufus applies the image itself, the way DISM 10.0.26100 does (checked in WinPE): the drive must hold the whole
/// image or nothing is written, every chunk must match the hash table before its data is written (blocks before a bad
/// one stay written), each block goes to all of its locations (DISK_END ones counted from the end of the drive), and on
/// a larger drive the backup GPT moves to the end of the drive. Both failures end with ERROR_INVALID_DATA, as DISM's do.
struct FFUApply {
    let dev: RawDevice
    let path: String
    let e: RufusEmitter
    /// The user whose permissions apply to opening the image (the helper runs as root); nil: the process's own.
    var owner: (uid: uid_t, gid: gid_t)? = nil

    /// The Windows errors DISM ends with (Rufus keeps SCODE_CODE() of DISM's exit code)
    static let errorInvalidData: UInt32 = 13          // ERROR_INVALID_DATA: corrupt image, drive too small
    static let errorNotSupported: UInt32 = 50         // ERROR_NOT_SUPPORTED

    /// format.c: uprintf("Failed to apply FFU image: %s", WindowsErrorString()), after what DISM would print
    private func fail(_ code: UInt32, _ detail: String) -> RufusFailure {
        e.log("Failed to apply FFU image: \(Localization.windowsErrorText(code))")
        return RufusFailure(RufusError.rufus(code), detail)
    }

    func run() throws {
        // MacRufus deviation: format.c logs "Running command: '…dism.exe /Apply-Ffu …'"; there is no DISM on macOS
        e.log("Applying FFU image '\(path)'")
        let fd: Int32
        do {
            fd = try owner.map { try UserFiles.openForReading(path, uid: $0.uid, gid: $0.gid) }
                ?? UserFiles.openForReading(path, uid: 0, gid: 0)
        } catch {
            e.log("Could not open image '\(path)': \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), path)
        }
        defer { close(fd) }
        _ = fcntl(fd, F_RDAHEAD, 1)
        var st = stat(); fstat(fd, &st)
        let img: FFU.Image
        do {
            img = try FFU.parse(fileSize: UInt64(st.st_size)) { off, n in
                var b = [UInt8](repeating: 0, count: n)
                try b.withUnsafeMutableBytes { try FFUApply.preadAll(fd, $0, off) }
                return b
            }
        } catch let err as FFU.FormatError {
            if case .unsupported = err { throw fail(FFUApply.errorNotSupported, "\(err)") }
            throw fail(FFUApply.errorInvalidData, "\(err)")
        } catch {
            throw fail(FFUApply.errorInvalidData, "\(error)")
        }

        // DISM applies an image whose (unsigned) catalog does not match the hash table: only report it
        switch FFUCatalog.check(catalog: img.catalog, hashTable: img.hashTable) {
        case .match, .noHash: break
        case .mismatch: e.log("Warning: the FFU catalog does not match the hash table")
        }

        // The store for this drive: DISM's own images have one
        let si = img.stores.count == 1 ? 0 : (img.stores.firstIndex { $0.header.storeIndex == 1 } ?? 0)
        let store = img.stores[si]
        if img.stores.count > 1 {
            e.log("FFU image has \(img.stores.count) stores: applying store \(store.header.storeIndex) "
                  + "('\(store.header.devicePath)') to the drive")
        }
        let bs = Int(store.header.blockSize)
        let chunk = img.chunkSize
        let verifier = FFUChunkVerifier(fd: fd, image: img)
        do {
            // Image header, manifest, store header and descriptors
            try verifier.verifyFile(from: img.imageHeaderOffset, to: img.stores[0].payloadOffset)
            if si > 0 { try verifier.verifyFile(from: store.headerOffset, to: store.payloadOffset) }
        } catch { throw fail(FFUApply.errorInvalidData, "\(error)") }
        if store.header.isCompressed && bs % chunk != 0 {
            throw fail(FFUApply.errorNotSupported, "compressed blocks smaller than a chunk")
        }

        // The drive must have the sector size and hold every sector of the image
        let manifest = img.manifest
        if let ss = FFUDisk.manifestValue(manifest, section: "Store", key: "SectorSize").flatMap(UInt64.init),
           ss != dev.sectorSize {
            throw fail(FFUApply.errorNotSupported, "The image has \(ss)-byte sectors, the drive \(dev.sectorSize)-byte ones")
        }
        var need = FFUApply.requiredSize(store)
        if let n = FFUDisk.manifestValue(manifest, section: "Store", key: "MinSectorCount").flatMap(UInt64.init) {
            need = max(need, n * dev.sectorSize)
        }
        if need > dev.size {
            throw fail(FFUApply.errorInvalidData, "The drive (\(dev.size) bytes) is smaller than the image (\(need) bytes)")
        }

        // Validation descriptors: bytes the drive must already hold
        for v in store.validation {
            let off = UInt64(v.sectorIndex) * dev.sectorSize + UInt64(v.sectorOffset)
            let start = off / dev.sectorSize * dev.sectorSize
            let len = Int((off + UInt64(v.data.count) - start + dev.sectorSize - 1) / dev.sectorSize * dev.sectorSize)
            let d = try [UInt8](dev.read(at: start, count: len))
            let at = Int(off - start)
            if Array(d[at..<(at + v.data.count)]) != v.data {
                throw fail(FFUApply.errorInvalidData, "The drive does not hold the image's validation data")
            }
        }

        // Blocks, in the order of the write descriptors
        let total = store.payloadSize
        let lp = DriveWriter.LogProgress(e)
        let maxRun = max(1, Int(32 * MB) / bs)
        // A compressed descriptor is decompressed whole: FFU.parse caps it at FFU.maxCompressedRun bytes
        let maxDesc = store.writes.reduce(0) { max($0, Int($1.blockCount)) }
        if store.header.isCompressed && maxDesc * bs > FFU.maxCompressedRun {
            throw fail(FFUApply.errorInvalidData, "compressed write descriptor size")
        }
        let bufBlocks = store.header.isCompressed ? max(maxDesc, 1) : maxRun
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: bufBlocks * bs, alignment: 16384)
        defer { buf.deallocate() }
        let maxComp = store.writes.reduce(0) { max($0, Int($1.compressedSize)) }
        let cbuf = UnsafeMutableRawBufferPointer.allocate(byteCount: max(maxComp, 1), alignment: 16)
        defer { cbuf.deallocate() }
        var cursor: UInt64 = 0          // DISK_SEQ position
        var block: UInt64 = 0           // payload block index
        var stored = store.payloadOffset
        var done: UInt64 = 0

        // A larger drive gets its backup GPT at the end, as soon as the primary GPT is written: DISM does it before
        // it fails on a bad block further on
        var gptPending = true
        func relocateGPT() throws {
            gptPending = false
            let ss = Int(dev.sectorSize)
            if let h = try? [UInt8](dev.read(at: dev.sectorSize, count: ss)), h.count >= 92,
               Array(h[0..<8]) == Array("EFI PART".utf8) {
                let entriesLBA = (0..<8).reduce(UInt64(0)) { $0 | UInt64(h[72 + $1]) << (8 * UInt64($1)) }
                let count = (0..<4).reduce(UInt32(0)) { $0 | UInt32(h[80 + $1]) << (8 * UInt32($1)) }
                let size = (0..<4).reduce(UInt32(0)) { $0 | UInt32(h[84 + $1]) << (8 * UInt32($1)) }
                let bytes = (Int(count) * Int(size) + ss - 1) / ss * ss
                if bytes > 0, bytes <= 4 * Int(MB), let at = Checked.mul(entriesLBA, dev.sectorSize),
                   let end = Checked.add(at, UInt64(bytes)), end <= dev.size,
                   let entries = try? [UInt8](dev.read(at: at, count: bytes)),
                   let w = FFUDisk.relocateBackupGPT(primaryHeader: h, entries: entries, sectorSize: dev.sectorSize, diskSize: dev.size,
                                                    force: dev.size % UInt64(bs) != 0) {
                    for (lba, data) in w {
                        do { try dev.writeOnce(Data(data), at: lba * dev.sectorSize) } catch {
                            e.log("Write error: \(error)")
                            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
                        }
                    }
                }
            }
        }

        func write(_ desc: FFU.WriteDescriptor, firstInRun n: UInt32, count: Int) throws {
            let data = UnsafeRawBufferPointer(rebasing: buf[0..<(count * bs)])
            for loc in desc.locations {
                guard let off = FFU.diskOffset(loc, block: n, blockSize: UInt32(bs), diskSize: dev.size, cursor: cursor),
                      off + UInt64(data.count) <= dev.size else {
                    throw fail(FFUApply.errorInvalidData, "Block \(n) is out of the drive")
                }
                try e.checkCancel()
                do { try dev.writeOnce(data, at: off) } catch {
                    e.log("\nWrite error: \(error)")
                    throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
                }
                if FFU.AccessMethod(rawValue: loc.method) == .sequential { cursor = off + UInt64(data.count) }
                if gptPending && off <= dev.sectorSize && off + UInt64(data.count) > dev.sectorSize { try relocateGPT() }
            }
        }

        for desc in store.writes {
            if store.header.isCompressed {
                let count = Int(desc.blockCount), csize = Int(desc.compressedSize)
                let out = UnsafeMutableRawBufferPointer(rebasing: buf[0..<(count * bs)])
                do {
                    try FFUApply.preadAll(fd, UnsafeMutableRawBufferPointer(rebasing: cbuf[0..<csize]), stored)
                    try XpressLZ77.decompress(UnsafeRawBufferPointer(rebasing: cbuf[0..<csize]), into: out)
                    try verifier.verify(UnsafeRawBufferPointer(out), at: store.logicalPayloadOffset + block * UInt64(bs))
                } catch { throw fail(FFUApply.errorInvalidData, "\(error)") }
                try write(desc, firstInRun: 0, count: count)
                stored += UInt64(csize)
                block += UInt64(count); done += UInt64(count * bs)
                e.progressInfo(.format, "MSG_261", done, total)
                lp.update(done, total)
                continue
            }
            var n: UInt32 = 0
            while n < desc.blockCount {
                let count = min(Int(desc.blockCount - n), maxRun)
                let p = UnsafeMutableRawBufferPointer(rebasing: buf[0..<(count * bs)])
                do { try verifier.read(into: p, at: store.payloadOffset + block * UInt64(bs)) } catch {
                    throw fail(FFUApply.errorInvalidData, "\(error)")
                }
                try write(desc, firstInRun: n, count: count)
                n += UInt32(count); block += UInt64(count); done += UInt64(count * bs)
                e.progressInfo(.format, "MSG_261", done, total)
                lp.update(done, total)
            }
        }
        e.progressInfo(.format, "MSG_261", total, total, force: true)
        e.logRaw("\n")

        dev.sync()
    }

    /// Smallest drive that holds every block of a store (DISK_END runs must fit below the end).
    static func requiredSize(_ s: FFU.Store) -> UInt64 {
        // Values from the image: 32-bit products fit, sums saturate (an impossible size, not a trap)
        func add(_ a: UInt64, _ b: UInt64) -> UInt64 { Checked.add(a, b) ?? .max }
        let bs = UInt64(s.header.blockSize)
        var need: UInt64 = 0, seq: UInt64 = 0
        for w in s.writes {
            let len = UInt64(w.blockCount) * bs
            for l in w.locations {
                switch FFU.AccessMethod(rawValue: l.method) {
                case .begin: seq = add(UInt64(l.blockIndex) * bs, len); need = max(need, seq)
                case .sequential: seq = add(seq, len); need = max(need, seq)
                case .end: need = max(need, (UInt64(l.blockIndex) + 1) * bs, len)
                case nil: break
                }
            }
        }
        return need
    }

    static func preadAll(_ fd: Int32, _ p: UnsafeMutableRawBufferPointer, _ off: UInt64) throws {
        var r = 0
        while r < p.count {
            let n = pread(fd, p.baseAddress! + r, p.count - r, off_t(off) + off_t(r))
            if n == 0 { throw IOErr("Unexpected end of the image at offset \(off + UInt64(r))") }
            guard n > 0 else { throw IOErr.errno("Read error at offset \(off + UInt64(r))") }
            r += n
        }
    }
}

/// Checks FFU data against the hash table, one chunk at a time.
final class FFUChunkVerifier {
    let fd: Int32
    let image: FFU.Image
    private var verified = IndexSet()

    struct Mismatch: Error, CustomStringConvertible {
        let offset: UInt64
        var description: String { "The image data at offset \(offset) does not match its hash" }
    }

    init(fd: Int32, image: FFU.Image) { self.fd = fd; self.image = image }

    private var chunk: UInt64 { UInt64(image.chunkSize) }

    /// A chunk of the file, at the same offset in the uncompressed image (headers, uncompressed block data)
    private func checkFileChunk(_ start: UInt64, _ buf: UnsafeMutableRawBufferPointer) throws {
        let i = Int((start - image.imageHeaderOffset) / chunk)
        if verified.contains(i) { return }
        // Past the end of the file (an image that was not padded) the chunk holds zeroes
        let n = Int(min(chunk, image.fileSize > start ? image.fileSize - start : 0))
        if n > 0 { try FFUApply.preadAll(fd, UnsafeMutableRawBufferPointer(rebasing: buf[0..<n]), start) }
        if n < buf.count { memset(buf.baseAddress! + n, 0, buf.count - n) }
        guard let h = image.hash(chunkAt: start), FFU.chunkHash(UnsafeRawBufferPointer(buf))[...] == h else {
            throw Mismatch(offset: start)
        }
        verified.insert(i)
    }

    func verifyFile(from: UInt64, to: UInt64) throws {
        guard to > from else { return }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(chunk), alignment: 16)
        defer { buf.deallocate() }
        var s = (from - image.imageHeaderOffset) / chunk * chunk + image.imageHeaderOffset
        while s < to { try checkFileChunk(s, buf); s += chunk }
    }

    /// Reads uncompressed data from the file once the chunks it touches are verified.
    func read(into p: UnsafeMutableRawBufferPointer, at off: UInt64) throws {
        try verifyFile(from: off, to: off + UInt64(p.count))
        try FFUApply.preadAll(fd, p, off)
    }

    /// Verifies decompressed data that starts on a chunk boundary of the uncompressed image.
    func verify(_ p: UnsafeRawBufferPointer, at logical: UInt64) throws {
        var o = 0
        while o < p.count {
            let n = min(Int(chunk), p.count - o)
            guard let h = image.hash(chunkAt: logical + UInt64(o)),
                  FFU.chunkHash(UnsafeRawBufferPointer(rebasing: p[o..<(o + n)]))[...] == h else {
                throw Mismatch(offset: logical + UInt64(o))
            }
            o += n
        }
    }
}
