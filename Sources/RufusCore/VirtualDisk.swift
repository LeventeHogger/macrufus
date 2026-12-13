import Foundation

/// Read-only access to the virtual disk inside a .vhd / .vhdx image. Rufus mounts these through
/// Windows' virtual disk service (VhdMountImageAndGetSize); this reader exposes the same disk view:
/// fixed, dynamic and differencing VHD and VHDX. As Windows does when it attaches an image:
/// - a differencing disk's parent is found through its parent locators (relative path first, then absolute) and
///   checked against the child's link to it, and the chain is read through;
/// - a VHDX whose log was not replayed (an unclean shutdown) is replayed, here in memory: the file is never written;
/// - the sector bitmaps of dynamic VHD blocks are honoured (unused sectors read as zeroes).
public final class VirtualDiskReader {
    public enum Kind { case vhdFixed, vhdDynamic, vhdDifferencing, vhdx, vhdxDifferencing }
    public private(set) var kind: Kind = .vhdFixed
    /// Virtual disk size (img_report.projected_size)
    public private(set) var size: UInt64 = 0
    /// The parent of a differencing disk
    public private(set) var parent: VirtualDiskReader?
    public let path: String
    private let fd: Int32
    private let fileSize: UInt64
    // VHD dynamic and differencing
    private var vhdBAT: [UInt32] = []
    private var vhdBlockSize: UInt64 = 0
    private var vhdBitmapSize: UInt64 = 0
    // VHDX
    private var vhdxBAT: [UInt64] = []
    private var vhdxBlockSize: UInt64 = 0
    private var vhdxChunkRatio: Int = 0
    private var vhdxLogicalSector: UInt64 = 512
    /// VHDX log replay: the writes the log holds, in order, applied over every read of the file
    private var logWrites: [LogWrite] = []
    /// The file size after the replay (LastFileOffset of the log's head entry)
    private var replayedFileSize: UInt64 = 0
    // Sector bitmap of the last block read (sequential reads use one at a time)
    private var bitmapCache: (key: UInt64, bits: Data)?
    private let lock = NSLock()

    /// Opens an image file read-only and returns its descriptor. The privileged helper passes one that opens as the
    /// user, since a parent path comes from inside the image.
    public typealias Opener = (String) throws -> Int32

    /// Windows has no documented depth limit; this only stops locator loops
    public static let maxChainDepth = 32

    public struct Failure: Error, CustomStringConvertible { public let description: String }

    struct LogWrite { let offset: UInt64; let length: UInt64; let data: Data? }   // data nil: zeroes

    public convenience init(path: String, opener: Opener? = nil) throws {
        try self.init(path: path, opener: opener ?? Self.plainOpen, depth: 0)
    }

