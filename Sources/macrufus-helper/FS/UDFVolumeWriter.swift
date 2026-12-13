import Foundation
import RufusCore

/// UDF written without mounting, as Windows' udfs.sys writes the calls Rufus makes on a UDF volume it formatted
/// (autorun.inf and autorun.ico in the root): Extended File Entries with Windows' implementation identifier,
/// small files embedded in their entry, directories' File Identifier Descriptors embedded in theirs, unique IDs
/// from the Logical Volume Integrity Descriptor, file entries in the lowest free blocks and data from one hundredth
/// of the partition on, and the integrity descriptor's counts, free space and identifier updated at dismount (all
/// measured in WinPE, docs/TESTING.md). macOS' UDF driver is not used: it stamps "*Apple macOS UDF FS", the user's
/// uid, a Finder info extended attribute and a com.apple.provenance stream into what it writes.
final class UDFVolumeWriter: VolumeWriter {
    let device: String
    private let dev: RawDevice
    private let readOnly: Bool
    private let e: RufusEmitter?

    let bs: Int
    private let partStart: Int, partLength: Int
    private let lvidBlock: Int
    private var lvid: [UInt8]
    private let bitmapBlock: Int
    private var bitmap: [UInt8]
    private var dirtyBitmap = Set<Int>()
    private var dataHint: Int
    /// Keyed by upper case UTF-16 paths (VolumeNameKey), never by String
    private var dirs: [VolumeNameKey: Dir] = [:]
    private var files = 0, dirCount = 0
    private var changed = false
    private var finished = false
    var now: () -> Date = Date.init

    /// The implementation identifier udfs.sys writes ("*Microsoft Windows", OS class 6 = Windows NT, version 10)
    static let implID: [UInt8] = [0] + Array("*Microsoft Windows".utf8) + [UInt8](repeating: 0x20, count: 5)
        + [6, 0, 0, 0, 0x0A, 0, 0, 0]

    final class Dir {
        var path: VolumeNameKey
        let block: Int          // partition block of the directory's (Extended) File Entry
        var fe: [UInt8]         // the entry, header up to the allocation descriptors
        /// The File Identifier Descriptors: embedded in the entry while they fit, else in `extents`
        var fids: [UInt8] { didSet { parsed = nil; names = nil } }
        /// The blocks holding the descriptors of a directory too big for its entry (short_ad)
        var extents: [(start: Int, count: Int)] = []
        var dirty = false
        /// fids(), and the live entries by up-cased name: a directory of thousands of entries is not re-parsed
        /// for every lookup
        var parsed: [FID]?
        var names: [[UInt16]: FID]?
        init(path: VolumeNameKey, block: Int, fe: [UInt8], fids: [UInt8]) { self.path = path; self.block = block; self.fe = fe; self.fids = fids }
    }

    struct FID {
        var offset: Int
        var length: Int
        var chars: UInt8
        var icb: Int
        var name: [UInt16]
        var isDirectory: Bool { chars & 0x02 != 0 }
    }

