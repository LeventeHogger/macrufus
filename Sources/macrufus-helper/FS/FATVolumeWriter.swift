import Foundation
import RufusCore

/// FAT12/FAT16/FAT32 written without mounting, entry by entry and cluster by cluster as Windows' fastfat writes the
/// same calls (CreateFile + SetEndOfFile + WriteFile, CreateDirectory, SetFileAttributes, DeleteFile, MoveFile):
/// short names, NT case flags, long name entries, timestamps, entry slots and cluster allocation follow what
/// fastfat wrote in WinPE for the same sequence (docs/TESTING.md). macOS' msdos driver is not used for writing: it
/// leaves AppleDouble companions, deleted entries, its own ~N numbering and other traces a Windows-made drive has not.
final class FATVolumeWriter: VolumeWriter, DOSAttributesVolume {
    let device: String
    private let dev: RawDevice
    private let readOnly: Bool
    private let e: RufusEmitter?

    let bps: Int, spc: Int, reserved: Int, fatCount: Int, fatSectors: Int, rootEntries: Int
    let totalSectors: Int, fatBits: Int, clusterCount: Int, dataStart: Int, clusterBytes: Int, rootCluster: UInt32
    let fsInfoSector: Int
    private var fat: [UInt32]
    private var dirtyFATSectors = Set<Int>()
    /// fastfat's allocation hint: where the next search for free clusters starts.
    private var hint: UInt32 = 2
    private var freeClusters: Int
    /// Cached directories and the tunnel cache, keyed by upper case UTF-16 paths (VolumeNameKey), never by String
    private var dirs: [VolumeNameKey: Dir] = [:]
    private var tunnel: [VolumeNameKey: (time: Date, created: FATTime.Stamp, short: [UInt8])] = [:]
    private var finished = false
    /// The clock (tests set it); the time zone bias is the current one, as Windows uses.
    var now: () -> Date = Date.init
    let bias = FATTime.bias()

    static let attrReadOnly: UInt8 = 0x01, attrHidden: UInt8 = 0x02, attrSystem: UInt8 = 0x04
    static let attrVolume: UInt8 = 0x08, attrDirectory: UInt8 = 0x10, attrArchive: UInt8 = 0x20, attrLFN: UInt8 = 0x0F

    final class Dir {
        let path: VolumeNameKey     // upper case long names
        var first: UInt32           // 0: the fixed FAT12/16 root directory
        var clusters: [UInt32]
        var data: [UInt8]
        var dirty = false
        /// Built from `data` when first needed, then kept up to date by addEntry() and deleteEntry()
        var index: DirIndex?
        init(path: VolumeNameKey, first: UInt32, clusters: [UInt32], data: [UInt8]) {
            self.path = path; self.first = first; self.clusters = clusters; self.data = data
        }
    }

    /// What lookups and new entries need of a directory, so that a directory of thousands of files is not parsed
    /// again for every file created in it. It gives the answers a parse of `data` (entries()) gives.
    final class DirIndex {
        /// The entries' first slots and long names, by the slot of their short entry
        var entries: [Int: (firstSlot: Int, longName: [UInt16]?)] = [:]
        /// The upper case long name and the short name ("NAME.EXT") of each entry but "." and "..": the slots of the
        /// entries they name (find() takes the first)
        var byName: [[UInt16]: [Int]] = [:]
        /// The 11-byte short names in use, with their count
        var shortNames: [[UInt8]: Int] = [:]
        /// The first never used slot (entries end there), or the slot count when there is none
        var end = 0
        /// Deleted slots before `end`
        var deleted = 0
        /// Every long name entry belongs to the entry set after it. Otherwise (a directory written by another system)
        /// adding or deleting an entry can change how the entries around it read, and the index is built again.
        var regular = true

        func insert(_ slot: Int, _ firstSlot: Int, _ longName: [UInt16]?, _ short: ArraySlice<UInt8>) {
            let name = Array(short.prefix(11))
            shortNames[name, default: 0] += 1
            entries[slot] = (firstSlot, longName)
            for k in keys(name, longName) { byName[k, default: []].append(slot) }
        }

        func remove(_ slot: Int, _ short: ArraySlice<UInt8>) {
            let name = Array(short.prefix(11))
            guard let e = entries.removeValue(forKey: slot) else { return }
            shortNames[name, default: 0] -= 1
            if shortNames[name] == 0 { shortNames[name] = nil }
            for k in keys(name, e.longName) {
                byName[k]?.removeAll { $0 == slot }
                if byName[k]?.isEmpty == true { byName[k] = nil }
            }
        }

        private func keys(_ name: [UInt8], _ longName: [UInt16]?) -> [[UInt16]] {
            if name.starts(with: [0x2E, 0x20]) || name.starts(with: [0x2E, 0x2E, 0x20]) { return [] }
            let short = FATNames.display(name)
            guard let l = longName?.map(FATNames.upcase), l != short else { return [short] }
            return [short, l]
        }
    }