    static func plainOpen(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(description: "Could not open '\(path)': \(String(cString: strerror(errno)))") }
        return fd
    }

    private init(path: String, opener: Opener, depth: Int) throws {
        guard depth < Self.maxChainDepth else { throw Failure(description: "Differencing chain too deep") }
        self.path = path
        fd = try opener(path)
        var st = stat()
        fstat(fd, &st)
        fileSize = UInt64(max(st.st_size, 0))
        replayedFileSize = fileSize
        do {
            let head = try Self.pread(fd, 8, 0)
            if head == Data("vhdxfile".utf8) {
                let parentLocator = try parseVHDX()
                size = vhdxSize
                if let loc = parentLocator {
                    kind = .vhdxDifferencing
                    parent = try Self.openVHDXParent(loc, child: path, opener: opener, depth: depth)
                } else {
                    kind = .vhdx
                    parent = nil
                }
            } else {
                guard fileSize >= 512 else { throw Failure(description: "Not a VHD image") }
                var footerSize: UInt64 = 512
                var footer = try Self.pread(fd, 512, fileSize - 512)
                if footer.prefix(8) != Data("conectix".utf8) {
                    // Pre-2004 images use a 511-byte footer
                    footerSize = 511
                    footer = try Self.pread(fd, 511, fileSize - 511)
                    guard footer.prefix(8) == Data("conectix".utf8) else { throw Failure(description: "Not a VHD image") }
                }
                size = footer.be64(48)
                vhdUniqueID = footer.subdata(in: 68..<84)
                switch footer.be32(60) {
                case 2:
                    kind = .vhdFixed
                    parent = nil
                    guard size <= fileSize - footerSize else { throw Failure(description: "Bad VHD footer") }
                case 3, 4:
                    let hdrOff = footer.be64(16)
                    let hdr = try Self.pread(fd, 1024, hdrOff)
                    guard hdr.prefix(8) == Data("cxsparse".utf8) else { throw Failure(description: "Bad VHD dynamic header") }
                    let tableOff = hdr.be64(16)
                    let entries = Int(hdr.be32(28))
                    vhdBlockSize = UInt64(hdr.be32(32))
                    // Whole sectors, and a BAT that is in the file
                    guard vhdBlockSize >= 512, vhdBlockSize % 512 == 0, UInt64(entries) * 4 <= fileSize else {
                        throw Failure(description: "Bad VHD dynamic header")
                    }
                    vhdBitmapSize = ((vhdBlockSize / 512 / 8) + 511) / 512 * 512
                    let t = try Self.pread(fd, entries * 4, tableOff)
                    vhdBAT = (0..<entries).map { t.be32($0 * 4) }
                    if footer.be32(60) == 3 {
                        kind = .vhdDynamic
                        parent = nil
                    } else {
                        kind = .vhdDifferencing
                        parent = try Self.openVHDParent(hdr, fd: fd, child: path, opener: opener, depth: depth)
                    }
                default:
                    throw Failure(description: "Unknown VHD disk type")
                }
            }
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(fd) }

    /// Read `count` bytes of the virtual disk at `offset` into `buf` (unallocated areas read as zeroes, or from the
    /// parent of a differencing disk).
    public func read(into buf: UnsafeMutableRawBufferPointer, at offset: UInt64) throws {
        var done = 0
        while done < buf.count {
            let pos = offset + UInt64(done)
            guard pos < size else { memset(buf.baseAddress! + done, 0, buf.count - done); return }
            let want = Int(min(UInt64(buf.count - done), size - pos))
            let (source, run) = try map(pos, want)
            let dst = UnsafeMutableRawBufferPointer(start: buf.baseAddress! + done, count: run)
            switch source {
            case .file(let fileOff): try readFile(into: dst, at: fileOff)
            case .zero: memset(dst.baseAddress!, 0, run)
            case .parent:
                if let parent { try parent.read(into: dst, at: pos) } else { memset(dst.baseAddress!, 0, run) }
            }
            done += run
        }
    }

    enum Source: Equatable { case file(UInt64), zero, parent }

    /// Where virtual offset `pos` is and the length (≤ want) of the run with the same source.
    func map(_ pos: UInt64, _ want: Int) throws -> (Source, Int) {
        switch kind {
        case .vhdFixed:
            return (.file(pos), want)
        case .vhdDynamic, .vhdDifferencing:
            let block = Int(pos / vhdBlockSize), inBlock = pos % vhdBlockSize
            let run = min(want, Int(vhdBlockSize - inBlock))
            let absent: Source = kind == .vhdDifferencing ? .parent : .zero
            guard block < vhdBAT.count, vhdBAT[block] != 0xFFFF_FFFF else { return (absent, run) }
            let blockOff = UInt64(vhdBAT[block]) * 512
            // VHD specification, "Sector Bitmap": one bit per sector, most significant bit first; 1 = the sector is
            // in this block, 0 = unused (dynamic) or in the parent (differencing)
            let bits = try bitmap(key: blockOff) { try self.readMeta(Int(self.vhdBitmapSize), blockOff) }
            let (present, n) = Self.bitRun(bits, first: inBlock / 512, max: run, sector: 512, offsetInSector: pos % 512, msbFirst: true)
            return (present ? .file(blockOff + vhdBitmapSize + inBlock) : absent, n)
        case .vhdx, .vhdxDifferencing:
            let block = Int(pos / vhdxBlockSize), inBlock = pos % vhdxBlockSize
            let run = min(want, Int(vhdxBlockSize - inBlock))
            let entry = block + block / vhdxChunkRatio
            let diff = kind == .vhdxDifferencing
            guard entry < vhdxBAT.count else { return (diff ? .parent : .zero, run) }
            let e = vhdxBAT[entry]
            // FileOffsetMB is 44 bits wide: keep the offset an off_t
            guard e >> 20 < 1 << 42 else { throw Failure(description: "Read error: block outside the image") }
            switch e & 7 {
            case 6:                                                  // PAYLOAD_BLOCK_FULLY_PRESENT
                return (.file((e >> 20) << 20 + inBlock), run)
            case 7 where diff:                                       // PAYLOAD_BLOCK_PARTIALLY_PRESENT
                // MS-VHDX 2.5.2: the chunk's sector bitmap block, one bit per logical sector, least significant first
                let chunk = block / vhdxChunkRatio
                let sbEntry = chunk * (vhdxChunkRatio + 1) + vhdxChunkRatio
                guard sbEntry < vhdxBAT.count, vhdxBAT[sbEntry] & 7 == 6, vhdxBAT[sbEntry] >> 20 < 1 << 42 else {
                    throw Failure(description: "Read error: missing sector bitmap")
                }
                let sbOff = (vhdxBAT[sbEntry] >> 20) << 20
                let bits = try bitmap(key: sbOff) { try self.readMeta(1 << 20, sbOff) }
                let sectorsPerChunk = UInt64(1) << 23
                let first = (pos / vhdxLogicalSector) % sectorsPerChunk
                let (present, n) = Self.bitRun(bits, first: first, max: run, sector: vhdxLogicalSector,
                                               offsetInSector: pos % vhdxLogicalSector, msbFirst: false)
                return (present ? .file((e >> 20) << 20 + inBlock) : .parent, n)
            case 7:
                return (.file((e >> 20) << 20 + inBlock), run)
            case 2:                                                  // PAYLOAD_BLOCK_ZERO
                return (.zero, run)
            default:                                                 // NOT_PRESENT, UNDEFINED, UNMAPPED
                return (diff ? .parent : .zero, run)
            }
        }
    }

    /// The state of the sector at bit `first` and how many bytes (≤ max) from `offsetInSector` share it.
    static func bitRun(_ bits: Data, first: UInt64, max: Int, sector: UInt64, offsetInSector: UInt64, msbFirst: Bool) -> (Bool, Int) {
        func bit(_ i: UInt64) -> Bool {
            let byteIndex = Int(i / 8)
            guard byteIndex < bits.count else { return false }
            let b = bits[bits.startIndex + byteIndex]
            return b & (msbFirst ? UInt8(0x80) >> (i % 8) : UInt8(1) << (i % 8)) != 0
        }
        let state = bit(first)
        var n = Int(sector - offsetInSector)
        var i = first + 1
        while n < max && bit(i) == state { n += Int(sector); i += 1 }
        return (state, Swift.min(n, max))
    }

    private func bitmap(key: UInt64, _ load: () throws -> Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if let c = bitmapCache, c.key == key { return c.bits }
        let d = try load()
        bitmapCache = (key, d)
        return d
    }

    // MARK: File access (with the VHDX log replayed over it)

    private func readFile(into dst: UnsafeMutableRawBufferPointer, at off: UInt64) throws {
        guard off <= UInt64(off_t.max) - UInt64(dst.count) else { throw Failure(description: "Read error: offset out of range") }
        var r = 0
        while r < dst.count {
            let n = Darwin.pread(fd, dst.baseAddress! + r, dst.count - r, off_t(off) + off_t(r))
            if n == 0 { break }
            guard n > 0 else { throw Failure(description: "Read error: \(String(cString: strerror(errno)))") }
            r += n
        }
        if r < dst.count {
            // Past the end of the file: only what the log extends it by reads (as zeroes)
            guard off + UInt64(dst.count) <= replayedFileSize else { throw Failure(description: "Read error: short read") }
            memset(dst.baseAddress! + r, 0, dst.count - r)
        }
        let end = off + UInt64(dst.count)
        for w in logWrites where w.offset < end && w.offset + w.length > off {
            let s = Swift.max(w.offset, off), e = Swift.min(w.offset + w.length, end)
            let to = dst.baseAddress! + Int(s - off)
            if let d = w.data {
                _ = d.withUnsafeBytes { memcpy(to, $0.baseAddress! + Int(s - w.offset), Int(e - s)) }
            } else {
                memset(to, 0, Int(e - s))
            }
        }
    }

    private func readMeta(_ count: Int, _ off: UInt64) throws -> Data {
        var d = Data(count: count)
        do { try d.withUnsafeMutableBytes { try readFile(into: $0, at: off) } } catch {
            throw Failure(description: "Short read in virtual disk metadata")
        }
        return d
    }

    private static func pread(_ fd: Int32, _ count: Int, _ off: UInt64) throws -> Data {
        guard off <= UInt64(off_t.max) - UInt64(count) else { throw Failure(description: "Short read in virtual disk metadata") }
        var d = Data(count: count)
        let n = d.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress!, count, off_t(off)) }
        guard n == count else { throw Failure(description: "Short read in virtual disk metadata") }
        return d
    }

    // MARK: VHDX

    private var vhdxSize: UInt64 = 0
    /// DataWriteGuid of the current header: what a child's parent_linkage names
    private(set) var dataWriteGUID = Data()

    static let parentLocatorGUID = guidLE("A8D35F2D-B30B-454D-ABF7-D3D84834AB0C")
    static let vhdxLocatorTypeGUID = guidLE("B04AEFB7-D19E-4A81-B789-25B8E9445913")

    /// Parses the headers, replays the log, reads the region table, metadata and BAT. Returns the parent locator's
    /// key/value pairs of a differencing image.
    private func parseVHDX() throws -> [String: String]? {
        // Current header (MS-VHDX 2.2.2.1): a valid checksum and the highest sequence number. Headers without a
        // checksum are taken by their signature only when neither has one, as before.
        let hs = try [Self.pread(fd, 4096, 64 * 1024), Self.pread(fd, 4096, 128 * 1024)].filter { $0.prefix(4) == Data("head".utf8) }
        let valid = hs.filter { Self.checksumOK($0, at: 4) }
        guard let h = (valid.isEmpty ? hs : valid).max(by: { $0.le64(8) < $1.le64(8) }) else {
            throw Failure(description: "Bad VHDX header")
        }
        dataWriteGUID = h.subdata(in: 32..<48)
        let logGUID = h.subdata(in: 48..<64)
        if logGUID != Data(count: 16) {
            try replayLog(guid: logGUID, offset: h.le64(72), length: UInt64(h.le32(68)))
        }
        let rt = try readMeta(64 * 1024, 192 * 1024)
        guard rt.prefix(4) == Data("regi".utf8) else { throw Failure(description: "Bad VHDX region table") }
        let batGUID = Self.guidLE("2DC27766-F623-4200-9D64-115E9BFD4A08")
        let metaGUID = Self.guidLE("8B7CA206-4790-4B9A-B8FE-575F050F886E")
        var batOff: UInt64 = 0, batLen = 0, metaOff: UInt64 = 0, metaLen = 0
        // At most 2047 entries fit in the 64 KB table (VHDX specification 2.3)
        guard rt.le32(8) <= 2047 else { throw Failure(description: "Bad VHDX region table") }
        for i in 0..<Int(rt.le32(8)) {
            let b = 16 + i * 32
            let g = rt.subdata(in: b..<(b + 16))
            if g == batGUID { batOff = rt.le64(b + 16); batLen = Int(rt.le32(b + 24)) }
            if g == metaGUID { metaOff = rt.le64(b + 16); metaLen = Int(rt.le32(b + 24)) }
        }
        guard batOff != 0, metaOff != 0 else { throw Failure(description: "VHDX regions missing") }
        guard UInt64(batLen) <= replayedFileSize else { throw Failure(description: "Bad VHDX region table") }
        let meta = try readMeta(64 * 1024, metaOff)
        guard meta.prefix(8) == Data("metadata".utf8) else { throw Failure(description: "Bad VHDX metadata") }
        var size: UInt64 = 0, logical: UInt64 = 512, hasParent = false, blockSize: UInt64 = 0
        var locator: (off: UInt64, len: Int)?
        guard meta.le16(10) <= 2047 else { throw Failure(description: "Bad VHDX metadata") }
        for i in 0..<Int(meta.le16(10)) {
            let b = 32 + i * 32
            let g = meta.subdata(in: b..<(b + 16)), off = Int(meta.le32(b + 16)), len = Int(meta.le32(b + 20))
            if g == Self.parentLocatorGUID {
                guard len >= 20, len <= max(metaLen, 64 * 1024) else { throw Failure(description: "Bad VHDX parent locator") }
                locator = (metaOff + UInt64(off), len)
                continue
            }
            let item = try readMeta(8, metaOff + UInt64(off))
            switch g {
            case Self.guidLE("CAA16737-FA36-4D43-B3B6-33F0AA44E76B"):
                blockSize = UInt64(item.le32(0)); hasParent = (item.le32(4) & 2) != 0
            case Self.guidLE("2FA54224-CD1B-4876-B211-5DBED83BF4B8"): size = item.le64(0)
            case Self.guidLE("8141BF1D-A96F-4709-BA47-F233A8FAAB5F"): logical = UInt64(item.le32(0))
            default: break
            }
        }
        guard blockSize > 0, size > 0 else { throw Failure(description: "VHDX metadata incomplete") }
        // VHDX specification 2.6.2: a block size of 1 MB to 256 MB, a power of 2; 512- or 4096-byte logical sectors;
        // at most 64 TB
        guard blockSize >= 1 << 20, blockSize <= 1 << 28, blockSize & (blockSize - 1) == 0, logical == 512 || logical == 4096,
              size <= 64 << 40 else { throw Failure(description: "Bad VHDX metadata") }
        vhdxBlockSize = blockSize
        vhdxLogicalSector = logical
        vhdxChunkRatio = Int((UInt64(1) << 23) * logical / blockSize)
        vhdxSize = size
        let raw = try readMeta(batLen, batOff)
        vhdxBAT = (0..<(batLen / 8)).map { raw.le64($0 * 8) }
        guard hasParent else { return nil }
        guard let locator else { throw Failure(description: "Differencing VHDX without a parent locator") }
        return try Self.parseParentLocator(readMeta(locator.len, locator.off))
    }

    /// MS-VHDX 2.6.2.6: the parent locator's key/value pairs (UTF-16LE).
    static func parseParentLocator(_ d: Data) throws -> [String: String] {
        guard d.count >= 20, d.subdata(in: 0..<16) == vhdxLocatorTypeGUID else { throw Failure(description: "Bad VHDX parent locator") }
        let count = Int(d.le16(18))
        guard 20 + count * 12 <= d.count else { throw Failure(description: "Bad VHDX parent locator") }
        var out: [String: String] = [:]
        for i in 0..<count {
            let b = 20 + i * 12
            let ko = Int(d.le32(b)), vo = Int(d.le32(b + 4)), kl = Int(d.le16(b + 8)), vl = Int(d.le16(b + 10))
            guard ko + kl <= d.count, vo + vl <= d.count,
                  let k = String(data: d.subdata(in: ko..<ko + kl), encoding: .utf16LittleEndian),
                  let v = String(data: d.subdata(in: vo..<vo + vl), encoding: .utf16LittleEndian) else {
                throw Failure(description: "Bad VHDX parent locator")
            }
            out[k] = v
        }
        return out
    }

    private static func openVHDXParent(_ loc: [String: String], child: String, opener: Opener, depth: Int) throws -> VirtualDiskReader {
        guard let linkage = loc["parent_linkage"] else { throw Failure(description: "VHDX parent locator has no parent_linkage") }
        let links = [linkage, loc["parent_linkage2"]].compactMap { $0.flatMap { UUID(uuidString: $0.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))) } }
        // Windows tries relative_path, then volume_path, then absolute_win32_path; a volume GUID path has no meaning
        // on macOS
        let candidates = [loc["relative_path"], loc["absolute_win32_path"]].compactMap { $0 }
        var why = "not found"
        for c in candidates {
            guard let p = resolveParentPath(c, child: child, relative: c == loc["relative_path"]) else { continue }
            guard let r = try? VirtualDiskReader(path: p, opener: opener, depth: depth + 1) else { continue }
            if links.contains(where: { guidLE($0.uuidString) == r.dataWriteGUID }) { return r }
            why = "'\(p)' is not the parent it was made from"
        }
        throw Failure(description: "Could not open the parent of the differencing image (\(candidates.joined(separator: ", "))): \(why)")
    }

    // MARK: VHDX log replay (MS-VHDX 2.3)

    private func replayLog(guid: Data, offset: UInt64, length: UInt64) throws {
        let bad = Failure(description: "VHDX log is corrupt")
        guard length >= 1 << 20, length % (1 << 20) == 0, offset % (1 << 20) == 0, offset >= 1 << 20,
              offset + length <= fileSize else { throw bad }
        let log = try Self.pread(fd, Int(length), offset)
        let sectors = Int(length / 4096)
        func sector(_ i: Int) -> Data { let s = (i % sectors) * 4096; return log.subdata(in: s..<s + 4096) }

        struct Entry { let start: Int; let sectors: Int; let seq: UInt64; let tail: Int; let flushed: UInt64; let last: UInt64; let writes: [LogWrite] }
        // One entry at sector `start`, or nil when it is not a valid entry of this log (2.3.1)
        func entry(at start: Int) -> Entry? {
            let h = sector(start)
            guard h.prefix(4) == Data("loge".utf8) else { return nil }
            let len = Int(h.le32(8)), tail = Int(h.le32(12)), seq = h.le64(16), count = Int(h.le32(24))
            guard len >= 4096, len % 4096 == 0, len <= Int(length), tail % 4096 == 0, tail < Int(length),
                  h.subdata(in: 32..<48) == guid, 64 + 32 * count <= len else { return nil }
            var bytes = Data(capacity: len)
            for i in 0..<(len / 4096) { bytes.append(sector(start + i)) }
            guard Self.checksumOK(bytes, at: 4) else { return nil }
            let descSectors = (64 + 32 * count + 4095) / 4096
            var dataSector = start + descSectors
            var writes: [LogWrite] = []
            for i in 0..<count {
                let d = bytes.subdata(in: 64 + 32 * i ..< 96 + 32 * i)
                guard d.le64(24) == seq else { return nil }
                let fileOff = d.le64(16)
                if d.prefix(4) == Data("zero".utf8) {
                    let zl = d.le64(8)
                    guard zl % 4096 == 0, fileOff % 4096 == 0 else { return nil }
                    writes.append(LogWrite(offset: fileOff, length: zl, data: nil))
                } else if d.prefix(4) == Data("desc".utf8) {
                    guard fileOff % 4096 == 0, dataSector < start + len / 4096 else { return nil }
                    let s = sector(dataSector)
                    guard s.prefix(4) == Data("data".utf8), UInt64(s.le32(4)) << 32 | UInt64(s.le32(4092)) == seq else { return nil }
                    // The sector is the descriptor's 8 leading bytes, the 4084 data bytes and its 4 trailing bytes
                    var full = d.subdata(in: 8..<16)
                    full.append(s.subdata(in: 8..<4092))
                    full.append(d.subdata(in: 4..<8))
                    writes.append(LogWrite(offset: fileOff, length: 4096, data: full))
                    dataSector += 1
                } else {
                    return nil
                }
            }
            guard dataSector == start + len / 4096 else { return nil }
            return Entry(start: start, sectors: len / 4096, seq: seq, tail: tail / 4096, flushed: h.le64(48), last: h.le64(56), writes: writes)
        }

        // 2.3.3: find the active sequence, the valid sequence with the highest sequence number. A sequence is
        // consecutive entries with consecutive sequence numbers, valid when its head's tail is one of its entries.
        var active: [Entry]?
        var start = 0
        while start < sectors {
            var seqEntries: [Entry] = []
            var at = start
            while seqEntries.count < sectors, let e = entry(at: at),
                  seqEntries.last.map({ e.seq == $0.seq &+ 1 }) ?? true {
                seqEntries.append(e)
                at += e.sectors
                if at - start >= sectors { break }                 // went around the whole log
            }
            if let head = seqEntries.last, let t = seqEntries.firstIndex(where: { $0.start % sectors == head.tail }) {
                let s = Array(seqEntries[t...])
                if active == nil || head.seq > active!.last!.seq { active = s }
            }
            start += seqEntries.isEmpty ? 1 : seqEntries.reduce(0) { $0 + $1.sectors }
        }
        guard let active, let head = active.last else { throw bad }
        // 2.3.3: a file shorter than FlushedFileOffset lost data the log does not hold
        guard head.flushed <= fileSize else { throw bad }
        logWrites = active.flatMap(\.writes)
        replayedFileSize = max(fileSize, head.last)
    }

    // MARK: VHD differencing

    private var vhdUniqueID = Data()

    private static func openVHDParent(_ hdr: Data, fd: Int32, child: String, opener: Opener, depth: Int) throws -> VirtualDiskReader {
        let parentID = hdr.subdata(in: 40..<56)
        // Parent locator entries (hdr 576 + 24 * i): platform code, data space, data length, reserved, data offset.
        // Windows uses W2ru (relative path) first, then W2ku (absolute path); both are UTF-16LE.
        var paths: [(Int, String, Bool)] = []
        for i in 0..<8 {
            let b = 576 + 24 * i
            let code = hdr.subdata(in: b..<b + 4), len = Int(hdr.be32(b + 8)), off = hdr.be64(b + 16)
            let rank = code == Data("W2ru".utf8) ? 0 : (code == Data("W2ku".utf8) ? 1 : -1)
            guard rank >= 0, len > 0, len <= 64 * 1024 else { continue }
            guard let raw = try? pread(fd, len, off), let s = String(data: raw, encoding: .utf16LittleEndian) else { continue }
            paths.append((rank, s.trimmingCharacters(in: CharacterSet(charactersIn: "\0")), rank == 0))
        }
        paths.sort { $0.0 < $1.0 }
        var why = "not found"
        for (_, s, relative) in paths {
            guard let p = resolveParentPath(s, child: child, relative: relative) else { continue }
            guard let r = try? VirtualDiskReader(path: p, opener: opener, depth: depth + 1) else { continue }
            if r.vhdUniqueID == parentID { return r }
            why = "'\(p)' is not the parent it was made from"
        }
        throw Failure(description: "Could not open the parent of the differencing image (\(paths.map(\.1).joined(separator: ", "))): \(why)")
    }

    /// A parent path from a locator, as a macOS path: relative ones against the child's directory. MacRufus
    /// deviation: drive-letter, UNC and volume paths name Windows locations and are skipped.
    static func resolveParentPath(_ s: String, child: String, relative: Bool) -> String? {
        var p = s.replacingOccurrences(of: "\\", with: "/")
        guard !p.isEmpty else { return nil }
        if relative && !p.hasPrefix("/") {
            if p.hasPrefix("./") { p.removeFirst(2) }
            p = URL(fileURLWithPath: child).deletingLastPathComponent().appendingPathComponent(p).standardizedFileURL.path
        }
        guard p.hasPrefix("/"), !p.hasPrefix("//") else { return nil }
        return p
    }

    // MARK: Checksums and GUIDs

    /// CRC-32C (Castagnoli) of `d` with its 4-byte checksum field at `at` taken as zero, compared with that field.
    static func checksumOK(_ d: Data, at: Int) -> Bool {
        var z = d
        let stored = d.le32(at)
        z.replaceSubrange(z.startIndex + at ..< z.startIndex + at + 4, with: [0, 0, 0, 0])
        return crc32c(z) == stored
    }

    static let crc32cTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F6_3B78 : c >> 1 }
        return c
    }

    public static func crc32c(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        d.withUnsafeBytes { for b in $0 { c = crc32cTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) } }
        return ~c
    }

    static func guidLE(_ s: String) -> Data {
        let u = UUID(uuidString: s)!.uuid
        let b = [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
        return Data([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + b[8...])
    }
}

extension Data {
    func le16(_ o: Int) -> UInt16 { self[startIndex + o ..< startIndex + o + 2].reversed().reduce(0) { $0 << 8 | UInt16($1) } }
    func le32(_ o: Int) -> UInt32 { self[startIndex + o ..< startIndex + o + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) } }
    func le64(_ o: Int) -> UInt64 { self[startIndex + o ..< startIndex + o + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    func be32(_ o: Int) -> UInt32 { self[startIndex + o ..< startIndex + o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    func be64(_ o: Int) -> UInt64 { self[startIndex + o ..< startIndex + o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
}
