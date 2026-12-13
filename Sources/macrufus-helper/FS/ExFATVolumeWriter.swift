import Foundation
import RufusCore

/// exFAT written without mounting, as Windows' exfat.sys writes the calls Rufus makes: entry sets, name hashes,
/// timestamps with their UTC offsets, contiguous allocation without FAT chains (NoFatChain) and the allocation
/// bitmap follow what exfat.sys wrote in WinPE for the same sequence (docs/TESTING.md). macOS' exFAT driver is not
/// used for writing: it leaves AppleDouble companions and deleted entries a Windows-made drive has not.
final class ExFATVolumeWriter: VolumeWriter, DOSAttributesVolume {
    let device: String
    private let dev: RawDevice
    private let readOnly: Bool

    let bps: Int, clusterBytes: Int, fatOffset: Int, fatLength: Int, heapOffset: Int, clusterCount: Int
    let rootCluster: UInt32
    private var fat: [UInt32]
    private var dirtyFATSectors = Set<Int>()
    private var bitmap: [UInt8]
    private var bitmapFirst: UInt32 = 0
    private var dirtyBitmap = false
    private var upcase: [UInt16]
    private var hint: UInt32 = 2
    /// Keyed by up-cased UTF-16 paths (VolumeNameKey), never by String
    private var dirs: [VolumeNameKey: Dir] = [:]
    private var finished = false
    var now: () -> Date = Date.init
    let bias = FATTime.bias()

    static let attrReadOnly: UInt16 = 0x01, attrHidden: UInt16 = 0x02, attrDirectory: UInt16 = 0x10, attrArchive: UInt16 = 0x20

    final class Dir {
        let path: VolumeNameKey
        let first: UInt32
        var noFatChain: Bool
        var clusters: [UInt32]
        var data: [UInt8]
        var dirty = false
        /// Where this directory's own entry set is (nil for the root)
        var parentPath: VolumeNameKey?
        var parentSlot: Int
        /// Up-cased name -> slot of its File entry, built on the first lookup and kept current by the writes: a lookup
        /// that parses the whole directory made a directory of 3000 files quadratic
        var index: [[UInt16]: Int]?
        /// Two entry sets with one name (a foreign directory): a delete or a rename then rebuilds the index, so the
        /// next one in slot order is found as before
        var duplicateNames = false
        init(path: VolumeNameKey, first: UInt32, noFatChain: Bool, clusters: [UInt32], data: [UInt8], parentPath: VolumeNameKey?,
             parentSlot: Int) {
            self.path = path; self.first = first; self.noFatChain = noFatChain; self.clusters = clusters; self.data = data
            self.parentPath = parentPath; self.parentSlot = parentSlot
        }
    }

    struct Entry {
        var slot: Int           // the File entry
        var count: Int          // 1 + secondary count
        var name: [UInt16]
        var attributes: UInt16
        var first: UInt32
        var length: UInt64
        var noFatChain: Bool
        var isDirectory: Bool { attributes & ExFATVolumeWriter.attrDirectory != 0 }
    }

    init(device: String, readOnly: Bool = false, e: RufusEmitter? = nil) throws {
        var d = device
        if !d.hasPrefix("/dev/") { d = "/dev/" + d }
        if !d.hasPrefix("/dev/r") { d = "/dev/r" + d.dropFirst(5) }
        self.device = d
        self.readOnly = readOnly
        dev = try RawDevice(d, write: !readOnly)
        let bs = [UInt8](try dev.read(at: 0, count: Int(max(dev.sectorSize, 512))))
        guard Array(bs[3..<11]) == Array("EXFAT   ".utf8) else { throw IOErr("\(d): not an exFAT file system") }
        func u32(_ o: Int) -> Int { Int(bs[o]) | Int(bs[o + 1]) << 8 | Int(bs[o + 2]) << 16 | Int(bs[o + 3]) << 24 }
        bps = 1 << Int(bs[108])
        clusterBytes = bps << Int(bs[109])
        fatOffset = u32(80); fatLength = u32(84); heapOffset = u32(88); clusterCount = u32(92)
        rootCluster = UInt32(u32(96))
        let raw = [UInt8](try dev.read(at: UInt64(fatOffset * bps), count: (clusterCount + 2) * 4 / bps * bps + bps))
        var f = [UInt32](repeating: 0, count: clusterCount + 2)
        for i in 0..<(clusterCount + 2) {
            f[i] = UInt32(raw[i * 4]) | UInt32(raw[i * 4 + 1]) << 8 | UInt32(raw[i * 4 + 2]) << 16 | UInt32(raw[i * 4 + 3]) << 24
        }
        fat = f
        bitmap = []
        upcase = (0...0xFFFF).map { UInt16($0) }
        // The root directory: allocation bitmap and up-case table entries
        let root = try loadDir(path: .root, first: rootCluster, noFatChain: false, length: nil, parentPath: nil, parentSlot: 0)
        var i = 0
        while i + 32 <= root.data.count {
            let t = root.data[i]
            if t == 0 { break }
            let first = le32(root.data, i + 20), len = Int(le64(root.data, i + 24))
            if t == 0x81 {
                bitmapFirst = first
                bitmap = Array(try read(chain(first, noFatChain: false, length: UInt64(len)), length: len))
            } else if t == 0x82 {
                let tab = try read(chain(first, noFatChain: false, length: UInt64(len)), length: len)
                upcase = Self.expandUpcase(tab)
            }
            i += 32
        }
        guard !bitmap.isEmpty else { throw IOErr("\(d): no allocation bitmap") }
        dirs[.root] = root
    }

