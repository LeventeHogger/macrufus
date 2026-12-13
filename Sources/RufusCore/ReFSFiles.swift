import Foundation

// Files in ReFS 3.14 directories: the record a directory's name row embeds, and the writer that adds small files to
// the root of a volume FormatExReFS made, the way refs.sys stores what Rufus' SetAutorun() writes (icon.c).

extension ReFS {
    /// A run of a file's clusters: virtual cluster, first cluster in the file, clusters
    public struct Extent: Equatable, Sendable {
        public var vlcn: UInt64
        public var fileCluster: UInt32
        public var count: UInt32
        public init(vlcn: UInt64, fileCluster: UInt32, count: UInt32) { self.vlcn = vlcn; self.fileCluster = fileCluster; self.count = count }
    }

    /// A file's record (the value of its name row, key flags 1): a header of 0xA8 bytes, then a node of attribute
    /// rows. Data under 2 KiB is inline ($DATA 0x80000001, 0x80); larger data is in clusters, mapped by the live level
    /// (0x1000) of the stream set, whose header row has id 8 ($DATA 0x80000002, 0x000E0080).
    public struct FileRecord: Equatable, Sendable {
        public var created: UInt64, modified: UInt64, changed: UInt64, accessed: UInt64
        public var attributes: UInt32
        /// Key of the security descriptor: hash (low half) and index
        public var securityId: UInt64
        public var size: UInt64
        public var allocated: UInt64
        public var fileId: UInt64
        /// Inline data (the allocated bytes), or nil
        public var inline: [UInt8]?
        public var extents: [Extent]

        /// Inline data goes up to 2 KiB less one byte (format 3.11 and later)
        public static let inlineLimit = 0x800

        public init(time: UInt64, attributes: UInt32, securityId: UInt64, fileId: UInt64, data: [UInt8], extents: [Extent], clusterBytes: Int) {
            created = time; modified = time; changed = time; accessed = time
            self.attributes = attributes; self.securityId = securityId; self.fileId = fileId
            size = UInt64(data.count)
            if extents.isEmpty {
                allocated = UInt64(ReFS.align8(data.count))
                inline = data + [UInt8](repeating: 0, count: Int(allocated) - data.count)
            } else {
                allocated = UInt64(extents.reduce(0) { $0 + Int($1.count) } * clusterBytes)
                inline = nil
            }
            self.extents = extents
        }

        public init?(_ v: [UInt8]) {
            guard v.count >= 0xA8 + 0x28, ReFS.get32(v, 0) == 0xA8, let node = try? ReFS.parseNode(v, at: 0, end: v.count) else { return nil }
            created = ReFS.get64(v, 0x28); modified = ReFS.get64(v, 0x30); changed = ReFS.get64(v, 0x38); accessed = ReFS.get64(v, 0x40)
            attributes = ReFS.get32(v, 0x48); securityId = ReFS.get64(v, 0x50)
            size = ReFS.get64(v, 0x58); allocated = ReFS.get64(v, 0x60); fileId = ReFS.get64(v, 0x80)
            inline = nil; extents = []
            for r in node.rows where r.key.count >= 0x10 {
                let marker = ReFS.get32(r.key, 8), type = ReFS.get32(r.key, 12)
                if marker == 0x8000_0001 && type == 0x80 && r.value.count >= 0x3C {
                    inline = Array(r.value[0x3C...])
                } else if marker == 0x8000_0002 && type == 0x000E_0080 && r.key.count >= 0x18 && ReFS.get64(r.key, 0x10) == 0x1000 {
                    guard let x = Self.extents(r.value) else { return nil }
                    extents = x
                }
            }
        }

        /// The raw extent records of a level's map (no row headers), in key index order
        static func extents(_ v: [UInt8]) -> [Extent]? {
            guard v.count >= 0x88 else { return nil }
            let h = Int(ReFS.get32(v, 0))
            guard h + 0x28 <= v.count, v[h + 0x0C] == 0 else { return nil }  // maps of index pages are not read
            let kis = Int(ReFS.get32(v, h + 0x10)), n = Int(ReFS.get32(v, h + 0x14))
            guard h + kis + 4 * n <= v.count else { return nil }
            var out: [Extent] = []
            for i in 0..<n {
                let r = h + Int(ReFS.get32(v, h + kis + 4 * i) & 0xFFFF)
                guard r + 0x18 <= v.count else { return nil }
                out.append(Extent(vlcn: ReFS.get64(v, r), fileCluster: ReFS.get32(v, r + 0x0C), count: ReFS.get32(v, r + 0x14)))
            }
            return out
        }