    init(device: String, readOnly: Bool = false, e: RufusEmitter? = nil) throws {
        var d = device
        if !d.hasPrefix("/dev/") { d = "/dev/" + d }
        if !d.hasPrefix("/dev/r") { d = "/dev/r" + d.dropFirst(5) }
        self.device = d
        self.readOnly = readOnly
        self.e = e
        dev = try RawDevice(d, write: !readOnly)
        let ss = Int(dev.sectorSize)
        func u16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ b: [UInt8], _ o: Int) -> Int { u16(b, o) | u16(b, o + 2) << 16 }
        // Anchor at sector 256, then the main Volume Descriptor Sequence
        let avdp = [UInt8](try dev.read(at: UInt64(256 * ss), count: ss))
        guard u16(avdp, 0) == 2 else { throw IOErr("\(d): no UDF anchor") }
        let vdsLen = u32(avdp, 16), vdsLoc = u32(avdp, 20)
        var pd: [UInt8]? = nil, lvd: [UInt8]? = nil
        for i in 0..<max(1, vdsLen / ss) {
            let b = [UInt8](try dev.read(at: UInt64((vdsLoc + i) * ss), count: ss))
            let id = u16(b, 0)
            if id == 5 && pd == nil { pd = b }
            if id == 6 && lvd == nil { lvd = b }
            if id == 8 { break }
        }
        guard let pd, let lvd else { throw IOErr("\(d): no UDF partition / logical volume descriptor") }
        bs = u32(lvd, 212)
        guard bs == ss else { throw IOErr("\(d): UDF block size \(bs) on \(ss)-byte sectors") }
        partStart = u32(pd, 188); partLength = u32(pd, 192)
        // Partition header: the unallocated space bitmap
        guard u32(pd, 64) > 0 else { throw IOErr("\(d): no UDF space bitmap") }
        bitmapBlock = u32(pd, 68)
        lvidBlock = u32(lvd, 436)
        lvid = [UInt8](try dev.read(at: UInt64(lvidBlock * bs), count: bs))
        guard u16(lvid, 0) == 9 else { throw IOErr("\(d): no UDF integrity descriptor") }
        let sbd = [UInt8](try dev.read(at: UInt64((partStart + bitmapBlock) * bs), count: bs))
        guard u16(sbd, 0) == 264 else { throw IOErr("\(d): bad UDF space bitmap") }
        let bytes = u32(sbd, 20)
        let raw = [UInt8](try dev.read(at: UInt64((partStart + bitmapBlock) * bs), count: (24 + bytes + bs - 1) / bs * bs))
        bitmap = Array(raw[24..<24 + bytes])
        dataHint = partLength / 100
        files = u32(lvid, 120); dirCount = u32(lvid, 124)
        // File Set Descriptor, then the root directory
        let fsdBlock = u32(lvd, 252)
        let fsd = [UInt8](try dev.read(at: UInt64((partStart + fsdBlock) * bs), count: bs))
        guard u16(fsd, 0) == 256 else { throw IOErr("\(d): no UDF file set descriptor") }
        dirs[.root] = try loadDir(.root, block: u32(fsd, 404))
    }

    // MARK: - Blocks

    private func isFree(_ b: Int) -> Bool { bitmap[b >> 3] >> (b & 7) & 1 != 0 }
    private func setUsed(_ b: Int, _ used: Bool) {
        if used { bitmap[b >> 3] &= ~(1 << UInt8(b & 7)) } else { bitmap[b >> 3] |= 1 << UInt8(b & 7) }
        dirtyBitmap.insert((24 + (b >> 3)) / bs)
        let free = le32(lvid, 80) &+ (used ? UInt32.max : 1)
        put32(&lvid, 80, free)
    }

    /// A file entry: the lowest free block (udfs.sys put them in blocks 1 and 2).
    private func allocateEntry() throws -> Int {
        for b in 0..<partLength where isFree(b) { setUsed(b, true); return b }
        throw IOErr("\(device): the volume is full")
    }

    /// File data: `count` blocks, a contiguous run from the data hint (one hundredth of the partition at first).
    private func allocateData(_ count: Int) throws -> [(start: Int, count: Int)] {
        var runs: [(start: Int, count: Int)] = []
        var left = count
        var b = dataHint, scanned = 0
        // A single run when there is one
        var run = 0, s = b
        while scanned < partLength && run < count {
            if b >= partLength { b = 0; run = 0 }
            if isFree(b) { if run == 0 { s = b }; run += 1 } else { run = 0 }
            b += 1; scanned += 1
        }
        if run == count {
            runs = [(s, count)]
        } else {
            b = dataHint; scanned = 0
            while left > 0 && scanned < partLength {
                if b >= partLength { b = 0 }
                if isFree(b) {
                    if let l = runs.last, l.start + l.count == b { runs[runs.count - 1].count += 1 } else { runs.append((b, 1)) }
                    left -= 1
                }
                b += 1; scanned += 1
            }
            guard left == 0 else { throw IOErr("\(device): the volume is full") }
        }
        for r in runs { for k in r.start..<r.start + r.count { setUsed(k, true) } }
        dataHint = runs.last!.start + runs.last!.count
        return runs
    }

    private func blockOffset(_ b: Int) -> UInt64 { UInt64((partStart + b) * bs) }

    // MARK: - Descriptors

    private func le32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
    private func le16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    private func le64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(le32(b, o)) | UInt64(le32(b, o + 4)) << 32 }
    private func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    private func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { put16(&b, o, UInt16(v & 0xFFFF)); put16(&b, o + 2, UInt16(v >> 16)) }
    private func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { put32(&b, o, UInt32(v & 0xFFFF_FFFF)); put32(&b, o + 4, UInt32(v >> 32)) }

    /// CRC-ITU-T (polynomial 0x1021, initial 0), as ECMA-167 7.2.6
    static func crc(_ b: ArraySlice<UInt8>) -> UInt16 {
        var c: UInt16 = 0
        for x in b {
            c ^= UInt16(x) << 8
            for _ in 0..<8 { c = c & 0x8000 != 0 ? (c << 1) ^ 0x1021 : c << 1 }
        }
        return c
    }

    /// Descriptor tag: identifier, version 3, serial, CRC over the `length` bytes after the tag, location.
    private func tag(_ d: inout [UInt8], id: UInt16, serial: UInt16, location: Int, length: Int) {
        put16(&d, 0, id); put16(&d, 2, 3); d[5] = 0
        put16(&d, 6, serial)
        put16(&d, 8, Self.crc(d[16..<16 + length]))
        put16(&d, 10, UInt16(length))
        put32(&d, 12, UInt32(location))
        var sum: UInt8 = 0
        for i in 0..<16 where i != 4 { sum &+= d[i] }
        d[4] = sum
    }

    /// A UDF timestamp: local time, the time zone offset in minutes, down to microseconds.
    private func timestamp(_ t: Date) -> [UInt8] {
        let tz = TimeZone.current.secondsFromGMT(for: t) / 60
        let local = t.timeIntervalSince1970 + Double(tz * 60)
        let whole = local.rounded(.down)
        var us = Int(((local - whole) * 1_000_000).rounded(.down))
        us = min(us, 999_999)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: whole))
        var b = [UInt8](repeating: 0, count: 12)
        put16(&b, 0, 0x1000 | UInt16(bitPattern: Int16(tz)) & 0x0FFF)
        put16(&b, 2, UInt16(c.year!))
        b[4] = UInt8(c.month!); b[5] = UInt8(c.day!); b[6] = UInt8(c.hour!); b[7] = UInt8(c.minute!); b[8] = UInt8(c.second!)
        b[9] = UInt8(us / 10000); b[10] = UInt8(us / 100 % 100); b[11] = UInt8(us % 100)
        return b
    }

    private func loadDir(_ path: VolumeNameKey, block: Int) throws -> Dir {
        let fe = [UInt8](try dev.read(at: blockOffset(block), count: bs))
        guard le16(fe, 0) == 266 else { throw IOErr("\(device): /\(path): not an extended file entry") }
        let lea = Int(le32(fe, 208)), lad = Int(le32(fe, 212))
        switch le16(fe, 34) & 7 {
        case 3:
            return Dir(path: path, block: block, fe: Array(fe[0..<216 + lea]), fids: Array(fe[216 + lea..<216 + lea + lad]))
        case 0:
            // A directory grown out of its entry: its descriptors in the blocks of its short allocation descriptors
            let size = Int(le64(fe, 56))
            let runs = extents(fe)
            var b: [UInt8] = []
            for r in runs { b += [UInt8](try dev.read(at: blockOffset(r.start), count: r.count * bs)) }
            guard b.count >= size else { throw IOErr("\(device): /\(path): directory shorter than its size") }
            let d = Dir(path: path, block: block, fe: Array(fe[0..<216 + lea]), fids: Array(b[0..<size]))
            d.extents = runs
            return d
        default:
            throw IOErr("\(device): /\(path): directory with long or extended allocation descriptors")
        }
    }

    func fids(_ d: Dir) -> [FID] {
        if let p = d.parsed { return p }
        var out: [FID] = []
        var o = 0
        while o + 38 <= d.fids.count {
            let f = d.fids
            guard le16(f, o) == 257 else { break }
            let lfi = Int(f[o + 19]), liu = le16(f, o + 36)
            let len = (38 + liu + lfi + 3) & ~3
            var name: [UInt16] = []
            if lfi > 0 {
                let n = Array(f[o + 38 + liu..<o + 38 + liu + lfi])
                if n[0] == 8 { name = n.dropFirst().map { UInt16($0) } }
                else { name = stride(from: 1, to: n.count - 1, by: 2).map { UInt16(n[$0]) << 8 | UInt16(n[$0 + 1]) } }
            }
            out.append(FID(offset: o, length: len, chars: f[o + 18], icb: Int(le32(f, o + 24)), name: name))
            o += len
        }
        d.parsed = out
        return out
    }

    // MARK: - Paths

    /// Win32 path normalisation happens before any file system: trailing dots and spaces go, as on FAT and NTFS
    private func components(_ rel: String) throws -> [String] {
        VolumePath.split(try VolumePath.checked(rel, root: true)).map(FATNames.win32Component)
    }

    /// udfs.sys compares names up-cased one UTF-16 unit at a time (RtlUpcaseUnicodeString()): no String comparison,
    /// which would merge canonically equivalent names and expand "ß" to "SS"
    private func key(_ s: String) -> [UInt16] { FATNames.upcase(s) }

    private func find(_ d: Dir, _ name: String) -> FID? {
        if d.names == nil {
            var m: [[UInt16]: FID] = [:]
            for f in fids(d) where f.chars & 0x0C == 0 && !f.name.isEmpty {
                let k = f.name.map(FATNames.upcase)
                if m[k] == nil { m[k] = f }
            }
            d.names = m
        }
        return d.names![key(name)]
    }

    private func dir(_ comps: ArraySlice<String>) throws -> Dir? {
        guard var d = dirs[.root] else { return nil }
        var path = VolumeNameKey.root
        for c in comps {
            guard let f = find(d, c), f.isDirectory else { return nil }
            path = path.appending(key(c))
            if let cached = dirs[path] { d = cached; continue }
            let nd = try loadDir(path, block: f.icb)
            dirs[path] = nd
            d = nd
        }
        return d
    }

    private func parent(_ rel: String, create: Bool) throws -> (Dir, String) {
        let c = try components(rel)
        guard let name = c.last, !name.isEmpty else { throw IOErr("\(rel): no file name") }
        if create && c.count > 1 { try makeDirectory(c.dropLast().joined(separator: "/")) }
        guard let d = try dir(c.dropLast()) else { throw IOErr("\(rel): path not found") }
        return (d, name)
    }

    /// Appends a File Identifier Descriptor to `d` (embedded, as udfs.sys keeps a small directory) and stamps the
    /// directory's access, modification and attribute times.
    private func addFID(_ d: Dir, name: String, chars: UInt8, icb: Int, uniqueID: UInt32, at t: Date) throws {
        let u = Array(name.utf16)
        let n: [UInt8] = u.allSatisfy({ $0 < 0x100 }) ? [8] + u.map { UInt8($0) } : [16] + u.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        guard n.count <= 255 else { throw IOErr("\(name): name too long") }
        let len = (38 + n.count + 3) & ~3
        var f = [UInt8](repeating: 0, count: len)
        put16(&f, 16, 1)
        f[18] = chars; f[19] = UInt8(n.count)
        put32(&f, 20, UInt32(bs)); put32(&f, 24, UInt32(icb)); put16(&f, 28, 0)
        put32(&f, 32, uniqueID)
        f.replaceSubrange(38..<38 + n.count, with: n)
        tag(&f, id: 257, serial: UInt16(le16(d.fe, 6)), location: d.block, length: len - 16)
        // A directory that outgrows its entry moves to blocks of its own when it is written (finish())
        var (parsed, names) = (d.parsed, d.names)
        d.parsed = nil; d.names = nil
        let fid = FID(offset: d.fids.count, length: len, chars: chars, icb: icb, name: Array(name.utf16))
        d.fids += f
        // Appending keeps the parsed descriptors valid: extend them rather than parse the directory again
        if parsed != nil { parsed!.append(fid); d.parsed = parsed }
        if names != nil {
            let k = fid.name.map(FATNames.upcase)
            if chars & 0x0C == 0 && names![k] == nil { names![k] = fid }
            d.names = names
        }
        touch(d, at: t)
    }

    private func touch(_ d: Dir, at t: Date) {
        let ts = timestamp(t)
        d.fe.replaceSubrange(80..<92, with: ts); d.fe.replaceSubrange(92..<104, with: ts); d.fe.replaceSubrange(116..<128, with: ts)
        d.dirty = true
    }

    /// A new Extended File Entry (file type 4 directory / 5 file) at `block`, header only.
    private func newEntry(block: Int, type: UInt8, uniqueID: UInt64, at t: Date) -> [UInt8] {
        var fe = [UInt8](repeating: 0, count: 216)
        put16(&fe, 20, 4); put16(&fe, 24, 1); fe[27] = type
        put16(&fe, 34, 0x20)                       // archive
        put32(&fe, 36, 0xFFFF_FFFF); put32(&fe, 40, 0xFFFF_FFFF)
        put32(&fe, 44, type == 4 ? 0x3DEF : 0x7FFF)
        put16(&fe, 48, 1)
        let ts = timestamp(t)
        for o in [80, 92, 104, 116] { fe.replaceSubrange(o..<o + 12, with: ts) }
        put32(&fe, 128, 1)
        fe.replaceSubrange(168..<200, with: Self.implID)
        put64(&fe, 200, uniqueID)
        return fe
    }

    private func nextUniqueID() -> UInt64 {
        let id = UInt64(le32(lvid, 40)) | UInt64(le32(lvid, 44)) << 32
        put64(&lvid, 40, id + 1)
        return id
    }

    /// Writes an entry: header, allocation descriptors (or embedded data), padded to the block.
    private func writeEntry(_ fe: [UInt8], ad: [UInt8], block: Int, serial: UInt16) throws {
        var b = fe
        put32(&b, 208, UInt32(fe.count - 216))
        put32(&b, 212, UInt32(ad.count))
        b += ad
        tag(&b, id: 266, serial: serial, location: block, length: b.count - 16)
        b += [UInt8](repeating: 0, count: bs - b.count)
        try dev.writeOnce(Data(b), at: blockOffset(block))
    }

    private var serial: UInt16 { UInt16(le16(dirs[.root]!.fe, 6)) }

    // MARK: - VolumeWriter

    func makeDirectory(_ rel: String) throws {
        guard !readOnly else { throw IOErr("read-only") }
        let c = try components(rel)
        guard var d = dirs[.root] else { return }
        for (i, name) in c.enumerated() {
            if let f = find(d, name) {
                guard f.isDirectory, let nd = try dir(c[0...i]) else { throw IOErr("\(rel): a file is in the way") }
                d = nd
                continue
            }
            let t = now()
            let block = try allocateEntry()
            let uid = nextUniqueID()
            var fe = newEntry(block: block, type: 4, uniqueID: uid, at: t)
            put16(&fe, 34, 0x23)
            let path = d.path.appending(key(name))
            let nd = Dir(path: path, block: block, fe: fe, fids: [])
            // The parent entry
            var p = [UInt8](repeating: 0, count: 40)
            put16(&p, 16, 1); p[18] = 0x0A
            put32(&p, 20, UInt32(bs)); put32(&p, 24, UInt32(d.block))
            put32(&p, 32, UInt32(truncatingIfNeeded: le32(d.fe, 200)))
            tag(&p, id: 257, serial: serial, location: block, length: 24)
            nd.fids = p
            nd.dirty = true
            try addFID(d, name: name, chars: 0x02, icb: block, uniqueID: UInt32(truncatingIfNeeded: uid), at: t)
            put16(&d.fe, 48, UInt16(le16(d.fe, 48) + 1))
            dirs[path] = nd
            dirCount += 1
            changed = true
            d = nd
        }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        guard !readOnly else { throw IOErr("read-only") }
        let (d, name) = try parent(rel, create: true)
        let t = now()
        if let old = find(d, name) {
            guard !old.isDirectory else { throw IOErr("\(rel): is a directory") }
            let fe = [UInt8](try dev.read(at: blockOffset(old.icb), count: bs))
            for r in extents(fe) { for k in r.start..<r.start + r.count { setUsed(k, false) } }
            var h = Array(fe[0..<216])
            put64(&h, 56, 0); put64(&h, 64, 0); put64(&h, 72, 0)
            changed = true
            return UDFFileSink(volume: self, block: old.icb, header: h, size: size, name: rel)
        }
        let block = try allocateEntry()
        let uid = nextUniqueID()
        let fe = newEntry(block: block, type: 5, uniqueID: uid, at: t)
        try addFID(d, name: name, chars: 0, icb: block, uniqueID: UInt32(truncatingIfNeeded: uid), at: t)
        files += 1
        changed = true
        let sink = UDFFileSink(volume: self, block: block, header: fe, size: size, name: rel)
        // The entry exists on the disk from the start, as CreateFile() makes it
        try writeEntry(fe, ad: [], block: block, serial: serial)
        return sink
    }

    /// The data runs of a file entry with short allocation descriptors.
    private func extents(_ fe: [UInt8]) -> [(start: Int, count: Int)] {
        guard le16(fe, 34) & 7 == 0 else { return [] }
        let lea = Int(le32(fe, 208)), lad = Int(le32(fe, 212))
        var out: [(start: Int, count: Int)] = []
        var o = 216 + lea
        while o + 8 <= 216 + lea + lad && o + 8 <= fe.count {
            let len = Int(le32(fe, o) & 0x3FFF_FFFF)
            if len > 0 { out.append((Int(le32(fe, o + 4)), (len + bs - 1) / bs)) }
            o += 8
        }
        return out
    }

    /// The sink's view: the file's final content goes in.
    fileprivate func finishFile(_ sink: UDFFileSink, data: [UInt8]?, runs: [(start: Int, count: Int)], size: UInt64) throws {
        var h = sink.header
        put64(&h, 56, size); put64(&h, 64, size)
        let ts = timestamp(now())
        h.replaceSubrange(80..<92, with: ts); h.replaceSubrange(92..<104, with: ts); h.replaceSubrange(116..<128, with: ts)
        h.replaceSubrange(168..<200, with: Self.implID)
        var ad: [UInt8]
        if let data {
            // Embedded in the entry
            put16(&h, 34, UInt16(le16(h, 34) & ~7) | 3)
            put64(&h, 72, 0)
            ad = data
        } else {
            put16(&h, 34, UInt16(le16(h, 34) & ~7))
            put64(&h, 72, UInt64(runs.reduce(0) { $0 + $1.count }))
            ad = []
            var left = size
            for r in runs {
                var start = r.start, count = r.count
                while count > 0 {
                    let n = min(count, (0x3FFF_FFFF / bs))
                    let len = min(UInt64(n * bs), left)
                    var s = [UInt8](repeating: 0, count: 8)
                    put32(&s, 0, UInt32(len)); put32(&s, 4, UInt32(start))
                    ad += s
                    left -= len; start += n; count -= n
                }
            }
        }
        try writeEntry(h, ad: ad, block: sink.block, serial: serial)
    }

    fileprivate func embeddedLimit() -> Int { bs - 216 }
    fileprivate func allocate(blocks: Int) throws -> [(start: Int, count: Int)] { try allocateData(blocks) }
    fileprivate func writeBlocks(_ runs: [(start: Int, count: Int)], _ data: UnsafeRawBufferPointer, at offset: Int) throws {
        // `offset` and `data.count` are block aligned. File data goes through WriteFileWithRetry(), as Rufus writes
        // files (dev.write); the metadata is the UDF driver's (writeOnce)
        var pos = offset, done = 0
        for r in runs {
            let rBytes = r.count * bs
            if pos >= rBytes { pos -= rBytes; continue }
            let n = min(rBytes - pos, data.count - done)
            try dev.write(UnsafeRawBufferPointer(rebasing: data[done..<done + n]), at: blockOffset(r.start) + UInt64(pos))
            done += n; pos = 0
            if done == data.count { break }
        }
    }

    func setTimes(_ rel: String, created c: Date?, modified: Date?, accessed: Date?) throws {
        let (d, name) = try parent(rel, create: false)
        guard let f = find(d, name) else { throw IOErr("\(rel): not found") }
        func apply(_ fe: inout [UInt8]) {
            if let c { fe.replaceSubrange(104..<116, with: timestamp(c)) }
            if let m = modified { fe.replaceSubrange(92..<104, with: timestamp(m)) }
            if let a = accessed { fe.replaceSubrange(80..<92, with: timestamp(a)) }
        }
        if f.isDirectory, let sub = try dir(try components(rel)[...]) {
            apply(&sub.fe); sub.dirty = true
            return
        }
        let fe = [UInt8](try dev.read(at: blockOffset(f.icb), count: bs))
        let lea = Int(le32(fe, 208)), lad = Int(le32(fe, 212))
        var h = Array(fe[0..<216 + lea])
        apply(&h)
        try writeEntry(h, ad: Array(fe[216 + lea..<216 + lea + lad]), block: f.icb, serial: serial)
        changed = true
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {
        let (d, name) = try parent(rel, create: false)
        guard let f = find(d, name) else { throw IOErr("\(rel): not found") }
        d.fids[f.offset + 18] = hidden ? f.chars | 0x01 : f.chars & ~0x01
        var fid = Array(d.fids[f.offset..<f.offset + f.length])
        tag(&fid, id: 257, serial: serial, location: d.block, length: f.length - 16)
        d.fids.replaceSubrange(f.offset..<f.offset + f.length, with: fid)
        d.dirty = true
        changed = true
    }

    func exists(_ rel: String) -> Bool {
        guard let c = try? components(rel) else { return false }
        if c.isEmpty { return true }
        guard let d = try? dir(c.dropLast()) else { return false }
        return find(d, c.last!) != nil
    }

    func remove(_ rel: String) throws {
        let (d, name) = try parent(rel, create: false)
        guard let f = find(d, name) else { return }
        guard !f.isDirectory else { throw IOErr("\(rel): is a directory") }
        let fe = [UInt8](try dev.read(at: blockOffset(f.icb), count: bs))
        for r in extents(fe) { for k in r.start..<r.start + r.count { setUsed(k, false) } }
        setUsed(f.icb, false)
        d.fids.removeSubrange(f.offset..<f.offset + f.length)
        touch(d, at: now())
        files -= 1
        changed = true
    }

    func rename(_ from: String, _ to: String) throws {
        let (d, name) = try parent(from, create: false)
        guard let f = find(d, name) else { throw IOErr("\(from): not found") }
        let (d2, name2) = try parent(to, create: true)
        // MoveFile() (and the CRT's rename()) fail when the new name exists; a new case of the same name is no clash
        if let old = find(d2, name2), old.offset != f.offset || d2 !== d { throw IOErr("rename \(to): File exists") }
        guard let f2 = find(d, name) else { throw IOErr("\(from): not found") }
        let uid = le32(d.fids, f2.offset + 32)
        d.fids.removeSubrange(f2.offset..<f2.offset + f2.length)
        try addFID(d2, name: name2, chars: f.chars, icb: f.icb, uniqueID: uid, at: now())
        touch(d, at: now())
        changed = true
        guard f.isDirectory else { return }
        // The directory and what is cached below it go by their new path
        let oldKey = d.path.appending(key(name))
        let newKey = d2.path.appending(key(name2))
        let moved = dirs.filter { oldKey.covers($0.key) }
        for k in moved.keys { dirs[k] = nil }
        for (k, c) in moved {
            c.path = oldKey.moving(k, to: newKey)
            dirs[c.path] = c
        }
        guard d2 !== d else { return }
        // Moved to another parent: its parent FID names the new parent, and the link counts (one per
        // subdirectory, as makeDirectory() counts them) follow it
        let m = try dirs[newKey] ?? loadDir(newKey, block: f.icb)
        dirs[newKey] = m
        if let p = fids(m).first, p.chars & 0x08 != 0 {
            var fid = Array(m.fids[p.offset..<p.offset + p.length])
            put32(&fid, 24, UInt32(d2.block))
            put32(&fid, 32, UInt32(truncatingIfNeeded: le32(d2.fe, 200)))
            tag(&fid, id: 257, serial: serial, location: m.block, length: p.length - 16)
            m.fids.replaceSubrange(p.offset..<p.offset + p.length, with: fid)
            m.dirty = true
        }
        put16(&d.fe, 48, UInt16(le16(d.fe, 48) - 1))
        put16(&d2.fe, 48, UInt16(le16(d2.fe, 48) + 1))
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let c = try components(rel)
        guard let name = c.last, let d = try dir(c.dropLast()), let f = find(d, name), !f.isDirectory else { return false }
        let fe = [UInt8](try dev.read(at: blockOffset(f.icb), count: bs))
        let size = Int(le32(fe, 56))
        let lea = Int(le32(fe, 208)), lad = Int(le32(fe, 212))
        if le16(fe, 34) & 7 == 3 {
            try Array(fe[216 + lea..<216 + lea + min(lad, size)]).withUnsafeBytes { try body($0) }
            return true
        }
        var left = size
        for r in extents(fe) where left > 0 {
            let n = min(left, r.count * bs)
            let data = try dev.read(at: blockOffset(r.start), count: (n + bs - 1) / bs * bs)
            try data.prefix(n).withUnsafeBytes { try body($0) }
            left -= n
        }
        return true
    }

    /// A directory's entry, with its File Identifier Descriptors embedded while they fit in the block, as udfs.sys
    /// keeps a small directory, else in blocks of their own described by short allocation descriptors (as file data
    /// is). MacRufus deviation: Windows was measured with small directories only (Rufus writes autorun.inf and
    /// autorun.ico to a UDF volume); where udfs.sys puts a grown directory's blocks was not, they come from the data
    /// allocator in one run.
    private func writeDirectory(_ d: Dir) throws {
        var h = d.fe
        let size = d.fids.count
        put64(&h, 56, UInt64(size)); put64(&h, 64, UInt64(size))
        h.replaceSubrange(168..<200, with: Self.implID)
        var f = d.fids
        if h.count + size <= bs {
            for r in d.extents { for k in r.start..<r.start + r.count { setUsed(k, false) } }
            d.extents = []
            put16(&h, 34, UInt16(le16(h, 34) & ~7) | 3)
            put64(&h, 72, 0)
            retag(&f) { _ in d.block }
            try writeEntry(h, ad: f, block: d.block, serial: serial)
            return
        }
        let need = (size + bs - 1) / bs
        if d.extents.reduce(0, { $0 + $1.count }) != need {
            for r in d.extents { for k in r.start..<r.start + r.count { setUsed(k, false) } }
            d.extents = try allocateData(need)
        }
        // The block each descriptor starts in is its tag location
        var starts: [Int] = []
        for r in d.extents { starts += Array(r.start..<r.start + r.count) }
        retag(&f) { starts[$0 / self.bs] }
        f += [UInt8](repeating: 0, count: need * bs - size)
        var o = 0
        var ad: [UInt8] = []
        for r in d.extents {
            try dev.writeOnce(Data(f[o..<o + r.count * bs]), at: blockOffset(r.start))
            var a = [UInt8](repeating: 0, count: 8)
            put32(&a, 0, UInt32(min(r.count * bs, size - o))); put32(&a, 4, UInt32(r.start))
            ad += a
            o += r.count * bs
        }
        put16(&h, 34, UInt16(le16(h, 34) & ~7))
        put64(&h, 72, UInt64(need))
        try writeEntry(h, ad: ad, block: d.block, serial: serial)
    }

    /// Recomputes every descriptor's tag for the block it is now in (its location, checksum and CRC).
    private func retag(_ f: inout [UInt8], location: (Int) -> Int) {
        var o = 0
        while o + 38 <= f.count, le16(f, o) == 257 {
            let len = (38 + le16(f, o + 36) + Int(f[o + 19]) + 3) & ~3
            var fid = Array(f[o..<o + len])
            tag(&fid, id: 257, serial: UInt16(le16(fid, 6)), location: location(o), length: len - 16)
            f.replaceSubrange(o..<o + len, with: fid)
            o += len
        }
    }

    /// Directories, the space bitmap and the integrity descriptor, as udfs.sys leaves them at dismount.
    func finish() throws {
        guard !finished else { return }
        finished = true
        guard !readOnly else { return }
        for d in dirs.values where d.dirty {
            try writeDirectory(d)
            d.dirty = false
        }
        for s in dirtyBitmap.sorted() {
            let sbdOff = blockOffset(bitmapBlock) + UInt64(s * bs)
            var b = [UInt8](try dev.read(at: sbdOff, count: bs))
            let first = s * bs - 24
            for i in 0..<bs where first + i >= 0 && first + i < bitmap.count { b[i] = bitmap[first + i] }
            try dev.writeOnce(Data(b), at: sbdOff)
        }
        if changed {
            lvid.replaceSubrange(16..<28, with: timestamp(now()))
            lvid.replaceSubrange(88..<120, with: Self.implID)
            put32(&lvid, 120, UInt32(files)); put32(&lvid, 124, UInt32(dirCount))
            let len = le16(lvid, 10)
            tag(&lvid, id: 9, serial: UInt16(le16(lvid, 6)), location: lvidBlock, length: len)
            try dev.writeOnce(Data(lvid), at: UInt64(lvidBlock * bs))
        }
        dev.sync()
    }
}