    /// A directory entry set: long name slots (if any) followed by the short entry at `slot`.
    struct Entry {
        var firstSlot: Int
        var slot: Int
        var longName: [UInt16]?
        var short: [UInt8]
        var attr: UInt8 { short[11] }
        var isDirectory: Bool { attr & FATVolumeWriter.attrDirectory != 0 }
        var cluster: UInt32 { UInt32(short[26]) | UInt32(short[27]) << 8 | UInt32(short[20]) << 16 | UInt32(short[21]) << 24 }
        var size: UInt32 { UInt32(short[28]) | UInt32(short[29]) << 8 | UInt32(short[30]) << 16 | UInt32(short[31]) << 24 }
    }

    init(device: String, readOnly: Bool = false, e: RufusEmitter? = nil) throws {
        var d = device
        if !d.hasPrefix("/dev/") { d = "/dev/" + d }
        if !d.hasPrefix("/dev/r") { d = "/dev/r" + d.dropFirst(5) }
        self.device = d
        self.readOnly = readOnly
        self.e = e
        dev = try RawDevice(d, write: !readOnly)
        let bs = try dev.read(at: 0, count: Int(max(dev.sectorSize, 512)))
        func u16(_ o: Int) -> Int { Int(bs[o]) | Int(bs[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        bps = u16(11); spc = Int(bs[13]); reserved = u16(14); fatCount = Int(bs[16]); rootEntries = u16(17)
        guard bs[510] == 0x55, bs[511] == 0xAA, [512, 1024, 2048, 4096].contains(bps), spc > 0, spc & (spc - 1) == 0,
              reserved > 0, fatCount > 0 else { throw IOErr("\(d): not a FAT file system") }
        let fz16 = u16(22)
        fatSectors = fz16 != 0 ? fz16 : u32(36)
        totalSectors = u16(19) != 0 ? u16(19) : u32(32)
        let rootSectors = (rootEntries * 32 + bps - 1) / bps
        dataStart = reserved + fatCount * fatSectors + rootSectors
        guard fatSectors > 0, totalSectors > dataStart else { throw IOErr("\(d): bad FAT geometry") }
        clusterCount = (totalSectors - dataStart) / spc
        clusterBytes = bps * spc
        fatBits = fz16 == 0 ? 32 : (clusterCount < 4085 ? 12 : 16)
        rootCluster = fatBits == 32 ? UInt32(u32(44)) : 0
        fsInfoSector = fatBits == 32 ? u16(48) : 0
        let raw = try dev.read(at: UInt64(reserved * bps), count: fatSectors * bps)
        let n = clusterCount + 2, bits = fatBits
        var f = [UInt32](repeating: 0, count: n)
        raw.withUnsafeBytes { p in
            for i in 0..<n {
                switch bits {
                case 32: f[i] = p.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) & 0x0FFF_FFFF
                case 16: f[i] = UInt32(p.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
                default:
                    let v = UInt32(p[i * 3 / 2]) | UInt32(p[i * 3 / 2 + 1]) << 8
                    f[i] = i & 1 == 1 ? v >> 4 : v & 0xFFF
                }
            }
        }
        fat = f
        freeClusters = f[2...].filter { $0 == 0 }.count
    }

    // MARK: - FAT

    private var eoc: UInt32 { fatBits == 32 ? 0x0FFF_FFFF : (fatBits == 16 ? 0xFFFF : 0xFFF) }
    private func isEnd(_ v: UInt32) -> Bool { v >= (fatBits == 32 ? 0x0FFF_FFF8 : (fatBits == 16 ? 0xFFF8 : 0xFF8)) }

    private func setFAT(_ c: UInt32, _ v: UInt32) {
        fat[Int(c)] = v
        let off = fatBits == 32 ? Int(c) * 4 : (fatBits == 16 ? Int(c) * 2 : Int(c) * 3 / 2)
        dirtyFATSectors.insert(off / bps)
        if fatBits == 12 { dirtyFATSectors.insert((off + 1) / bps) }
    }

    func chain(_ first: UInt32) -> [UInt32] {
        var out: [UInt32] = []
        var c = first
        while c >= 2 && Int(c) < clusterCount + 2 && out.count <= clusterCount {
            out.append(c)
            let n = fat[Int(c)]
            if isEnd(n) || n < 2 { break }
            c = n
        }
        return out
    }

    /// FatAllocateDiskSpace(): `count` clusters, a contiguous run from the hint when there is one, linked after
    /// `after` (the file's last cluster) when given.
    private func allocate(_ count: Int, after: UInt32? = nil) throws -> [UInt32] {
        guard count > 0 else { return [] }
        guard count <= freeClusters else { throw IOErr("\(device): the volume is full") }
        var got: [UInt32] = []
        let total = UInt32(clusterCount + 2)
        // A run of `count` free clusters, first after the file's end, then from the hint, then anywhere
        func run(from start: UInt32, _ need: Int) -> UInt32? {
            var s = max(start, 2), len = 0, c = s
            var wrapped = false
            while true {
                if c >= total {
                    if wrapped || start <= 2 { return nil }
                    wrapped = true; c = 2; s = 2; len = 0
                }
                if wrapped && c >= start { return nil }
                if fat[Int(c)] == 0 {
                    if len == 0 { s = c }
                    len += 1
                    if len == need { return s }
                } else { len = 0 }
                c += 1
            }
        }
        if let a = after, Int(a) + 1 < Int(total), let s = run(from: a + 1, count), s == a + 1 {
            got = (0..<UInt32(count)).map { s + $0 }
        } else if let s = run(from: hint, count) {
            got = (0..<UInt32(count)).map { s + $0 }
        } else {
            var c = hint
            while got.count < count {
                if c >= total { c = 2 }
                if fat[Int(c)] == 0 { got.append(c) }
                c += 1
            }
        }
        for (i, c) in got.enumerated() { setFAT(c, i + 1 < got.count ? got[i + 1] : eoc) }
        if let a = after { setFAT(a, got[0]) }
        freeClusters -= got.count
        hint = got.last! + 1
        if hint >= total { hint = 2 }
        highest = max(highest ?? 0, got.max()!)
        return got
    }

    /// Freed clusters in the 65536-cluster window fastfat allocates from are used again first: the hint moves back
    /// to them. Measured in WinPE: a file created after a deletion took the deleted file's clusters when they were
    /// in the current window, and did not when they were in an earlier one.
    private func free(_ clusters: [UInt32]) {
        for c in clusters { setFAT(c, 0) }
        freeClusters += clusters.count
        if let m = clusters.filter({ $0 >> 16 == hint >> 16 }).min(), m < hint { hint = m }
    }

    /// The highest cluster allocated in this session, for FSInfo's next free cluster.
    private var highest: UInt32?

    private func clusterOffset(_ c: UInt32) -> UInt64 { UInt64(dataStart + (Int(c) - 2) * spc) * UInt64(bps) }

    // MARK: - Directories

    /// The cache key of the directory `e` in the directory cached as `parent`: its long name (or its short name) in
    /// upper case, whatever name it was found by ("PROGRA~1" is "Program Files"), so that it is cached only once
    private func childPath(_ parent: VolumeNameKey, _ e: Entry) -> VolumeNameKey {
        parent.appending((e.longName ?? FATNames.display(e.short)).map(FATNames.upcase))
    }

    private func components(_ rel: String) throws -> [String] {
        VolumePath.split(try VolumePath.checked(rel, root: true)).map(FATNames.win32Component)
    }

    private func rootDir() throws -> Dir {
        if let d = dirs[.root] { return d }
        let d: Dir
        if fatBits == 32 {
            let ch = chain(rootCluster)
            d = Dir(path: .root, first: rootCluster, clusters: ch, data: try readClusters(ch))
        } else {
            let off = UInt64((reserved + fatCount * fatSectors) * bps)
            d = Dir(path: .root, first: 0, clusters: [], data: [UInt8](try dev.read(at: off, count: rootEntries * 32)))
        }
        dirs[.root] = d
        return d
    }

    private func readClusters(_ ch: [UInt32]) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(ch.count * clusterBytes)
        for c in ch { out += try dev.read(at: clusterOffset(c), count: clusterBytes) }
        return out
    }

    private func dir(_ comps: ArraySlice<String>) throws -> Dir? {
        var d = try rootDir()
        var path = VolumeNameKey.root
        for c in comps {
            guard let ent = find(d, c), ent.isDirectory else { return nil }
            path = childPath(path, ent)
            if let cached = dirs[path] { d = cached; continue }
            let ch = chain(ent.cluster)
            let nd = Dir(path: path, first: ent.cluster, clusters: ch, data: try readClusters(ch))
            dirs[path] = nd
            d = nd
        }
        return d
    }

    /// The entries of a directory, in slot order (deleted and volume label entries skipped).
    func entries(_ d: Dir) -> [Entry] {
        var out: [Entry] = []
        var lfn: [[UInt16]] = [], lfnStart = -1, lfnSum: UInt8 = 0
        var i = 0
        while i + 32 <= d.data.count {
            let b = d.data[i]
            if b == 0 { break }
            let attr = d.data[i + 11]
            if b == 0xE5 { lfn = []; i += 32; continue }
            if attr & 0x3F == Self.attrLFN {
                if b & 0x40 != 0 { lfn = []; lfnStart = i / 32; lfnSum = d.data[i + 13] }
                var part: [UInt16] = []
                for o in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] { part.append(UInt16(d.data[i + o]) | UInt16(d.data[i + o + 1]) << 8) }
                lfn.insert(part, at: 0)
                i += 32
                continue
            }
            let short = Array(d.data[i..<i + 32])
            if attr & Self.attrVolume == 0 {
                var name: [UInt16]? = nil
                if !lfn.isEmpty && FATNames.lfnChecksum(short) == lfnSum {
                    var n = lfn.flatMap { $0 }
                    if let z = n.firstIndex(of: 0) { n = Array(n[..<z]) }
                    name = n
                }
                out.append(Entry(firstSlot: name != nil ? lfnStart : i / 32, slot: i / 32, longName: name, short: short))
            }
            lfn = []
            i += 32
        }
        return out
    }

    private func index(_ d: Dir) -> DirIndex {
        if let x = d.index { return x }
        let x = DirIndex()
        let slots = d.data.count / 32
        var lfnSlots = 0
        x.end = slots
        for i in 0..<slots {
            let b = d.data[i * 32]
            if b == 0 { x.end = i; break }
            if b == 0xE5 { x.deleted += 1 } else if d.data[i * 32 + 11] & 0x3F == Self.attrLFN { lfnSlots += 1 }
        }
        var owned = 0
        for e in entries(d) {
            x.insert(e.slot, e.firstSlot, e.longName, e.short[...])
            owned += e.slot - e.firstSlot
            guard e.firstSlot >= 0 else { x.regular = false; continue }
            for s in e.firstSlot..<e.slot where d.data[s * 32] == 0xE5 || d.data[s * 32 + 11] & 0x3F != Self.attrLFN {
                x.regular = false
            }
        }
        if owned != lfnSlots { x.regular = false }
        d.index = x
        return x
    }

    /// The first entry in slot order whose long name or short name is `name`, ignoring case.
    private func find(_ d: Dir, _ name: String) -> Entry? {
        let x = index(d)
        guard let slot = x.byName[FATNames.upcase(name)]?.min(), let e = x.entries[slot] else { return nil }
        return Entry(firstSlot: e.firstSlot, slot: slot, longName: e.longName, short: Array(d.data[slot * 32..<(slot + 1) * 32]))
    }

    /// FatLocateFreeDirents(): slots for `count` entries. The never used slots after the last entry come first
    /// (fastfat left deleted slots alone while there was room at the end: measured in WinPE), then the first run
    /// of deleted slots; otherwise the directory grows by a zeroed cluster and the set starts at the old end.
    private func freeSlots(_ d: Dir, _ count: Int) throws -> Int {
        let x = index(d)
        let slots = d.data.count / 32
        if slots - x.end >= count { return x.end }
        if x.deleted >= count {
            var run = 0, runStart = 0
            for i in 0..<x.end {
                if d.data[i * 32] == 0xE5 {
                    if run == 0 { runStart = i }
                    run += 1
                    if run == count { return runStart }
                } else { run = 0 }
            }
        }
        let start = x.end
        if d.first == 0 { throw IOErr("\(device): the root directory is full") }
        while d.data.count / 32 - start < count {
            let c = try allocate(1, after: d.clusters.last)
            d.clusters += c
            d.data += [UInt8](repeating: 0, count: clusterBytes)
            try dev.writeOnce(Data(count: clusterBytes), at: clusterOffset(c[0]))
        }
        return start
    }

    private func stamp(_ t: Date, roundUp: Bool = false) -> FATTime.Stamp { FATTime.stamp(t, bias: bias, roundUp: roundUp) }

    /// FatConstructDirent(): a new entry set (long name entries if needed) for `name` in `d`.
    private func addEntry(_ d: Dir, name: String, attr: UInt8, cluster: UInt32, size: UInt32) throws -> Entry {
        // A long name has at most 255 characters (20 entries; the sequence number has 5 bits): fastfat refuses more
        guard name.utf16.count <= 255 else { throw IOErr("\(name): bad name length") }
        var shortName: [UInt8]
        var nt: UInt8 = 0
        var needLFN = false
        var created = FATTime.Stamp(date: 0, time: 0, tenMs: 0)
        var tunnelled = false
        let tkey = d.path.appending(FATNames.upcase(name))
        if let t = tunnel[tkey], now().timeIntervalSince(t.time) <= 15 {
            // File name tunnelling (FsRtlFindInTunnelCache): a name deleted or renamed away within 15 seconds gives
            // its creation time and short name to the new file
            created = t.created
            tunnelled = true
        }
        tunnel[tkey] = nil
        let x = index(d)
        if let s = FATNames.shortForm(name), x.shortNames[s.name] == nil {
            // The upper-cased name itself, with a long name when the case or the characters need one
            shortName = s.name; nt = s.nt; needLFN = s.longName
        } else {
            needLFN = true
            var g = FATNames.Generator(name)
            repeat { shortName = g.next() } while x.shortNames[shortName] != nil
        }
        if !tunnelled { created = stamp(createdAt) }
        let u = Array(name.utf16)
        let lfnCount = needLFN ? (u.count + 12) / 13 : 0
        let start = try freeSlots(d, lfnCount + 1)
        let sum = FATNames.lfnChecksum(shortName)
        for k in 0..<lfnCount {
            let ord = lfnCount - k
            var ent = [UInt8](repeating: 0, count: 32)
            ent[0] = UInt8(ord) | (k == 0 ? 0x40 : 0)
            ent[11] = Self.attrLFN; ent[13] = sum
            let offs = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
            for (j, o) in offs.enumerated() {
                let idx = (ord - 1) * 13 + j
                let v: UInt16 = idx < u.count ? u[idx] : (idx == u.count ? 0 : 0xFFFF)
                ent[o] = UInt8(v & 0xFF); ent[o + 1] = UInt8(v >> 8)
            }
            d.data.replaceSubrange((start + k) * 32..<(start + k + 1) * 32, with: ent)
        }
        let w = stamp(createdAt, roundUp: true)
        var s = [UInt8](repeating: 0, count: 32)
        s.replaceSubrange(0..<11, with: shortName)
        s[11] = attr; s[12] = nt
        s[13] = created.tenMs
        put16(&s, 14, created.time); put16(&s, 16, created.date)
        put16(&s, 18, w.date)
        put16(&s, 20, UInt16(cluster >> 16)); put16(&s, 26, UInt16(cluster & 0xFFFF))
        put16(&s, 22, w.time); put16(&s, 24, w.date)
        put32(&s, 28, size)
        let slot = start + lfnCount
        d.data.replaceSubrange(slot * 32..<(slot + 1) * 32, with: s)
        d.dirty = true
        if start == x.end {
            // Entries stop at the first never used slot: a used slot right after the new set (another system's
            // data) is read from now on, so the index is built again
            x.end = slot + 1
            if x.end < d.data.count / 32 && d.data[x.end * 32] != 0 { x.regular = false }
        } else {
            x.deleted -= lfnCount + 1
        }
        if x.regular { x.insert(slot, start, needLFN ? u : nil, s[...]) } else { d.index = nil }
        return Entry(firstSlot: start, slot: slot, longName: needLFN ? u : nil, short: s)
    }

    /// The time the entry being created is stamped with (set by the callers just before addEntry()).
    private var createdAt = Date()

    private func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    private func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        put16(&b, o, UInt16(v & 0xFFFF)); put16(&b, o + 2, UInt16(v >> 16))
    }