        /// The record as refs.sys writes it once the file is closed
        public func encoded() -> [UInt8] {
            var rows: [ReFS.Row] = []
            if let d = inline {
                // $DATA inline: 0x04 0x30 + allocated, 0x0C 0x30, allocated, size, valid length, allocated, 2, the bytes
                var v = ReFS.le32(0) + ReFS.le32(UInt32(0x30 + d.count)) + ReFS.le32(0x0C) + ReFS.le32(0x30)
                v += ReFS.le64(0) + ReFS.le64(UInt64(d.count)) + ReFS.le64(size) + ReFS.le64(size) + ReFS.le64(UInt64(d.count)) + ReFS.le32(2)
                v += d
                rows.append(ReFS.Row(key: ReFS.le64(UInt64(v.count)) + ReFS.le32(0x8000_0001) + ReFS.le32(0x80), value: v))
            } else {
                // The stream set's header (id 8: next level 0x1001, one level), then its live level with the map
                let hv = ReFS.le64(0x1001) + ReFS.le64(1) + [UInt8](repeating: 0, count: 0x18)
                rows.append(ReFS.Row(key: Self.levelKey(hv.count, level: 8, parent: 8, last: 1), value: hv))
                var lv = [UInt8](repeating: 0, count: 0x88)
                ReFS.put32(&lv, 0, 0x88); ReFS.put32(&lv, 4, 0x0001_0028); ReFS.put32(&lv, 8, 1); ReFS.put32(&lv, 0x0C, 0x200)
                ReFS.put32(&lv, 0x10, 0x200); ReFS.put16(&lv, 0x14, 2); ReFS.put64(&lv, 0x20, UInt64(extents.count))
                ReFS.put32(&lv, 0x2C, 0x28); ReFS.put64(&lv, 0x30, allocated); ReFS.put64(&lv, 0x38, size); ReFS.put64(&lv, 0x40, size)
                ReFS.put64(&lv, 0x48, allocated); ReFS.put64(&lv, 0x50, 1)
                // The map: raw 24-byte records, room for two at least, key index high halves the first cluster in the file
                let space = max(0x70, ReFS.align8(0x28 + extents.count * 0x1C))
                var m = [UInt8](repeating: 0, count: space)
                let kis = space - 4 * extents.count
                for (i, x) in extents.enumerated() {
                    let o = 0x28 + 0x18 * i
                    ReFS.put64(&m, o, x.vlcn); ReFS.put16(&m, o + 8, 0x50); ReFS.put16(&m, o + 0x0A, 0x18)
                    ReFS.put32(&m, o + 0x0C, x.fileCluster); ReFS.put32(&m, o + 0x14, x.count)
                    ReFS.put32(&m, kis + 4 * i, UInt32(o) | x.fileCluster << 16)
                }
                let rowEnd = 0x28 + 0x18 * extents.count
                ReFS.put32(&m, 0, 0x28); ReFS.put32(&m, 4, UInt32(rowEnd)); ReFS.put32(&m, 8, UInt32(kis - rowEnd))
                m[0x0D] = 0x0E; ReFS.put32(&m, 0x10, UInt32(kis)); ReFS.put32(&m, 0x14, UInt32(extents.count)); ReFS.put32(&m, 0x20, UInt32(space))
                lv += m
                rows.append(ReFS.Row(key: Self.levelKey(lv.count, level: 0x1000, parent: 8, last: 0), value: lv, flags: 1))
            }
            let space = ReFS.align8(rows.reduce(0x28) { $0 + $1.size + 4 })
            let node = ReFS.encodeNode(rows: rows, level: 0, flags: 2, space: space)
            var h = [UInt8](repeating: 0, count: 0xA8)
            ReFS.put32(&h, 0, 0xA8); ReFS.put32(&h, 4, 0x0001_0028); ReFS.put32(&h, 8, 1); ReFS.put32(&h, 0x0C, 0x1E0)
            ReFS.put32(&h, 0x10, 0x1E0); ReFS.put32(&h, 0x14, 2); ReFS.put64(&h, 0x20, UInt64(rows.count))
            for (i, t) in [created, modified, changed, accessed].enumerated() { ReFS.put64(&h, 0x28 + 8 * i, t) }
            ReFS.put32(&h, 0x48, attributes); ReFS.put32(&h, 0x4C, inline != nil ? 8 : 0); ReFS.put64(&h, 0x50, securityId)
            ReFS.put64(&h, 0x58, size); ReFS.put64(&h, 0x60, allocated); ReFS.put64(&h, 0x80, fileId); ReFS.put32(&h, 0x98, 1)
            return h + node
        }

