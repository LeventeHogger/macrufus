import Foundation
import RufusCore

/// vhd.c FfuSaveImageThread(). Rufus runs
/// `dism /Capture-Ffu /CaptureDrive:\\.\PhysicalDriveN /ImageFile:<path> /Name:<label> /Description:"Created by …"`;
/// MacRufus writes the same image itself: DISM's default compression (FullFlash 3.0, XPRESS blocks), the GPT areas,
/// every block of each partition except NTFS ones, of which only the allocated clusters are kept when the partition
/// is a whole number of clusters (as Rufus' drive.c notes), the manifest and an unsigned catalog, as DISM does.
struct FFUCapture {
    let job: FormatJob
    let e: RufusEmitter
    let disk: String
    let path: String

    /// Description DISM gets from Rufus: "Created by %s (%s)", APPLICATION_NAME, RUFUS_URL
    static let description = "Created by MacRufus (https://rufus.ie)"

    private func fail(_ code: UInt32, _ msg: String) -> RufusFailure {
        e.log("Failed to capture FFU image: \(msg)")
        return RufusFailure(RufusError.rufus(code), msg)
    }

    func run() throws {
        let dev = try RawDevice("/dev/r\(disk)", write: false)
        let ss = dev.sectorSize
        // MacRufus deviation: vhd.c logs "Running command: '…dism.exe /Capture-Ffu …'"; there is no DISM on macOS
        e.log("Capturing FFU image of \(disk)")

        // The GPT: DISM cannot capture other drives
        let gpt: FFUDisk.GPT
        do {
            let h = try [UInt8](dev.read(at: ss, count: Int(ss)))
            guard Array(h[0..<8]) == Array("EFI PART".utf8) else { throw fail(FFUApply.errorNotSupported, "The drive is not GPT partitioned") }
            let elba = (0..<8).reduce(UInt64(0)) { $0 | UInt64(h[72 + $1]) << (8 * UInt64($1)) }
            let cnt = (0..<4).reduce(UInt64(0)) { $0 | UInt64(h[80 + $1]) << (8 * UInt64($1)) }
            let esz = (0..<4).reduce(UInt64(0)) { $0 | UInt64(h[84 + $1]) << (8 * UInt64($1)) }
            // Values from the drive: every product is overflow checked
            let bytes = (cnt * esz + ss - 1) / ss * ss        // both 32-bit
            guard bytes > 0, bytes <= 4 * MB, let at = Checked.mul(elba, ss), let end = Checked.add(at, bytes), end <= dev.size,
                  let g = FFUDisk.parseGPT(header: h, entries: try [UInt8](dev.read(at: at, count: Int(bytes)))),
                  g.partitions.allSatisfy({ $0.lastLBA >= $0.firstLBA && (Checked.mul($0.lastLBA, ss).map { $0 < dev.size } ?? false) }) else {
                throw fail(FFUApply.errorInvalidData, "The GPT of the drive is not valid")
            }
            gpt = g
        } catch let f as RufusFailure { throw f } catch {
            e.log("Could not read from drive: \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
        }

        // Partitions, NTFS ones through their cluster bitmap
        var parts: [FFUDisk.PartitionContent] = []
        for p in gpt.partitions {
            let off = p.firstLBA * ss, size = (p.lastLBA - p.firstLBA + 1) * ss
            var c = FFUDisk.PartitionContent(offset: off, size: size)
            if let (cs, bm) = NTFSBitmap.read(dev, offset: off), size % cs == 0 {
                c.clusterSize = cs
                c.clusterBitmap = bm
            }
            parts.append(c)
        }
        let blocks = FFUDisk.captureBlocks(diskSize: dev.size, sectorSize: ss, blockSize: UInt64(FFUBuilder.blockSize),
                                           gpt: gpt, partitions: parts)
        var label = job.label.isEmpty ? RufusConst.noLabel : job.label
        label = label.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        let now = Date()
        let manifest = FFUDisk.manifest(gpt: gpt, sectorSize: ss, diskSize: dev.size, name: label,
                                        description: FFUCapture.description, date: now)
        var compressed = true
        #if DEBUG
        // dism /Capture-Ffu /Compress:None, to compare with DISM
        if ProcessInfo.processInfo.environment["MACRUFUS_FFU_COMPRESS"] == "none" { compressed = false }
        #endif
        let b = FFUBuilder(blocks: blocks, manifest: manifest, compressed: compressed)

        // Block data first (its compressed sizes go into the descriptors), then headers, then the security header
        let o = Invoker.owner(job)
        let fd: Int32
        do { fd = try UserFiles.create(path, uid: o.uid, gid: o.gid) } catch {
            throw fail(RufusError.openFailed, "\(error)")
        }
        defer { close(fd) }
        func writeAll(_ p: UnsafeRawBufferPointer, at off: UInt64) throws {
            var w = 0
            while w < p.count {
                let k = pwrite(fd, p.baseAddress! + w, p.count - w, off_t(off) + off_t(w))
                if k <= 0 { throw fail(RufusError.writeFault, "Could not write '\(path)': \(String(cString: strerror(errno)))") }
                w += k
            }
        }

        let bs = Int(FFUBuilder.blockSize)
        let batch = 64
        let maxOut = XpressLZ77.maxCompressedSize(bs)
        let inBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: batch * bs, alignment: 16384)
        let outBuf = UnsafeMutableRawBufferPointer.allocate(byteCount: batch * maxOut, alignment: 16)
        defer { inBuf.deallocate(); outBuf.deallocate() }
        var hashes = [UInt8](repeating: 0, count: blocks.count * 32)
        var sizes = [UInt32](repeating: 0, count: blocks.count)
        var fileOff = b.payloadOffset
        let total = UInt64(blocks.count) * UInt64(bs)
        let lp = DriveWriter.LogProgress(e)
        var i = 0
        while i < blocks.count {
            try e.checkCancel()
            let n = min(batch, blocks.count - i)
            // Consecutive blocks are read in one go
            var k = 0
            while k < n {
                var r = 1
                while k + r < n && blocks[i + k + r] == blocks[i + k] + UInt64(r) { r += 1 }
                do {
                    try dev.read(into: UnsafeMutableRawBufferPointer(rebasing: inBuf[(k * bs)..<((k + r) * bs)]),
                                 at: blocks[i + k] * UInt64(bs))
                } catch {
                    e.log("Could not read from drive: \(error)")
                    throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
                }
                k += r
            }
            let first = i
            let src = UnsafeRawBufferPointer(inBuf), dst = outBuf
            hashes.withUnsafeMutableBufferPointer { hp in
                sizes.withUnsafeMutableBufferPointer { sp in
                    let hpp = hp, spp = sp
                    DispatchQueue.concurrentPerform(iterations: n) { j in
                        let blk = UnsafeRawBufferPointer(rebasing: src[(j * bs)..<((j + 1) * bs)])
                        let h = FFU.chunkHash(blk)
                        for x in 0..<32 { hpp[(first + j) * 32 + x] = h[x] }
                        if compressed {
                            spp[first + j] = UInt32(XpressLZ77.compress(blk, into: UnsafeMutableRawBufferPointer(rebasing: dst[(j * maxOut)..<((j + 1) * maxOut)])))
                        }
                    }
                }
            }
            for j in 0..<n {
                if compressed {
                    let cs = Int(sizes[first + j])
                    try writeAll(UnsafeRawBufferPointer(rebasing: outBuf[(j * maxOut)..<(j * maxOut + cs)]), at: fileOff)
                    fileOff += UInt64(cs)
                } else {
                    try writeAll(UnsafeRawBufferPointer(rebasing: inBuf[(j * bs)..<((j + 1) * bs)]), at: fileOff)
                    fileOff += UInt64(bs)
                }
            }
            i += n
            e.progressInfo(.format, "MSG_261", UInt64(i) * UInt64(bs), total)
            lp.update(UInt64(i) * UInt64(bs), total)
        }
        let header = b.headerRegion(compressedSizes: sizes)
        try header.withUnsafeBytes { try writeAll($0, at: b.imageHeaderOffset) }
        let hashTable = FFUBuilder.chunkHashes(header) + hashes
        let security = b.securityRegion(hashTable: hashTable, date: now)
        try security.withUnsafeBytes { try writeAll($0, at: 0) }
        if !compressed {
            // /Compress:None images end on a chunk boundary
            let end = FFU.pad(fileOff, FFUBuilder.chunkSize)
            guard ftruncate(fd, off_t(end)) == 0 else { throw fail(RufusError.writeFault, "ftruncate") }
        }
        guard fsync(fd) == 0 else { throw fail(RufusError.writeFault, "fsync") }
        e.progressInfo(.format, "MSG_261", total, total, force: true)
        e.logRaw("\n")
        e.log("FFU image: \(blocks.count) blocks of \(bs / 1024) KB, \(compressed ? "compressed" : "uncompressed")")
    }
}