    private func update(_ d: Dir, _ e: Entry, _ body: (inout [UInt8]) -> Void) {
        var s = Array(d.data[e.slot * 32..<(e.slot + 1) * 32])
        body(&s)
        d.data.replaceSubrange(e.slot * 32..<(e.slot + 1) * 32, with: s)
        d.dirty = true
    }

    private func deleteEntry(_ d: Dir, _ e: Entry) {
        if let x = d.index, x.regular {
            x.remove(e.slot, d.data[e.slot * 32..<e.slot * 32 + 11])
            x.deleted += e.slot - e.firstSlot + 1
        } else {
            d.index = nil
        }
        for s in e.firstSlot...e.slot { d.data[s * 32] = 0xE5 }
        d.dirty = true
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
        var d = try rootDir()
        for (i, name) in c.enumerated() {
            if let ent = find(d, name) {
                guard ent.isDirectory else { throw IOErr("\(rel): a file is in the way") }
                guard let nd = try dir(c[0...i]) else { throw IOErr("\(rel): path not found") }
                d = nd
                continue
            }
            // FatCreateNewDirectory(): one zeroed cluster with "." and "..", entry times also on "." and ".."
            // The entry comes first: when the parent has to grow for it, the parent's new cluster comes before the
            // new directory's (measured in WinPE)
            createdAt = now()
            var ent = try addEntry(d, name: name, attr: Self.attrDirectory, cluster: 0, size: 0)
            let cl = try allocate(1)[0]
            update(d, ent) { s in
                self.put16(&s, 20, UInt16(cl >> 16)); self.put16(&s, 26, UInt16(cl & 0xFFFF))
            }
            ent.short = Array(d.data[ent.slot * 32..<(ent.slot + 1) * 32])
            var data = [UInt8](repeating: 0, count: clusterBytes)
            var dot = ent.short
            dot.replaceSubrange(0..<11, with: Array(".          ".utf8))
            dot[12] = 0
            var dotdot = dot
            dotdot.replaceSubrange(0..<11, with: Array("..         ".utf8))
            let pc = d.first == rootCluster && fatBits == 32 ? 0 : d.first
            put16(&dotdot, 20, UInt16(pc >> 16)); put16(&dotdot, 26, UInt16(pc & 0xFFFF))
            data.replaceSubrange(0..<32, with: dot)
            data.replaceSubrange(32..<64, with: dotdot)
            let path = childPath(d.path, ent)
            let nd = Dir(path: path, first: cl, clusters: [cl], data: data)
            nd.dirty = true
            dirs[path] = nd
            d = nd
        }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        guard !readOnly else { throw IOErr("read-only") }
        guard size <= UInt64(UInt32.max) else { throw IOErr("\(rel): file too large for FAT") }
        let (d, name) = try parent(rel, create: true)
        createdAt = now()
        var ent: Entry
        var kept: [UInt32] = []
        if let old = find(d, name) {
            // CREATE_ALWAYS on an existing file: overwritten in place, keeping its entry, its name and its clusters
            // (the new data went into the old file's clusters first, then grew from the hint: measured in WinPE)
            guard !old.isDirectory else { throw IOErr("\(rel): is a directory") }
            kept = chain(old.cluster)
            ent = old
            update(d, old) { s in
                s[11] = (s[11] & ~(Self.attrReadOnly)) | Self.attrArchive
                self.put32(&s, 28, 0)
            }
            ent.short = Array(d.data[old.slot * 32..<(old.slot + 1) * 32])
        } else {
            ent = try addEntry(d, name: name, attr: Self.attrArchive, cluster: 0, size: 0)
        }
        let sink = FATFileSink(volume: self, dir: d, slot: ent.slot, name: rel)
        sink.clusters = kept
        // CreatePreallocatedFile(): SetEndOfFile(size)
        if size > 0 { try sink.reserve(size) }
        return sink
    }