        static func levelKey(_ valueBytes: Int, level: UInt64, parent: UInt64, last: UInt64) -> [UInt8] {
            ReFS.le64(UInt64(valueBytes)) + ReFS.le32(0x8000_0002) + ReFS.le32(0x000E_0080) + ReFS.le64(level) + ReFS.le64(parent) + ReFS.le64(last)
        }
    }

    /// The volume's upcase table (objects 7 and 8): the units FormatExReFSData lists map elsewhere, the rest to themselves
    static let upcase: [UInt16] = {
        var up = (0..<65536).map { UInt16($0) }
        for (first, count, delta) in FormatExReFSData.upcaseRuns {
            for c in Int(first)..<(Int(first) + Int(count)) { up[c] = UInt16(truncatingIfNeeded: c + Int(delta)) }
        }
        return up
    }()

    /// Directory rows sort by row type, then file id rows (0x20) by id and name rows (0x30) by name through the
    /// upcase table; the key flags at 2 do not count
    static func compareDirectoryKeys(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let ta = get16(a, 0), tb = get16(b, 0)
        if ta != tb { return ta < tb ? -1 : 1 }
        if ta == 0x30 {
            let ua = stride(from: 4, to: a.count - 1, by: 2).map { upcase[Int(get16(a, $0))] }
            let ub = stride(from: 4, to: b.count - 1, by: 2).map { upcase[Int(get16(b, $0))] }
            for (x, y) in zip(ua, ub) where x != y { return x < y ? -1 : 1 }
            return ua.count == ub.count ? 0 : (ua.count < ub.count ? -1 : 1)
        }
        return ReFSVolume.compareKeys(a, b)
    }

    /// The descriptor refs.sys gives a file an elevated administrator creates in the root of a volume Windows' format
    /// made: the root's ACEs that objects inherit, generic rights mapped and without inheritance flags (the root's
    /// DACL is not auto-inherited), owner BUILTIN\Administrators, group "None" of that Windows installation
    /// (S-1-5-21-<machine>-513). Windows draws the machine part at setup; MacRufus uses the Mac's
    /// (MachineIdentity.machineSID), the same for every volume.
    public static func fileSecurityDescriptor(machine: (UInt32, UInt32, UInt32)) -> [UInt8] {
        func sid(_ auth: UInt8, _ subs: [UInt32]) -> [UInt8] { [1, UInt8(subs.count), 0, 0, 0, 0, 0, auth] + subs.flatMap { le32($0) } }
        func ace(_ mask: UInt32, _ s: [UInt8]) -> [UInt8] { [0, 0] + le16(UInt16(8 + s.count)) + le32(mask) + s }
        let admins = sid(5, [32, 544])
        var aces: [UInt8] = ace(0x1F01FF, admins)
        aces += ace(0x1F01FF, sid(5, [18]))
        aces += ace(0x1301BF, sid(5, [11]))
        aces += ace(0x1200A9, sid(5, [32, 545]))
        var dacl: [UInt8] = [2, 0]
        dacl += le16(UInt16(8 + aces.count))
        dacl += le32(4)
        dacl += aces
        let group = sid(5, [21, machine.0, machine.1, machine.2, 513])
        let owner = UInt32(0x14 + dacl.count)
        var sd: [UInt8] = [1, 0, 4, 0x80]
        sd += le32(owner)
        sd += le32(owner + UInt32(admins.count))
        sd += le32(0)
        sd += le32(0x14)
        sd += dacl
        sd += admins
        sd += group
        return sd
    }

    /// fileSecurityDescriptor() with the Mac's machine SID: the group of new files is the same on every volume this
    /// Mac writes, ReFS or NTFS (where libntfs-3g gets it from mr_ntfs_set_machine_sid()).
    public static var machineFileSecurityDescriptor: [UInt8] {
        let m = MachineIdentity.machineSID
        return fileSecurityDescriptor(machine: (m[0], m[1], m[2]))
    }