/// The allocation bitmap of an NTFS volume: $Bitmap (MFT record 6), read from the raw drive.
enum NTFSBitmap {
    static func read(_ dev: RawDevice, offset: UInt64) -> (clusterSize: UInt64, bitmap: [UInt8])? {
        let ss = dev.sectorSize
        guard let bs = try? [UInt8](dev.read(at: offset, count: Int(ss))), bs.count >= 512,
              Array(bs[3..<11]) == Array("NTFS    ".utf8), bs[510] == 0x55, bs[511] == 0xAA else { return nil }
        func le(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(UInt64(0)) { $0 | UInt64(b[at + $1]) << (8 * UInt64($1)) } }
        let bps = le(bs, 0x0B, 2)
        var spc = UInt64(bs[0x0D])
        if spc > 0x80 { spc = 1 << (256 - spc) }
        let cs = bps * spc
        guard bps >= 256, cs > 0, cs <= 2 * MB else { return nil }
        let totalClusters = le(bs, 0x28, 8) / spc
        let mftLCN = le(bs, 0x30, 8)
        let cpr = Int8(bitPattern: bs[0x40])
        guard cpr >= -16 else { return nil }
        let recSize: UInt64 = cpr > 0 ? UInt64(cpr) * cs : 1 << UInt64(-Int(cpr))
        guard recSize >= 512, recSize <= 64 * 1024 else { return nil }
        // MFT record 6 ($Bitmap) sits in the first extent of the MFT (values from the drive: checked arithmetic)
        guard let mftOff = Checked.mul(mftLCN, cs), let recOff = Checked.add(offset, mftOff).flatMap({ Checked.add($0, 6 * recSize) }),
              Checked.add(recOff, recSize).map({ $0 <= dev.size }) ?? false else { return nil }
        let start = recOff / ss * ss
        guard var r = try? [UInt8](dev.read(at: start, count: Int((recOff - start + recSize + ss - 1) / ss * ss))) else { return nil }
        r = Array(r[Int(recOff - start)..<Int(recOff - start + recSize)])
        guard Array(r[0..<4]) == Array("FILE".utf8) else { return nil }
        // Update sequence fixups
        let usa = Int(le(r, 4, 2)), usn = Int(le(r, 6, 2))
        guard usn >= 1, usa + 2 * usn <= r.count else { return nil }
        for k in 1..<usn {
            let end = k * Int(bps) - 2
            guard end + 1 < r.count, r[end] == r[usa], r[end + 1] == r[usa + 1] else { return nil }
            r[end] = r[usa + 2 * k]; r[end + 1] = r[usa + 2 * k + 1]
        }
        var a = Int(le(r, 0x14, 2))
        while a + 16 <= r.count {
            let type = UInt32(le(r, a, 4)), len = Int(le(r, a + 4, 4))
            if type == 0xFFFF_FFFF || len < 16 || a + len > r.count { break }
            if type == 0x80 && r[a + 9] == 0 {         // unnamed $DATA
                guard r[a + 8] != 0 else {             // resident
                    let vo = Int(le(r, a + 0x14, 2)), vl = Int(le(r, a + 0x10, 4))
                    guard a + vo + vl <= r.count else { return nil }
                    return (cs, Array(r[(a + vo)..<(a + vo + vl)]))
                }
                // The real size is a field of the non-resident form only
                guard a + 0x38 <= r.count, let size = Int(exactly: le(r, a + 0x30, 8)) else { return nil }
                guard size > 0, size <= 512 * Int(MB), UInt64(size) * 8 >= totalClusters else { return nil }
                var p = a + Int(le(r, a + 0x20, 2))
                var lcn: Int64 = 0
                var out = [UInt8]()
                out.reserveCapacity(size)
                while p < a + len, r[p] != 0, out.count < size {
                    let lb = Int(r[p] & 0x0F), ob = Int(r[p] >> 4)
                    guard lb > 0, p + 1 + lb + ob <= a + len else { return nil }
                    let runLen = le(r, p + 1, lb)
                    guard ob > 0 else { return nil }           // sparse: not in a $Bitmap
                    var d = Int64(bitPattern: le(r, p + 1 + lb, ob))
                    if ob < 8 && r[p + lb + ob] & 0x80 != 0 { d -= Int64(1) << Int64(8 * ob) }
                    let (sum, o) = lcn.addingReportingOverflow(d)
                    guard !o, sum >= 0 else { return nil }
                    lcn = sum
                    guard let runBytes = Checked.mul(runLen, cs), let lcnOff = Checked.mul(UInt64(lcn), cs),
                          let at = Checked.add(offset, lcnOff) else { return nil }
                    let want = Int(min(runBytes, UInt64(size - out.count)))
                    guard let data = try? dev.read(at: at, count: (want + Int(ss) - 1) / Int(ss) * Int(ss)) else {
                        return nil
                    }
                    out += [UInt8](data.prefix(want))
                    p += 1 + lb + ob
                }
                return out.count == size ? (cs, out) : nil
            }
            a += len
        }
        return nil
    }
}