    static func expandUpcase(_ t: [UInt8]) -> [UInt16] {
        var map = (0...0xFFFF).map { UInt16($0) }
        var c = 0, i = 0
        while i + 1 < t.count && c <= 0xFFFF {
            let v = UInt16(t[i]) | UInt16(t[i + 1]) << 8
            i += 2
            if v == 0xFFFF && i + 1 < t.count {
                c += Int(UInt16(t[i]) | UInt16(t[i + 1]) << 8)
                i += 2
            } else {
                map[c] = v
                c += 1
            }
        }
        return map
    }

    private func le32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
    private func le64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(le32(b, o)) | UInt64(le32(b, o + 4)) << 32 }
    private func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    private func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) { put16(&b, o, UInt16(v & 0xFFFF)); put16(&b, o + 2, UInt16(v >> 16)) }
    private func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) { put32(&b, o, UInt32(v & 0xFFFF_FFFF)); put32(&b, o + 4, UInt32(v >> 32)) }

    private func clusterOffset(_ c: UInt32) -> UInt64 { UInt64(heapOffset) * UInt64(bps) + UInt64(c - 2) * UInt64(clusterBytes) }

    // MARK: - Allocation

    private func isUsed(_ c: UInt32) -> Bool { bitmap[Int(c - 2) >> 3] >> (Int(c - 2) & 7) & 1 != 0 }
    private func mark(_ c: UInt32, _ used: Bool) {
        let i = Int(c - 2)
        if used { bitmap[i >> 3] |= 1 << (i & 7) } else { bitmap[i >> 3] &= ~(1 << (i & 7)) }
        dirtyBitmap = true
    }

    private func setFAT(_ c: UInt32, _ v: UInt32) {
        fat[Int(c)] = v
        dirtyFATSectors.insert(Int(c) * 4 / bps)
    }

    func chain(_ first: UInt32, noFatChain: Bool, length: UInt64?) -> [UInt32] {
        guard first >= 2 else { return [] }
        if noFatChain, let length {
            let n = Int((length + UInt64(clusterBytes) - 1) / UInt64(clusterBytes))
            return (0..<UInt32(n)).map { first + $0 }
        }
        var out: [UInt32] = []
        var c = first
        while c >= 2 && Int(c) < clusterCount + 2 && out.count <= clusterCount {
            out.append(c)
            let n = fat[Int(c)]
            if n >= 0xFFFF_FFF7 || n < 2 { break }
            c = n
        }
        return out
    }

    /// `count` clusters: contiguous after `after` when free, else a contiguous run from the hint, else whatever is
    /// free from the hint on.
    private func allocate(_ count: Int, after: UInt32?) throws -> [UInt32] {
        guard count > 0 else { return [] }
        let total = UInt32(clusterCount + 2)
        func run(from start: UInt32) -> UInt32? {
            var s = max(start, 2), len = 0, c = s
            var wrapped = false
            while true {
                if c >= total {
                    if wrapped || start <= 2 { return nil }
                    wrapped = true; c = 2; len = 0
                }
                if wrapped && c >= start { return nil }
                if !isUsed(c) {
                    if len == 0 { s = c }
                    len += 1
                    if len == count { return s }
                } else { len = 0 }
                c += 1
            }
        }
        var got: [UInt32] = []
        if let a = after, a + 1 < total, (0..<UInt32(count)).allSatisfy({ a + 1 + $0 < total && !isUsed(a + 1 + $0) }) {
            got = (0..<UInt32(count)).map { a + 1 + $0 }
        } else if let s = run(from: hint) {
            got = (0..<UInt32(count)).map { s + $0 }
        } else {
            var c = hint
            var scanned = 0
            while got.count < count {
                if c >= total { c = 2 }
                if !isUsed(c) { got.append(c) }
                c += 1
                scanned += 1
                if scanned > clusterCount + 1 { throw IOErr("\(device): the volume is full") }
            }
        }
        for c in got { mark(c, true) }
        hint = got.last! + 1
        if hint >= total { hint = 2 }
        return got
    }

    /// Writes the FAT chain of `clusters` (when a file or directory stops being contiguous).
    private func writeChain(_ clusters: [UInt32]) {
        for (i, c) in clusters.enumerated() { setFAT(c, i + 1 < clusters.count ? clusters[i + 1] : 0xFFFF_FFFF) }
    }

    private func release(_ clusters: [UInt32], noFatChain: Bool) {
        for c in clusters {
            mark(c, false)
            if !noFatChain { setFAT(c, 0) }
        }
        // Freed clusters are used again first (a file created after a deletion took them in WinPE)
        if let m = clusters.min(), m < hint { hint = m }
    }

    // MARK: - Directories

    private func read(_ ch: [UInt32], length: Int) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(ch.count * clusterBytes)
        for c in ch { out += try dev.read(at: clusterOffset(c), count: clusterBytes) }
        return Array(out.prefix(length))
    }

    private func loadDir(path: VolumeNameKey, first: UInt32, noFatChain: Bool, length: UInt64?, parentPath: VolumeNameKey?,
                         parentSlot: Int) throws -> Dir {
        let ch = chain(first, noFatChain: noFatChain, length: length)
        return Dir(path: path, first: first, noFatChain: noFatChain, clusters: ch, data: try read(ch, length: ch.count * clusterBytes),
                   parentPath: parentPath, parentSlot: parentSlot)
    }

    private func upcased(_ s: [UInt16]) -> [UInt16] { s.map { upcase[Int($0)] } }
    private func key(_ s: String) -> [UInt16] { upcased(Array(s.utf16)) }

    private func components(_ rel: String) throws -> [String] {
        VolumePath.split(try VolumePath.checked(rel, root: true)).map(FATNames.win32Component)
    }

    /// The entry set whose File entry is at `slot`, nil if there is none
    private func entry(_ d: Dir, at slot: Int) -> Entry? {
        let i = slot * 32
        guard i + 64 <= d.data.count, d.data[i] == 0x85 else { return nil }
        let sc = Int(d.data[i + 1])
        guard i + 32 * (sc + 1) <= d.data.count, sc >= 2, d.data[i + 32] == 0xC0 else { return nil }
        let s = i + 32
        let nlen = Int(d.data[s + 3])
        var name: [UInt16] = []
        for k in 0..<(sc - 1) {
            let o = s + 32 + 32 * k
            for j in 0..<15 { name.append(UInt16(d.data[o + 2 + 2 * j]) | UInt16(d.data[o + 3 + 2 * j]) << 8) }
        }
        return Entry(slot: slot, count: sc + 1, name: Array(name.prefix(nlen)), attributes: UInt16(d.data[i + 4]) | UInt16(d.data[i + 5]) << 8,
                     first: le32(d.data, s + 20), length: le64(d.data, s + 24), noFatChain: d.data[s + 1] & 2 != 0)
    }

    func entries(_ d: Dir) -> [Entry] {
        var out: [Entry] = []
        var i = 0
        while i + 32 <= d.data.count {
            let t = d.data[i]
            if t == 0 { break }
            if t == 0x85, let e = entry(d, at: i / 32) {
                out.append(e)
                i += 32 * e.count
                continue
            }
            i += 32
        }
        return out
    }

    private func find(_ d: Dir, _ name: String) -> Entry? {
        if d.index == nil {
            var index: [[UInt16]: Int] = [:]
            d.duplicateNames = false
            for e in entries(d) {
                let k = upcased(e.name)
                if index[k] == nil { index[k] = e.slot } else { d.duplicateNames = true }
            }
            d.index = index
        }
        guard let slot = d.index?[upcased(Array(name.utf16))] else { return nil }
        return entry(d, at: slot)
    }

    /// The index after the name of the entry set at `slot` changed (nil: the set went away)
    private func reindex(_ d: Dir, removing old: [UInt16]?, adding new: [UInt16]?, at slot: Int) {
        guard d.index != nil else { return }
        if d.duplicateNames { d.index = nil; return }
        if let old { d.index?[upcased(old)] = nil }
        if let new { d.index?[upcased(new)] = slot }
    }

    private func dir(_ comps: ArraySlice<String>) throws -> Dir? {
        guard var d = dirs[.root] else { return nil }
        var path = VolumeNameKey.root
        for c in comps {
            guard let ent = find(d, c), ent.isDirectory else { return nil }
            let p = path.appending(key(c))
            if let cached = dirs[p] { d = cached } else {
                let nd = try loadDir(path: p, first: ent.first, noFatChain: ent.noFatChain, length: ent.length, parentPath: path, parentSlot: ent.slot)
                dirs[p] = nd
                d = nd
            }
            path = p
        }
        return d
    }

    private func stamp(_ t: Date) -> (UInt32, UInt8) {
        let s = FATTime.stamp(t, bias: bias)
        return (UInt32(s.date) << 16 | UInt32(s.time), s.tenMs)
    }

    /// The UTC offset byte: valid bit and the bias in 15-minute units.
    private var utcOffset: UInt8 { 0x80 | UInt8(truncatingIfNeeded: bias / 900) & 0x7F }

    /// Slots for `count` entries: the never used entries after the last one first (exfat.sys left deleted entries
    /// alone while there was room at the end: measured in WinPE), then the first run of deleted entries; otherwise
    /// the directory grows by a zeroed cluster and the set starts at the old end.
    private func freeSlots(_ d: Dir, _ count: Int) throws -> Int {
        let n = d.data.count / 32
        var unused = n
        var deleted: Int? = nil
        var run = 0, runStart = 0
        for i in 0..<n {
            let t = d.data[i * 32]
            if t == 0 { unused = i; break }
            if t & 0x80 == 0 {
                if run == 0 { runStart = i }
                run += 1
                if run == count && deleted == nil { deleted = runStart }
            } else { run = 0 }
        }
        if n - unused >= count { return unused }
        if let s = deleted { return s }
        let start = unused
        while d.data.count / 32 - start < count {
            let got = try allocate(1, after: d.clusters.last)
            if d.noFatChain && got[0] != d.clusters.last! + 1 {
                d.noFatChain = false
                writeChain(d.clusters + got)
            } else if !d.noFatChain {
                writeChain(d.clusters + got)
            }
            d.clusters += got
            d.data += [UInt8](repeating: 0, count: clusterBytes)
            try dev.writeOnce(Data(count: clusterBytes), at: clusterOffset(got[0]))
            updateStream(of: d)
        }
        return start
    }

    /// The parent's stream entry of directory `d`: length, NoFatChain.
    private func updateStream(of d: Dir) {
        guard let pp = d.parentPath, let p = dirs[pp] else { return }
        let s = (d.parentSlot + 1) * 32
        var e = Array(p.data[s..<s + 32])
        e[1] = 0x01 | (d.noFatChain ? 0x02 : 0)
        let len = UInt64(d.clusters.count * clusterBytes)
        put64(&e, 8, len); put64(&e, 24, len)
        p.data.replaceSubrange(s..<s + 32, with: e)
        checksum(p, d.parentSlot)
    }

    private func checksum(_ d: Dir, _ slot: Int) {
        let o = slot * 32
        let count = Int(d.data[o + 1]) + 1
        var sum: UInt16 = 0
        for k in 0..<(count * 32) where k != 2 && k != 3 {
            sum = ((sum & 1) != 0 ? 0x8000 : 0) &+ (sum >> 1) &+ UInt16(d.data[o + k])
        }
        d.data[o + 2] = UInt8(sum & 0xFF); d.data[o + 3] = UInt8(sum >> 8)
        d.dirty = true
    }

    private func nameHash(_ name: [UInt16]) -> UInt16 {
        var h: UInt16 = 0
        for c in upcased(name) {
            for b in [UInt8(c & 0xFF), UInt8(c >> 8)] { h = ((h & 1) != 0 ? 0x8000 : 0) &+ (h >> 1) &+ UInt16(b) }
        }
        return h
    }

    private func addEntry(_ d: Dir, name: String, attributes: UInt16, first: UInt32, length: UInt64, noFatChain: Bool, at t: Date) throws -> Int {
        let u = Array(name.utf16)
        guard (1...255).contains(u.count) else { throw IOErr("\(name): bad name length") }
        let names = (u.count + 14) / 15
        let count = 2 + names
        let start = try freeSlots(d, count)
        var set = [UInt8](repeating: 0, count: 32 * count)
        set[0] = 0x85; set[1] = UInt8(count - 1)
        put16(&set, 4, attributes)
        let (ts, ms) = stamp(t)
        put32(&set, 8, ts); put32(&set, 12, ts); put32(&set, 16, ts)
        set[20] = ms; set[21] = ms
        set[22] = utcOffset; set[23] = utcOffset; set[24] = utcOffset
        set[32] = 0xC0
        set[33] = 0x01 | (noFatChain ? 0x02 : 0)
        set[35] = UInt8(u.count)
        put16(&set, 36, nameHash(u))
        put64(&set, 40, length); put32(&set, 52, first); put64(&set, 56, length)
        for k in 0..<names {
            let o = 64 + 32 * k
            set[o] = 0xC1
            for j in 0..<15 {
                let idx = k * 15 + j
                put16(&set, o + 2 + 2 * j, idx < u.count ? u[idx] : 0)
            }
        }
        // A set at the never used end, followed by nothing, leaves the other sets as they were parsed; one in deleted
        // entries could change how a foreign directory parses, so the index is built again
        let atEnd = start * 32 + set.count >= d.data.count || d.data[start * 32] == 0 && d.data[start * 32 + set.count] == 0
        d.data.replaceSubrange(start * 32..<(start + count) * 32, with: set)
        checksum(d, start)
        if atEnd { reindex(d, removing: nil, adding: u, at: start) } else { d.index = nil }
        return start
    }

    private func modify(_ d: Dir, _ slot: Int, _ body: (inout [UInt8]) -> Void) {
        let count = Int(d.data[slot * 32 + 1]) + 1
        var set = Array(d.data[slot * 32..<(slot + count) * 32])
        body(&set)
        d.data.replaceSubrange(slot * 32..<(slot + count) * 32, with: set)
        checksum(d, slot)
    }

    private func deleteEntry(_ d: Dir, _ e: Entry) {
        for s in e.slot..<(e.slot + e.count) { d.data[s * 32] &= 0x7F }
        d.dirty = true
        reindex(d, removing: e.name, adding: nil, at: e.slot)
    }

    private func parent(_ rel: String, create: Bool) throws -> (Dir, String) {
        let c = try components(rel)
        guard let name = c.last, !name.isEmpty else { throw IOErr("\(rel): no file name") }
        if create && c.count > 1 { try makeDirectory(c.dropLast().joined(separator: "/")) }
        guard let d = try dir(c.dropLast()) else { throw IOErr("\(rel): path not found") }
        return (d, name)
    }

    // MARK: - VolumeWriter

    func makeDirectory(_ rel: String) throws {
        guard !readOnly else { throw IOErr("read-only") }
        let c = try components(rel)
        guard var d = dirs[.root] else { return }
        for (i, name) in c.enumerated() {
            if let ent = find(d, name) {
                guard ent.isDirectory else { throw IOErr("\(rel): a file is in the way") }
                guard let nd = try dir(c[0...i]) else { throw IOErr("\(rel): path not found") }
                d = nd
                continue
            }
            let t = now()
            let cl = try allocate(1, after: nil)[0]
            try dev.writeOnce(Data(count: clusterBytes), at: clusterOffset(cl))
            let slot = try addEntry(d, name: name, attributes: Self.attrDirectory, first: cl, length: UInt64(clusterBytes),
                                    noFatChain: true, at: t)
            let path = d.path.appending(key(name))
            let nd = Dir(path: path, first: cl, noFatChain: true, clusters: [cl], data: [UInt8](repeating: 0, count: clusterBytes),
                         parentPath: d.path, parentSlot: slot)
            dirs[path] = nd
            d = nd
        }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        guard !readOnly else { throw IOErr("read-only") }
        let (d, name) = try parent(rel, create: true)
        let t = now()
        var slot: Int
        var kept: [UInt32] = [], keptNoFatChain = true
        if let old = find(d, name) {
            // CREATE_ALWAYS on an existing file: overwritten in place, keeping its entry set and its clusters (the
            // new data went into the old file's clusters first: measured in WinPE)
            guard !old.isDirectory else { throw IOErr("\(rel): is a directory") }
            kept = chain(old.first, noFatChain: old.noFatChain, length: old.length)
            keptNoFatChain = old.noFatChain
            slot = old.slot
            modify(d, slot) { s in
                s[4] = (s[4] & ~UInt8(Self.attrReadOnly)) | UInt8(Self.attrArchive)
                self.put64(&s, 40, 0)
            }
        } else {
            slot = try addEntry(d, name: name, attributes: Self.attrArchive, first: 0, length: 0, noFatChain: false, at: t)
        }
        let sink = ExFATFileSink(volume: self, dir: d, slot: slot, name: rel)
        sink.clusters = kept
        if !kept.isEmpty { sink.noFatChain = keptNoFatChain }
        if size > 0 { try sink.reserve(size) }
        return sink
    }

    fileprivate func extend(_ sink: ExFATFileSink, to clusters: Int) throws {
        let more = clusters - sink.clusters.count
        guard more > 0 else { return }
        let got = try allocate(more, after: sink.clusters.last)
        let contiguous = sink.noFatChain && (sink.clusters.isEmpty || got.first == sink.clusters.last! + 1)
            && zip(got, got.dropFirst()).allSatisfy { $1 == $0 + 1 }
        if sink.clusters.isEmpty {
            sink.noFatChain = zip(got, got.dropFirst()).allSatisfy { $1 == $0 + 1 }
            if !sink.noFatChain { writeChain(got) }
        } else if !contiguous {
            if sink.noFatChain { sink.noFatChain = false }
            writeChain(sink.clusters + got)
        }
        sink.clusters += got
    }

    /// exfat.sys growing a file through writes: 1 MiB at least, with a FAT chain written for the new run even while
    /// the file stays contiguous (NoFatChain). The excess is released at close, its FAT entries left as they are.
    /// Measured in WinPE: autorun.ico written as ExtractAppIcon() writes it left clusters 7-38 chained on a volume
    /// with 32 KB clusters.
    fileprivate func grow(_ sink: ExFATFileSink, to need: Int) throws {
        let have = sink.clusters.count
        let step = max(need - have, max(1, (1 << 20) / clusterBytes))
        try extend(sink, to: have + step)
        if sink.noFatChain { writeChain(Array(sink.clusters[have...])) }
    }

    fileprivate func setStream(_ sink: ExFATFileSink, size: UInt64, valid: UInt64, written: Bool) {
        let need = Int((size + UInt64(clusterBytes) - 1) / UInt64(clusterBytes))
        if need < sink.clusters.count {
            release(Array(sink.clusters[need...]), noFatChain: sink.noFatChain)
            sink.clusters.removeSubrange(need...)
            if !sink.noFatChain, let l = sink.clusters.last { setFAT(l, 0xFFFF_FFFF) }
        }
        let t = now()
        modify(sink.dir, sink.slot) { s in
            s[33] = 0x01 | (sink.noFatChain && !sink.clusters.isEmpty ? 0x02 : 0)
            self.put64(&s, 40, valid)
            self.put32(&s, 52, sink.clusters.first ?? 0)
            self.put64(&s, 56, size)
            if written {
                let (ts, ms) = self.stamp(t)
                self.put32(&s, 12, ts); s[21] = ms; s[23] = self.utcOffset
                self.put32(&s, 16, ts); s[24] = self.utcOffset
            }
        }
    }

    fileprivate func writeData(_ sink: ExFATFileSink, _ buf: UnsafeRawBufferPointer, at offset: UInt64) throws {
        // File data goes through WriteFileWithRetry(), as Rufus writes files (dev.write); the metadata is the exFAT
        // driver's (writeOnce)
        var done = 0
        while done < buf.count {
            let pos = offset + UInt64(done)
            let ci = Int(pos / UInt64(clusterBytes))
            let within = Int(pos % UInt64(clusterBytes))
            var n = clusterBytes - within
            var k = ci + 1
            while k < sink.clusters.count && sink.clusters[k] == sink.clusters[k - 1] + 1 && n < buf.count - done {
                n += clusterBytes; k += 1
            }
            n = min(n, buf.count - done)
            try dev.write(UnsafeRawBufferPointer(rebasing: buf[done..<done + n]), at: clusterOffset(sink.clusters[ci]) + UInt64(within))
            done += n
        }
    }

    func setTimes(_ rel: String, created c: Date?, modified: Date?, accessed: Date?) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        modify(d, ent.slot) { s in
            if let c { let (ts, ms) = self.stamp(c); self.put32(&s, 8, ts); s[20] = ms; s[22] = self.utcOffset }
            if let m = modified { let (ts, ms) = self.stamp(m); self.put32(&s, 12, ts); s[21] = ms; s[23] = self.utcOffset }
            if let a = accessed { let (ts, _) = self.stamp(a); self.put32(&s, 16, ts); s[24] = self.utcOffset }
        }
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        modify(d, ent.slot) { s in s[4] = hidden ? s[4] | UInt8(Self.attrHidden) : s[4] & ~UInt8(Self.attrHidden) }
    }

    func setDOSAttributes(_ rel: String, _ attributes: UInt8) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        modify(d, ent.slot) { s in
            let dirBit = s[4] & UInt8(Self.attrDirectory)
            s[4] = dirBit | (attributes & 0x07) | (dirBit == 0 ? UInt8(Self.attrArchive) : 0)
        }
    }

    func exists(_ rel: String) -> Bool {
        guard let c = try? components(rel) else { return false }
        if c.isEmpty { return true }
        guard let d = try? dir(c.dropLast()) else { return false }
        return find(d, c.last!) != nil
    }

    func remove(_ rel: String) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { return }
        guard !ent.isDirectory else { throw IOErr("\(rel): is a directory") }
        release(chain(ent.first, noFatChain: ent.noFatChain, length: ent.length), noFatChain: ent.noFatChain)
        deleteEntry(d, ent)
    }

    func rename(_ from: String, _ to: String) throws {
        let (d, name) = try parent(from, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(from): not found") }
        let (d2, name2) = try parent(to, create: true)
        // MoveFile() (and the CRT's rename()) fail when the new name exists; a new case of the same name is no clash
        if let old = find(d2, name2), old.slot != ent.slot || d2 !== d { throw IOErr("rename \(to): File exists") }
        let u2 = Array(name2.utf16)
        if d2 === d && 2 + (u2.count + 14) / 15 == ent.count {
            // A new name that takes as many entries is written into the same entry set (measured in WinPE)
            modify(d, ent.slot) { s in
                s[32 + 3] = UInt8(u2.count)
                self.put16(&s, 32 + 4, self.nameHash(u2))
                for k in 0..<(ent.count - 2) {
                    for j in 0..<15 {
                        let idx = k * 15 + j
                        self.put16(&s, 64 + 32 * k + 2 + 2 * j, idx < u2.count ? u2[idx] : 0)
                    }
                }
                if ent.attributes & Self.attrDirectory == 0 { s[4] |= UInt8(Self.attrArchive) }
            }
            reindex(d, removing: ent.name, adding: u2, at: ent.slot)
            if ent.isDirectory {
                let oldKey = d.path.appending(key(name))
                try flush()   // nothing cached under the old path is lost
                for k in dirs.keys where oldKey.covers(k) { dirs[k] = nil }
            }
            return
        }
        let set = Array(d.data[ent.slot * 32..<(ent.slot + 2) * 32])
        deleteEntry(d, ent)
        let slot = try addEntry(d2, name: name2, attributes: ent.attributes, first: ent.first, length: ent.length,
                                noFatChain: ent.noFatChain, at: now())
        modify(d2, slot) { s in
            // Times, attributes and the stream (valid data length, flags) move with the file
            s.replaceSubrange(4..<32, with: set[4..<32])
            if ent.attributes & Self.attrDirectory == 0 { s[4] |= UInt8(Self.attrArchive) }
            s.replaceSubrange(33..<35, with: set[33..<35])
            s.replaceSubrange(40..<64, with: set[40..<64])
        }
        if ent.isDirectory {
            let oldKey = d.path.appending(key(name))
            try flush()   // nothing cached under the old path is lost
            for k in dirs.keys where oldKey.covers(k) { dirs[k] = nil }
        }
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let c = try components(rel)
        guard let name = c.last, let d = try dir(c.dropLast()), let ent = find(d, name), !ent.isDirectory else { return false }
        var left = Int(ent.length)
        for cl in chain(ent.first, noFatChain: ent.noFatChain, length: ent.length) {
            guard left > 0 else { break }
            let n = min(left, clusterBytes)
            let data = try dev.read(at: clusterOffset(cl), count: clusterBytes)
            try data.prefix(n).withUnsafeBytes { try body($0) }
            left -= n
        }
        return true
    }

    func finish() throws {
        guard !finished else { return }
        finished = true
        guard !readOnly else { return }
        try flush()
        try writePercentInUse()
        dev.sync()
    }

    /// PercentInUse of the main boot sector (not the backup), rounded down, as exfat.sys leaves it at dismount
    /// (26 for 141073 of 524159 clusters in WinPE). The boot region checksum leaves this byte out.
    private func writePercentInUse() throws {
        var used = 0
        for c in 0..<clusterCount where bitmap[c >> 3] >> (c & 7) & 1 != 0 { used += 1 }
        let pct = UInt8(used * 100 / max(clusterCount, 1))
        var bs = [UInt8](try dev.read(at: 0, count: bps))
        guard bs[112] != pct else { return }
        bs[112] = pct
        try dev.writeOnce(Data(bs), at: 0)
    }

    func flush() throws {
        for d in dirs.values where d.dirty {
            for (i, c) in d.clusters.enumerated() {
                try dev.writeOnce(Data(d.data[i * clusterBytes..<(i + 1) * clusterBytes]), at: clusterOffset(c))
            }
            d.dirty = false
        }
        if !dirtyFATSectors.isEmpty {
            for s in dirtyFATSectors.sorted() {
                var sec = [UInt8](repeating: 0, count: bps)
                for k in 0..<(bps / 4) {
                    let i = s * bps / 4 + k
                    if i < fat.count { put32(&sec, k * 4, fat[i]) } else {
                        let old = try dev.read(at: UInt64((fatOffset + s) * bps), count: bps)
                        sec.replaceSubrange(k * 4..<bps, with: old[(k * 4)...])
                        break
                    }
                }
                try dev.writeOnce(Data(sec), at: UInt64((fatOffset + s) * bps))
            }
            dirtyFATSectors.removeAll()
        }
        if dirtyBitmap {
            let ch = chain(bitmapFirst, noFatChain: false, length: UInt64(bitmap.count))
            var data = bitmap
            data += [UInt8](repeating: 0, count: ch.count * clusterBytes - data.count)
            for (i, c) in ch.enumerated() {
                try dev.writeOnce(Data(data[i * clusterBytes..<(i + 1) * clusterBytes]), at: clusterOffset(c))
            }
            dirtyBitmap = false
        }
    }
}