    /// The security table's hash of a descriptor (as NTFS' $Secure: rotate left 3 and add, word by word)
    static func securityHash(_ d: [UInt8]) -> UInt32 {
        var h: UInt32 = 0
        for i in stride(from: 0, to: d.count / 4 * 4, by: 4) { h = (h << 3 | h >> 29) &+ get32(d, i) }
        return h
    }
}

/// Adds files to the root directory of a volume that FormatExReFS made and nothing has changed since, as refs.sys
/// leaves them after Rufus' SetAutorun() (icon.c): a name row with the file's record and a file id row in the root's
/// table, the root's times, a security descriptor row, the data inline or in clusters of the medium allocator's data
/// band, and every table, allocator row, object table entry and checkpoint reference that changes with them. Pages
/// are rewritten where they are (the volume has never been mounted: no older checkpoint to keep), with the same clocks.
public struct ReFSFileWriter {
    public enum Failure: Error, CustomStringConvertible {
        case unsupported(String), exists(String), full
        public var description: String {
            switch self {
            case .unsupported(let s): return "ReFS volume not supported for writing: \(s)"
            case .exists(let s): return "\(s) already exists"
            case .full: return "no room for the file"
            }
        }
    }

    let v: ReFSVolume
    let cb: Int
    var writes: [UInt64: [UInt8]] = [:]
    /// Root tables changed beside the object tables and the medium allocator (the container tables)
    var newRoots: [Int: ReFS.PageRef] = [:]

    public init(_ v: ReFSVolume) throws {
        self.v = v
        cb = v.clusterBytes
        // Both checkpoints name the same tables: nothing has been committed since the format
        let refs = try v.validCheckpoints.map { try ReFSVolume.rootReferences($0.bytes) }
        guard v.validCheckpoints.count == 2, refs[0] == refs[1] else { throw Failure.unsupported("checkpoints differ") }
    }

    /// A file of the root directory: its writes (byte offsets in the volume), to be written before the next file.
    /// `time`: FILETIME of its four times; `attributes`: as stored (FILE_ATTRIBUTE_ARCHIVE for a new file).
    public static func addRootFile(_ v: ReFSVolume, name: String, data: [UInt8], attributes: UInt32, time: UInt64,
                                   security: [UInt8]) throws -> [(offset: UInt64, bytes: [UInt8])] {
        var w = try ReFSFileWriter(v)
        try w.add(name: name, data: data, attributes: attributes, time: time, security: security)
        return w.writes.keys.sorted().map { ($0, w.writes[$0]!) }
    }

    // MARK: - Pages

    /// The rows of a page's node in row area order (removed rows included) and the key index (row numbers)
    static func rowArea(_ b: [UInt8]) -> (rows: [ReFS.Row], index: [Int], header: Int) {
        let h = 0x50 + Int(ReFS.get32(b, 0x50))
        let rowEnd = Int(ReFS.get32(b, h + 4)), kis = Int(ReFS.get32(b, h + 0x10)), n = Int(ReFS.get32(b, h + 0x14))
        var rows: [ReFS.Row] = [], at: [Int: Int] = [:]
        var o = 0x28
        while o < rowEnd {
            let r = h + o, size = Int(ReFS.get32(b, r))
            let ko = Int(ReFS.get16(b, r + 4)), kl = Int(ReFS.get16(b, r + 6)), vo = Int(ReFS.get16(b, r + 10)), vl = Int(ReFS.get16(b, r + 12))
            at[o] = rows.count
            rows.append(ReFS.Row(key: Array(b[(r + ko)..<(r + ko + kl)]), value: Array(b[(r + vo)..<(r + vo + vl)]),
                                 flags: ReFS.get16(b, r + 8), keyInValue: ko == vo && kl > 0))
            o += size
        }
        let index = (0..<n).compactMap { at[Int(ReFS.get32(b, h + kis + 4 * $0) & 0xFFFF)] }
        return (rows, index, h)
    }

    /// A page's bytes with its node rebuilt from `rows` (row area order) and `index`, the descriptor's row count set
    static func rebuild(_ page: [UInt8], rows: [ReFS.Row], index: [Int], rowCount: Int) -> [UInt8] {
        var b = page
        let h = 0x50 + Int(ReFS.get32(b, 0x50))
        let old = try? ReFS.parseNode(b, at: 0x50, end: b.count)
        let node = ReFS.encodeNode(rows: rows, level: old?.level ?? 0, flags: old?.flags ?? 2, space: b.count - h, index: index)
        b.replaceSubrange(h..<b.count, with: node)
        if h > 0x58 { ReFS.put64(&b, 0x50 + 0x20, UInt64(rowCount)) }
        return b
    }