    /// The FileSink's view of the volume
    fileprivate func extend(_ sink: FATFileSink, to clusters: Int) throws {
        let more = clusters - sink.clusters.count
        guard more > 0 else { return }
        let got = try allocate(more, after: sink.clusters.last)
        if sink.clusters.isEmpty {
            update(sink.dir, entryAt(sink.dir, sink.slot)) { s in
                self.put16(&s, 20, UInt16(got[0] >> 16)); self.put16(&s, 26, UInt16(got[0] & 0xFFFF))
            }
        }
        sink.clusters += got
    }

    fileprivate func setSize(_ sink: FATFileSink, _ size: UInt32, written: Bool) {
        // Release what lies beyond the size (a file written short of its preallocation)
        let need = (Int(size) + clusterBytes - 1) / clusterBytes
        if need < sink.clusters.count {
            free(Array(sink.clusters[need...]))
            sink.clusters.removeSubrange(need...)
            if let l = sink.clusters.last { setFAT(l, eoc) }
        }
        let t = now()
        update(sink.dir, entryAt(sink.dir, sink.slot)) { s in
            self.put32(&s, 28, size)
            if sink.clusters.isEmpty { self.put16(&s, 20, 0); self.put16(&s, 26, 0) }
            if written {
                // FatCommonCleanup(): a modified file gets the cleanup time as its last write time and access date
                let w = self.stamp(t, roundUp: true)
                self.put16(&s, 22, w.time); self.put16(&s, 24, w.date); self.put16(&s, 18, w.date)
            }
        }
    }