/// A file being written: small files end up embedded in their entry, larger ones in one run of blocks reserved
/// when the size is known (CreatePreallocatedFile()) or at close.
final class UDFFileSink: FileSink {
    unowned let volume: UDFVolumeWriter
    let block: Int
    let header: [UInt8]
    let name: String
    private let size: UInt64
    private var runs: [(start: Int, count: Int)] = []
    private var pending = [UInt8]()
    private var written = 0
    private var closed = false

    init(volume: UDFVolumeWriter, block: Int, header: [UInt8], size: UInt64, name: String) {
        self.volume = volume; self.block = block; self.header = header; self.size = size; self.name = name
    }

    private func reserve(_ bytes: Int) throws {
        let bs = volume.bs
        let have = runs.reduce(0) { $0 + $1.count }
        let need = (bytes + bs - 1) / bs
        if need > have { runs += try volume.allocate(blocks: need - have) }
    }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard !closed else { throw IOErr("\(name): closed") }
        pending.append(contentsOf: data)
        let bs = volume.bs
        if written + pending.count > volume.embeddedLimit() && pending.count >= 1 << 20 {
            try reserve(max(Int(size), written + pending.count))
            let n = pending.count / bs * bs
            try pending.withUnsafeBytes { try volume.writeBlocks(runs, UnsafeRawBufferPointer(rebasing: $0[0..<n]), at: written) }
            pending.removeSubrange(0..<n)
            written += n
        }
    }

    func close() throws {
        guard !closed else { return }
        closed = true
        let total = written + pending.count
        if written == 0 && total <= volume.embeddedLimit() {
            try volume.finishFile(self, data: pending, runs: [], size: UInt64(total))
            return
        }
        try reserve(total)
        let bs = volume.bs
        pending += [UInt8](repeating: 0, count: (bs - pending.count % bs) % bs)
        try pending.withUnsafeBytes { try volume.writeBlocks(runs, $0, at: written) }
        try volume.finishFile(self, data: nil, runs: runs, size: UInt64(total))
    }
}