    /// Replaces a row's value of the same length in a page, found by key through the key index
    static func patchRow(_ page: inout [UInt8], key: [UInt8], value: [UInt8]) -> Bool {
        let (rows, index, h) = rowArea(page)
        guard let i = index.first(where: { rows[$0].key == key }), rows[i].value.count == value.count else { return false }
        var o = 0x28
        for k in 0..<i { o += rows[k].size }
        let vo = h + o + Int(ReFS.get16(page, h + o + 10))
        page.replaceSubrange(vo..<(vo + value.count), with: value)
        return true
    }

    mutating func store(_ p: ReFSVolume.Page, _ bytes: [UInt8]) -> ReFS.PageRef {
        for (i, l) in p.lcns.enumerated() { writes[l * UInt64(cb)] = Array(bytes[(i * cb)..<((i + 1) * cb)]) }
        return ReFS.PageRef(lcns: p.named + [UInt64](repeating: 0, count: 4 - p.named.count), kind: 2, checksum: ReFS.crc64(bytes))
    }

    // MARK: - Adding a file

    mutating func add(name: String, data: [UInt8], attributes: UInt32, time: UInt64, security: [UInt8]) throws {
        guard let root = try v.objectTable(0x600), root.pages.count == 1 else { throw Failure.unsupported("root directory") }
        guard let sec = try v.objectTable(0x530), sec.pages.count == 1 else { throw Failure.unsupported("security table") }
        let objects = try v.table(root: 0), objectsCopy = try v.table(root: 5)
        guard objects.pages.count == 1, objectsCopy.pages.count == 1 else { throw Failure.unsupported("object table") }
        let nameKey: [UInt8] = [0x30, 0, 1, 0] + name.utf16.flatMap { ReFS.le16($0) }
        if root.rows.contains(where: { $0.key.count > 4 && $0.key[0] == 0x30 && ReFS.compareDirectoryKeys($0.key, nameKey) == 0 }) {
            throw Failure.exists(name)
        }
        guard let rootObject = objects.rows.first(where: { ReFS.get64($0.key, 8) == 0x600 }), rootObject.value.count == 0x58 else {
            throw Failure.unsupported("root directory entry")
        }
        let fileId = ReFS.get64(rootObject.value, 0x50) + 1

        // Security descriptor: an equal one, else a new row (key: size, index, hash)
        let hash = ReFS.securityHash(security)
        var secRows = Self.rowArea(sec.root.bytes)
        var secIndex: UInt32 = 1
        if let same = sec.rows.first(where: { $0.value.count == 12 + security.count && Array($0.value[12...]) == security }) {
            secIndex = ReFS.get32(same.value, 4)
        } else {
            secIndex = UInt32(sec.rows.filter { ReFS.get32($0.key, 12) == hash }.count + 1)
            let size = UInt32(12 + security.count)
            let row = ReFS.Row(key: ReFS.le64(UInt64(size)) + ReFS.le32(secIndex) + ReFS.le32(hash),
                               value: ReFS.le32(hash) + ReFS.le32(secIndex) + ReFS.le32(size) + security)
            secRows.rows.append(row)
            secRows.index.append(secRows.rows.count - 1)
            secRows.index.sort { a, b in
                let x = secRows.rows[a].key, y = secRows.rows[b].key
                return (ReFS.get32(x, 12), ReFS.get32(x, 8)) < (ReFS.get32(y, 12), ReFS.get32(y, 8))
            }
        }
        let secRef = store(sec.root, Self.rebuild(sec.root.bytes, rows: secRows.rows, index: secRows.index, rowCount: secRows.index.count))
        let securityId = UInt64(hash) | UInt64(secIndex) << 32

        // Data: inline under 2 KiB, else in clusters
        var extents: [ReFS.Extent] = []
        var medRef: ReFS.PageRef?
        if data.count >= ReFS.FileRecord.inlineLimit {
            let n = (data.count + cb - 1) / cb
            let (clusters, ref) = try allocate(n)
            medRef = ref
            for (s, c) in Self.runs(n) {
                // One extent per contiguous piece of the run
                var k = s
                while k < s + c {
                    var e = k + 1
                    while e < s + c && clusters[e] == clusters[e - 1] + 1 { e += 1 }
                    extents.append(ReFS.Extent(vlcn: try virtual(clusters[k]), fileCluster: UInt32(k), count: UInt32(e - k)))
                    k = e
                }
            }
            for k in 0..<n {
                var c = Array(data[(k * cb)..<min(data.count, (k + 1) * cb)])
                c += [UInt8](repeating: 0, count: cb - c.count)
                writes[clusters[k] * UInt64(cb)] = c
            }
        }
        let rec = ReFS.FileRecord(time: time, attributes: attributes, securityId: securityId, fileId: fileId, data: data,
                                  extents: extents, clusterBytes: cb)

        // Root directory: the file id row (0x20, 0x8000, id; value: the name's offset and length, the name), the
        // name row with the record, and the root's own times
        var area = Self.rowArea(root.root.bytes)
        let nameBytes = Array(name.utf16).flatMap { ReFS.le16($0) }
        var idValue = ReFS.le64(0) + ReFS.le16(0x0C) + ReFS.le16(UInt16(nameBytes.count)) + nameBytes
        idValue += [UInt8](repeating: 0, count: ReFS.align8(idValue.count) - idValue.count)
        area.rows.append(ReFS.Row(key: ReFS.le16(0x20) + ReFS.le16(0x8000) + ReFS.le32(0) + ReFS.le64(fileId) + ReFS.le64(0), value: idValue))
        area.index.append(area.rows.count - 1)
        area.rows.append(ReFS.Row(key: nameKey, value: rec.encoded(), flags: 1))
        area.index.append(area.rows.count - 1)
        area.index.sort { ReFS.compareDirectoryKeys(area.rows[$0].key, area.rows[$1].key) < 0 }
        guard let own = area.index.first(where: { area.rows[$0].key == ReFS.le32(0x10) }), area.rows[own].value.count >= 0x48 else {
            throw Failure.unsupported("root directory row")
        }
        for at in [0x30, 0x38, 0x40] { ReFS.put64(&area.rows[own].value, at, time) }
        let rootRef = store(root.root, Self.rebuild(root.root.bytes, rows: area.rows, index: area.index, rowCount: area.index.count))

        // Object tables: the two directories' references, the root's last file id
        func objectValue(_ id: UInt64, _ ref: ReFS.PageRef, lastId: UInt64?) throws -> [UInt8] {
            guard var val = objects.rows.first(where: { ReFS.get64($0.key, 8) == id })?.value else { throw Failure.unsupported("object \(id)") }
            val.replaceSubrange(0x20..<0x50, with: ref.bytes)
            if let l = lastId { ReFS.put64(&val, 0x50, l) }
            return val
        }
        let newObjects = [(UInt64(0x600), try objectValue(0x600, rootRef, lastId: fileId)), (0x530, try objectValue(0x530, secRef, lastId: nil))]
        for (i, t) in [(0, objects), (5, objectsCopy)] {
            var b = t.root.bytes
            for (id, val) in newObjects where !Self.patchRow(&b, key: ReFS.le64(0) + ReFS.le64(id), value: val) {
                throw Failure.unsupported("object table row \(id)")
            }
            newRoots[i] = store(t.root, b)
        }
        if let m = medRef { newRoots[1] = m }

        // Checkpoints: the new roots, sealed again
        for (lcn, cp) in v.validCheckpoints {
            var c = cp
            let arr = ReFS.get32(c, 0x78) & 0x200 != 0 ? Int(ReFS.get32(c, 0x94)) : 0x94
            for (i, r) in newRoots {
                let o = Int(ReFS.get32(c, arr + 4 * i))
                c.replaceSubrange(o..<(o + ReFS.pageRefBytes), with: r.bytes)
            }
            ReFS.sealSelfReference(&c, refOffset: Int(ReFS.get32(c, 0x58)), lcn: lcn, clusterBytes: cb)
            writes[lcn * UInt64(cb)] = c
        }
    }