    fileprivate func writeData(_ sink: FATFileSink, _ buf: UnsafeRawBufferPointer, at offset: UInt64) throws {
        // `buf` is sector aligned and lies inside the file's clusters; write run by run. File data goes through
        // WriteFileWithRetry(), as Rufus writes files (dev.write); the metadata is the FAT driver's (writeOnce)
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

    private func entryAt(_ d: Dir, _ slot: Int) -> Entry {
        Entry(firstSlot: slot, slot: slot, longName: nil, short: Array(d.data[slot * 32..<(slot + 1) * 32]))
    }

    func setTimes(_ rel: String, created c: Date?, modified: Date?, accessed: Date?) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        update(d, ent) { s in
            if let c { let t = self.stamp(c); s[13] = t.tenMs; self.put16(&s, 14, t.time); self.put16(&s, 16, t.date) }
            if let m = modified { let t = self.stamp(m, roundUp: true); self.put16(&s, 22, t.time); self.put16(&s, 24, t.date) }
            if let a = accessed { self.put16(&s, 18, self.stamp(a).date) }
        }
        if ent.isDirectory, let sub = try dir(try components(rel)[...]) {
            // "." carries the directory's own times
            sub.data.replaceSubrange(11..<32, with: d.data[ent.slot * 32 + 11..<(ent.slot + 1) * 32])
            sub.data[12] = 0
            sub.data.replaceSubrange(20..<22, with: [UInt8](arrayLiteral: UInt8(sub.first >> 16 & 0xFF), UInt8(sub.first >> 24)))
            sub.data.replaceSubrange(26..<28, with: [UInt8](arrayLiteral: UInt8(sub.first & 0xFF), UInt8(sub.first >> 8 & 0xFF)))
            sub.dirty = true
        }
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        update(d, ent) { s in s[11] = hidden ? s[11] | Self.attrHidden : s[11] & ~Self.attrHidden }
    }