final class ExFATFileSink: FileSink {
    unowned let volume: ExFATVolumeWriter
    let dir: ExFATVolumeWriter.Dir
    let slot: Int
    let name: String
    var clusters: [UInt32] = []
    var noFatChain = true
    private var reserved: UInt64 = 0
    private var written: UInt64 = 0
    private var pending = [UInt8]()
    private var closed = false

    init(volume: ExFATVolumeWriter, dir: ExFATVolumeWriter.Dir, slot: Int, name: String) {
        self.volume = volume; self.dir = dir; self.slot = slot; self.name = name
    }

    func reserve(_ size: UInt64) throws {
        try volume.extend(self, to: Int((size + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes)))
        reserved = size
        volume.setStream(self, size: size, valid: 0, written: false)
    }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard !closed else { throw IOErr("\(name): closed") }
        if reserved == 0 {
            // A write past the allocation of a file created without a size: the first allocation is what the
            // write needs, a later one at least 1 MiB (released at close)
            let end = written + UInt64(pending.count) + UInt64(data.count)
            let need = Int((end + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes))
            if need > clusters.count {
                if clusters.isEmpty { try volume.extend(self, to: need) } else { try volume.grow(self, to: need) }
            }
        }
        pending.append(contentsOf: data)
        if pending.count >= 1 << 20 {
            let n = pending.count / volume.clusterBytes * volume.clusterBytes
            try flushPending(n)
        }
    }

    private func flushPending(_ n: Int) throws {
        guard n > 0 else { return }
        let end = written + UInt64(n)
        let need = Int((end + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes))
        if need > clusters.count { try volume.extend(self, to: need) }
        try pending.withUnsafeBytes { p in try volume.writeData(self, UnsafeRawBufferPointer(rebasing: p[0..<n]), at: written) }
        pending.removeSubrange(0..<n)
        written = end
    }

    func close() throws {
        guard !closed else { return }
        closed = true
        let total = written + UInt64(pending.count)
        let tail = pending.count
        if tail > 0 {
            let bps = volume.bps
            pending += [UInt8](repeating: 0, count: (bps - tail % bps) % bps)
            let n = pending.count
            let end = written + UInt64(tail)
            let need = Int((end + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes))
            if need > clusters.count { try volume.extend(self, to: need) }
            try pending.withUnsafeBytes { p in try volume.writeData(self, UnsafeRawBufferPointer(rebasing: p[0..<n]), at: written) }
            pending = []
        }
        volume.setStream(self, size: total, valid: total, written: total > 0 || reserved > 0)
    }
}