    /// The runs of a new file of `n` clusters on contiguous clusters: refs.sys splits them at the file's clusters 1,
    /// 64, 256 and every 256 after
    static func runs(_ n: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var s = 0
        while s < n {
            let e = min(n, s == 0 ? 1 : s < 64 ? 64 : s < 256 ? 256 : (s / 256 + 1) * 256)
            out.append((s, e - s))
            s = e
        }
        return out
    }

    func virtual(_ phys: UInt64) throws -> UInt64 {
        let cpc = v.containerClusters, start = phys / cpc * cpc
        guard let id = v.containerStarts.first(where: { $0.value == start })?.key else { throw Failure.unsupported("container of 0x\(String(phys, radix: 16))") }
        return id << UInt64(cpc.trailingZeroBitCount + 1) | (phys - start)
    }

    /// The pages from a root table's root down to the leaf whose rows hold `key` (the rows' first 64 bits)
    func descend(root i: Int, to key: UInt64) throws -> [ReFSVolume.Page] {
        let phys = ReFSVolume.physicalRoots.contains(i)
        var path = [try v.readPage(v.roots[i], physical: phys)]
        while path.last!.node.level > 0 {
            guard let child = path.last!.node.rows.first(where: { $0.key.isEmpty || ReFS.get64($0.key, 0) >= key }),
                  let ref = ReFS.PageRef(child.value, at: 0) else { throw Failure.unsupported("table \(i) index") }
            path.append(try v.readPage(ref, physical: phys))
        }
        return path
    }