    /// CreateFile(..., attributes, ...): the attributes plus the archive bit fastfat adds to a new file.
    func setDOSAttributes(_ rel: String, _ attributes: UInt8) throws {
        let (d, name) = try parent(rel, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(rel): not found") }
        update(d, ent) { s in s[11] = (s[11] & Self.attrDirectory) | (attributes & 0x27) | (s[11] & Self.attrDirectory == 0 ? Self.attrArchive : 0) }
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
        let s = ent.short
        tunnel[d.path.appending(FATNames.upcase(name))] = (now(), FATTime.Stamp(date: UInt16(s[16]) | UInt16(s[17]) << 8,
                                                                  time: UInt16(s[14]) | UInt16(s[15]) << 8, tenMs: s[13]),
                                            Array(s[0..<11]))
        free(chain(ent.cluster))
        deleteEntry(d, ent)
    }

    func rename(_ from: String, _ to: String) throws {
        let (d, name) = try parent(from, create: false)
        guard let ent = find(d, name) else { throw IOErr("\(from): not found") }
        let (d2, name2) = try parent(to, create: true)
        // MoveFile() (and the CRT's rename()) fail when the new name exists; a new case of the same name is no clash
        if let old = find(d2, name2), old.slot != ent.slot || d2 !== d { throw IOErr("rename \(to): File exists") }
        // FatRenameEx(): the old entry set goes, a new one is made for the new name with the same data
        let s = ent.short
        deleteEntry(d, ent)
        createdAt = now()
        let ne = try addEntry(d2, name: name2, attr: s[11], cluster: ent.cluster, size: ent.size)
        update(d2, ne) { n in
            n.replaceSubrange(13..<20, with: s[13..<20])
            n.replaceSubrange(22..<26, with: s[22..<26])
            if s[11] & Self.attrDirectory == 0 { n[11] |= Self.attrArchive }
        }
        if ent.isDirectory {
            let oldKey = childPath(d.path, ent)
            try flush()   // nothing cached under the old path is lost
            for k in dirs.keys where oldKey.covers(k) { dirs[k] = nil }
            if d2 !== d, let moved = try dir(try components(to)[...]), moved.data.count >= 64,
               Array(moved.data[32..<43]) == Array("..         ".utf8) {
                // A directory moved to another parent: its ".." takes the new parent's first cluster (0 for the
                // root), as FatCreateNewDirectory() sets it; only the cluster fields change
                let pc = d2.first == rootCluster && fatBits == 32 ? 0 : d2.first
                var dd = Array(moved.data[32..<64])
                put16(&dd, 20, UInt16(pc >> 16)); put16(&dd, 26, UInt16(pc & 0xFFFF))
                moved.data.replaceSubrange(32..<64, with: dd)
                moved.dirty = true
            }
        }
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let c = try components(rel)
        guard let name = c.last, let d = try dir(c.dropLast()), let ent = find(d, name), !ent.isDirectory else { return false }
        var left = Int(ent.size)
        for cl in chain(ent.cluster) {
            guard left > 0 else { break }
            let n = min(left, clusterBytes)
            let data = try dev.read(at: clusterOffset(cl), count: clusterBytes)
            try data.prefix(n).withUnsafeBytes { try body($0) }
            left -= n
        }
        return true
    }

    /// Writes the directories and the FATs back, then FSInfo as fastfat leaves it at dismount.
    func finish() throws {
        guard !finished else { return }
        finished = true
        guard !readOnly else { return }
        try flush()
        try writeFSInfo()
        dev.sync()
    }

    /// FSInfo as fastfat leaves it at dismount when clusters changed: the actual free count, and as the next free
    /// cluster one past the highest cluster allocated, counted within fastfat's 65536-cluster bitmap window
    /// (0x17AC6 is written as 0x7AC6: measured in WinPE).
    private func writeFSInfo() throws {
        guard fatBits == 32, fsInfoSector > 0, fsInfoSector < reserved else { return }
        let off = UInt64(fsInfoSector * bps)
        var s = [UInt8](try dev.read(at: off, count: bps))
        guard s[0..<4] == [0x52, 0x52, 0x61, 0x41], s[484..<488] == [0x72, 0x72, 0x41, 0x61] else { return }
        var n = s
        put32(&n, 488, UInt32(freeClusters))
        if let h = highest { put32(&n, 492, (h + 1) & 0xFFFF) }
        guard n != s else { return }
        s = n
        try dev.writeOnce(Data(s), at: off)
    }

    func flush() throws {
        for d in dirs.values where d.dirty {
            if d.first == 0 {
                try dev.writeOnce(Data(d.data), at: UInt64((reserved + fatCount * fatSectors) * bps))
            } else {
                for (i, c) in d.clusters.enumerated() {
                    try dev.writeOnce(Data(d.data[i * clusterBytes..<(i + 1) * clusterBytes]), at: clusterOffset(c))
                }
            }
            d.dirty = false
        }
        if !dirtyFATSectors.isEmpty {
            var raw = [UInt8](repeating: 0, count: fatSectors * bps)
            for i in 0..<(clusterCount + 2) {
                let v = fat[i]
                switch fatBits {
                case 32:
                    let o = i * 4
                    // The reserved top 4 bits of FAT32 entries are kept as zero, as fastfat writes them
                    raw[o] = UInt8(v & 0xFF); raw[o + 1] = UInt8(v >> 8 & 0xFF); raw[o + 2] = UInt8(v >> 16 & 0xFF); raw[o + 3] = UInt8(v >> 24 & 0x0F)
                case 16:
                    raw[i * 2] = UInt8(v & 0xFF); raw[i * 2 + 1] = UInt8(v >> 8)
                default:
                    let o = i * 3 / 2
                    if i & 1 == 0 { raw[o] = UInt8(v & 0xFF); raw[o + 1] = (raw[o + 1] & 0xF0) | UInt8(v >> 8 & 0x0F) }
                    else { raw[o] = (raw[o] & 0x0F) | UInt8((v & 0x0F) << 4); raw[o + 1] = UInt8(v >> 4 & 0xFF) }
                }
            }
            // Keep FAT[0]/FAT[1] (media byte, clean shutdown bits) and FAT32's reserved bits exactly as on the disk
            let disk = try dev.read(at: UInt64(reserved * bps), count: fatSectors * bps)
            if fatBits == 32 {
                for i in 0..<(clusterCount + 2) { raw[i * 4 + 3] |= disk[i * 4 + 3] & 0xF0 }
            }
            let head = fatBits == 32 ? 8 : (fatBits == 16 ? 4 : 3)
            raw.replaceSubrange(0..<head, with: disk[0..<head])
            for s in dirtyFATSectors.sorted() where s < fatSectors {
                for f in 0..<fatCount {
                    try dev.writeOnce(Data(raw[s * bps..<(s + 1) * bps]), at: UInt64((reserved + f * fatSectors + s) * bps))
                }
            }
            dirtyFATSectors.removeAll()
        }
    }
}

/// A file being written: preallocated like CreatePreallocatedFile(), data written in place, sector aligned.
final class FATFileSink: FileSink {
    unowned let volume: FATVolumeWriter
    let dir: FATVolumeWriter.Dir
    let slot: Int
    let name: String
    var clusters: [UInt32] = []
    private var reserved: UInt64 = 0
    private var written: UInt64 = 0
    private var pending = [UInt8]()
    private var closed = false