    /// Stores a path's changed leaf and the index pages above it, each pointing at its new child; returns the root
    /// page's bytes, not stored (the leaf's own when the root is the leaf)
    mutating func storePath(_ path: [ReFSVolume.Page], leaf: [UInt8]) throws -> [UInt8] {
        guard path.count > 1 else { return leaf }
        var below = store(path.last!, leaf)
        for k in stride(from: path.count - 2, through: 0, by: -1) {
            var b = path[k].bytes
            let childLcn = path[k + 1].named[0]
            guard let r = path[k].node.rows.first(where: { ReFS.PageRef($0.value, at: 0)?.lcns[0] == childLcn }) else {
                throw Failure.unsupported("index row")
            }
            var val = r.value
            val.replaceSubrange(0..<ReFS.pageRefBytes, with: below.bytes)
            guard Self.patchRow(&b, key: r.key, value: val) else { throw Failure.unsupported("index row") }
            if k == 0 { return b }
            below = store(path[k], b)
        }
        return leaf
    }

    /// `n` clusters for a file's data where refs.sys puts a new volume's first file. From 32 GiB, at the start of the
    /// medium allocator's data container (descriptor 0x84): its free run becomes a free run, a bitmap row for the
    /// container and a free run after it (the old row a tombstone, the new ones appended), and the container loses
    /// its "empty" flag. Below, in the data band's first container (0x68). The allocator's totals change, and the pages
    /// above. Returns each file cluster's physical cluster.
    mutating func allocate(_ n: Int) throws -> ([UInt64], ReFS.PageRef) {
        let med = try v.table(root: 1)
        let desc = Array(med.root.bytes[0x50...])
        let cpc = v.containerClusters
        let dataContainer = ReFS.get64(desc, 0x84)
        let target = dataContainer != 0 ? dataContainer : ReFS.get64(desc, 0x68)
        let path = try descend(root: 1, to: target)
        var leaf = path.last!.bytes
        guard let row = path.last!.node.rows.first(where: {
            ReFS.get64($0.value, 0) <= target && target < ReFS.get64($0.value, 0) + ReFS.get64($0.value, 8)
        }), row.value.count >= 0x18 else { throw Failure.unsupported("data row") }
        let start = ReFS.get64(row.value, 0), count = ReFS.get64(row.value, 8), kind = ReFS.get16(row.value, 0x12)
        var clusters: [UInt64]
        var added = 0
        if [1, 5].contains(kind) && row.value.count >= 0x18 + Int(count) / 8 {
            var val = row.value
            func used(_ i: Int) -> Bool { val[0x18 + i / 8] & (1 << (i % 8)) != 0 }
            // The first cluster right after the longest used run (the format's own pages), the rest in the first free
            // run that holds them (measured: 1120 MiB at 4 KB, 2 GiB at 64 KB)
            var longest = (0, 0), i = 0
            while i < Int(count) {
                var e = i
                while e < Int(count) && used(e) { e += 1 }
                if e - i > longest.1 { longest = (i, e - i) }
                i = max(e, i + 1)
            }
            let at = longest.0 + longest.1
            guard at < Int(count), !used(at) else { throw Failure.full }
            val[0x18 + at / 8] |= 1 << (at % 8)
            var picked = [at]
            if n > 1 {
                guard let r = (0...(Int(count) - n + 1)).first(where: { s in !(s..<(s + n - 1)).contains(where: used) }) else {
                    throw Failure.full
                }
                picked += Array(r..<(r + n - 1))
                for k in r..<(r + n - 1) { val[0x18 + k / 8] |= 1 << (k % 8) }
            }
            // The free count; 0x16 counts metadata clusters and stays
            ReFS.put16(&val, 0x10, ReFS.get16(val, 0x10) - UInt16(n))
            guard Self.patchRow(&leaf, key: row.key, value: val) else { throw Failure.unsupported("medium allocator leaf") }
            clusters = picked.map { start + UInt64($0) }
        } else if kind == 2 && ReFS.get16(row.value, 0x16) == 0 && dataContainer != 0 && target % cpc == 0
                    && target + cpc <= start + count && n <= Int(cpc) {
            func uniform(_ s: UInt64, _ c: UInt64) -> ReFS.Row {
                let v = ReFS.le64(s) + ReFS.le64(c) + ReFS.le16(UInt16(min(c, 0xFFFF))) + ReFS.le16(2) + ReFS.le16(0x200) + ReFS.le16(0)
                return ReFS.Row(key: Array(v[0..<16]), value: v, keyInValue: true)
            }
            var bits = [UInt8](repeating: 0, count: Int(cpc) / 8)
            for i in 0..<n { bits[i / 8] |= 1 << (i % 8) }
            let bv = ReFS.le64(target) + ReFS.le64(cpc) + ReFS.le16(UInt16(Int(cpc) - n)) + ReFS.le16(1) + ReFS.le16(0x218)
                + ReFS.le16(0) + bits
            var new: [ReFS.Row] = []
            if target > start { new.append(uniform(start, target - start)) }
            new.append(ReFS.Row(key: Array(bv[0..<16]), value: bv, keyInValue: true))
            if target + cpc < start + count { new.append(uniform(target + cpc, start + count - target - cpc)) }
            var area = Self.rowArea(leaf)
            guard let old = area.index.first(where: { area.rows[$0].key == row.key }) else { throw Failure.unsupported("medium allocator leaf") }
            area.rows[old].flags |= 4
            area.index.removeAll { $0 == old }
            for r in new { area.rows.append(r); area.index.append(area.rows.count - 1) }
            area.index.sort { ReFS.get64(area.rows[$0].key, 0) < ReFS.get64(area.rows[$1].key, 0) }
            let node = path.last!.node, h = area.header
            guard 0x28 + area.rows.reduce(0, { $0 + $1.size }) + 4 * area.index.count <= leaf.count - h else {
                throw Failure.unsupported("medium allocator leaf full")
            }
            let keys = area.index.map { ReFS.get64(area.rows[$0].key, 0) }
            let deltas = node.flags & 8 != 0 && keys.allSatisfy { $0 >= node.base && $0 - node.base < 0xFFFF }
            leaf.replaceSubrange(h..<leaf.count, with: ReFS.encodeNode(rows: area.rows, level: 0, flags: deltas ? node.flags : node.flags & ~8,
                                                                       space: leaf.count - h, base: node.base, deltas: deltas, index: area.index))
            added = new.count - 1
            clusters = (0..<UInt64(n)).map { target + $0 }
        } else {
            throw Failure.unsupported("data row kind \(kind)")
        }
        var top = try storePath(path, leaf: leaf)
        // Descriptor: rows (0x20) and free clusters (0x38); 0x48 counts metadata clusters only
        ReFS.put64(&top, 0x50 + 0x20, ReFS.get64(top, 0x50 + 0x20) + UInt64(added))
        ReFS.put64(&top, 0x50 + 0x38, ReFS.get64(top, 0x50 + 0x38) - UInt64(n))
        if added > 0 { try markContainerUsed(target) }
        return (clusters, store(path[0], top))
    }

    /// Clears a container's "empty" flag (0x2000 at 0x14 of its row) in both container tables
    mutating func markContainerUsed(_ phys: UInt64) throws {
        let id = try virtual(phys) >> UInt64(v.containerClusters.trailingZeroBitCount + 1)
        for i in [7, 8] {
            let path = try descend(root: i, to: id)
            guard let row = path.last!.node.rows.first(where: { ReFS.get64($0.key, 0) == id }), row.value.count >= 0x18 else {
                throw Failure.unsupported("container \(id)")
            }
            var val = row.value
            ReFS.put32(&val, 0x14, ReFS.get32(val, 0x14) & ~0x2000)
            var leaf = path.last!.bytes
            guard Self.patchRow(&leaf, key: row.key, value: val) else { throw Failure.unsupported("container row") }
            newRoots[i] = store(path[0], try storePath(path, leaf: leaf))
        }
    }
}