    init(volume: FATVolumeWriter, dir: FATVolumeWriter.Dir, slot: Int, name: String) {
        self.volume = volume; self.dir = dir; self.slot = slot; self.name = name
    }

    func reserve(_ size: UInt64) throws {
        try volume.extend(self, to: Int((size + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes)))
        reserved = size
        volume.setSize(self, UInt32(size), written: false)
    }

    func write(_ data: UnsafeRawBufferPointer) throws {
        guard !closed else { throw IOErr("\(name): closed") }
        pending.append(contentsOf: data)
        let cb = volume.clusterBytes
        if pending.count >= 1 << 20 {
            let n = pending.count / cb * cb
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
        guard total <= UInt64(UInt32.max) else { throw IOErr("\(name): file too large for FAT") }
        // The last sector is padded with zeros, as the cache manager writes it
        let bps = volume.bps
        let tail = pending.count
        if tail > 0 {
            pending += [UInt8](repeating: 0, count: (bps - tail % bps) % bps)
            let n = pending.count
            let end = written + UInt64(tail)
            let need = Int((end + UInt64(volume.clusterBytes) - 1) / UInt64(volume.clusterBytes))
            if need > clusters.count { try volume.extend(self, to: need) }
            try pending.withUnsafeBytes { p in try volume.writeData(self, UnsafeRawBufferPointer(rebasing: p[0..<n]), at: written) }
            pending = []
        }
        volume.setSize(self, UInt32(total), written: total > 0 || reserved > 0)
    }
}
