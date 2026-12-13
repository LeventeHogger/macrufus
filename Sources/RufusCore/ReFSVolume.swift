import Foundation

/// A ReFS 3.14 volume read back: boot sector, superblock and its copies, both checkpoints, every table the checkpoint's
/// roots name and every object's table, with each checksum verified. `check()` adds the structural rules Windows
/// relies on (node layout, key order, the descriptors' counts, the allocators against the pages in use). The tests
/// compare FormatExReFS' volumes with Windows' through it; debug builds dump volumes with it.
public final class ReFSVolume {
    public typealias Reader = (_ offset: UInt64, _ count: Int) throws -> [UInt8]

    public enum Failure: Error, CustomStringConvertible {
        case invalid(String)
        public var description: String { switch self { case .invalid(let s): return "ReFS: \(s)" } }
    }

    /// The checkpoint's roots, in order
    public static let rootNames = ["objects", "medium allocator", "container allocator", "schema", "parent-child",
                                   "objects copy", "block reference counts", "containers", "containers copy",
                                   "schema copy", "container index", "integrity state", "small allocator"]
    /// Roots whose pages are named by physical cluster numbers (the container tables and their allocator)
    public static let physicalRoots: Set<Int> = [7, 8, 12]

    public struct Page: Sendable {
        /// Physical clusters
        public var lcns: [UInt64]
        /// Clusters as the reference names them (virtual, except in the physical roots)
        public var named: [UInt64]
        public var bytes: [UInt8]
        public var node: ReFS.Node
    }

    public struct Table: Sendable {
        public var pages: [Page]
        public var rows: [ReFS.Row]
        public var root: Page { pages[0] }
    }

    let read: Reader
    public let boot: [UInt8]
    public let sectorBytes: Int
    public let clusterBytes: Int
    public let sectors: UInt64
    public let serial: UInt64
    public let containerClusters: UInt64
    public let pageBytes: Int
    public var clusters: UInt64 { sectors * UInt64(sectorBytes) / UInt64(clusterBytes) }
    public let superblock: [UInt8]
    public let checkpointLCNs: [UInt64]
    /// The current checkpoint (higher clock)
    public let checkpoint: [UInt8]
    public let checkpointLCN: UInt64
    /// Every checkpoint that checks out (cluster, bytes), the current one included
    public let validCheckpoints: [(lcn: UInt64, bytes: [UInt8])]
    public let roots: [ReFS.PageRef]
    /// Container id -> first physical cluster
    public private(set) var containerStarts: [UInt64: UInt64] = [:]
    public private(set) var containerRows: [ReFS.Row] = []
    var shift: Int

    public init(read: @escaping Reader) throws {
        self.read = read
        boot = try read(0, 512)
        guard boot.count == 512, Array(boot[3..<11]) == Array("ReFS".utf8) + [0, 0, 0, 0],
              Array(boot[0x10..<0x14]) == Array("FSRS".utf8) else { throw Failure.invalid("no ReFS boot sector") }
        sectors = ReFS.get64(boot, 0x18)
        sectorBytes = Int(ReFS.get32(boot, 0x20))
        clusterBytes = sectorBytes * Int(ReFS.get32(boot, 0x24))
        serial = ReFS.get64(boot, 0x38)
        guard [512, 4096].contains(sectorBytes), [4096, 65536].contains(clusterBytes) else { throw Failure.invalid("geometry") }
        guard boot[0x28] == ReFS.versionMajor, boot[0x29] == ReFS.versionMinor else {
            throw Failure.invalid("version \(boot[0x28]).\(boot[0x29])")
        }
        containerClusters = ReFS.get64(boot, 0x40) / UInt64(clusterBytes)
        guard containerClusters > 0, containerClusters.nonzeroBitCount == 1 else { throw Failure.invalid("container size") }
        shift = containerClusters.trailingZeroBitCount + 1
        pageBytes = clusterBytes == 4096 ? 16384 : clusterBytes

        let sb = try Self.readCluster(read, 0x1E, clusterBytes)
        superblock = sb
        guard Array(sb[0..<4]) == Array("SUPB".utf8) else { throw Failure.invalid("no superblock") }
        let co = Int(ReFS.get32(sb, 0x70)), cc = Int(ReFS.get32(sb, 0x74))
        guard cc == 2, co + 16 <= clusterBytes else { throw Failure.invalid("checkpoint list") }
        checkpointLCNs = (0..<cc).map { ReFS.get64(sb, co + 8 * $0) }
        var best: (UInt64, UInt64, [UInt8])?
        var valid: [(lcn: UInt64, bytes: [UInt8])] = []
        for l in checkpointLCNs {
            let c = try Self.readCluster(read, l, clusterBytes)
            guard Array(c[0..<4]) == Array("CHKP".utf8), Self.selfReferenceHolds(c, at: 0x58, lcn: l, clusterBytes) else { continue }
            valid.append((l, c))
            let clock = ReFS.get64(c, 0x60)
            if best == nil || clock > best!.0 { best = (clock, l, c) }
        }
        guard let (_, cl, cp) = best else { throw Failure.invalid("no valid checkpoint") }
        checkpoint = cp; checkpointLCN = cl; validCheckpoints = valid
        let r = try Self.rootReferences(cp)
        guard r.count == 13 else { throw Failure.invalid("\(r.count) roots") }
        roots = r
        let ct = try table(root: 7)
        containerRows = ct.rows
        for row in ct.rows {
            guard row.value.count >= 32 else { throw Failure.invalid("container row") }
            containerStarts[ReFS.get64(row.value, 0)] = ReFS.get64(row.value, row.value.count - 16)
        }
    }

    /// A checkpoint's root references
    public static func rootReferences(_ cp: [UInt8]) throws -> [ReFS.PageRef] {
        let n = Int(ReFS.get32(cp, 0x90))
        let arr = ReFS.get32(cp, 0x78) & 0x200 != 0 ? Int(ReFS.get32(cp, 0x94)) : 0x94
        return try (0..<n).map { i in
            guard arr + 4 * i + 4 <= cp.count, let ref = ReFS.PageRef(cp, at: Int(ReFS.get32(cp, arr + 4 * i))) else {
                throw Failure.invalid("root \(i)")
            }
            return ref
        }
    }

    static func readCluster(_ read: Reader, _ lcn: UInt64, _ cb: Int) throws -> [UInt8] {
        let b = try read(lcn * UInt64(cb), cb)
        guard b.count == cb else { throw Failure.invalid("short read at cluster \(lcn)") }
        return b
    }

    /// A superblock's (0x78) or checkpoint's (0x58) reference to itself names its cluster and checks out.
    static func selfReferenceHolds(_ b: [UInt8], at field: Int, lcn: UInt64, _ cb: Int) -> Bool {
        let o = Int(ReFS.get32(b, field)), l = Int(ReFS.get32(b, field + 4))
        guard l == ReFS.pageRefBytes, o + l <= cb, let ref = ReFS.PageRef(b, at: o), ref.lcns[0] == lcn,
              ReFS.get64(b, 0x20) == lcn else { return false }
        var z = b
        z.replaceSubrange(o..<(o + l), with: [UInt8](repeating: 0, count: l))
        return ref.matches(z)
    }

    /// Virtual cluster -> physical: start of the container (vlcn >> (log2(clusters per container) + 1)) + offset.
    public func physical(_ v: UInt64) throws -> UInt64 {
        guard let s = containerStarts[v >> UInt64(shift)] else { throw Failure.invalid("cluster 0x\(String(v, radix: 16)) in no container") }
        return s + (v & (containerClusters - 1))
    }

    public func readPage(_ ref: ReFS.PageRef, physical phys: Bool) throws -> Page {
        let per = pageBytes / clusterBytes
        let named = Array(ref.lcns.prefix(per))
        var lcns: [UInt64] = []
        var data: [UInt8] = []
        for l in named {
            let p = phys ? l : try physical(l)
            guard p < clusters else { throw Failure.invalid("page past the volume") }
            lcns.append(p)
            data += try Self.readCluster(read, p, clusterBytes)
        }
        guard ref.matches(data) else { throw Failure.invalid("checksum of page at 0x\(String(named[0], radix: 16))") }
        guard Array(data[0..<4]) == Array("MSB+".utf8) else { throw Failure.invalid("page signature at 0x\(String(named[0], radix: 16))") }
        for (i, l) in named.enumerated() where ReFS.get64(data, 0x20 + 8 * i) != l {
            throw Failure.invalid("page at 0x\(String(named[0], radix: 16)) names other clusters")
        }
        let node = try ReFS.parseNode(data, at: 0x50, end: data.count)
        return Page(lcns: lcns, named: named, bytes: data, node: node)
    }

    /// Every page of a table, root first (depth first), and its rows in key order.
    public func table(_ ref: ReFS.PageRef, physical phys: Bool = false) throws -> Table {
        var pages: [Page] = []
        var rows: [ReFS.Row] = []
        var seen = Set<UInt64>()
        func walk(_ r: ReFS.PageRef, level: Int?, depth: Int) throws {
            guard depth < 16, seen.insert(r.lcns[0]).inserted else { throw Failure.invalid("page loop") }
            let p = try readPage(r, physical: phys)
            if let l = level, Int(p.node.level) != l { throw Failure.invalid("level") }
            // Node flags: 1 index node, 2 root, 4 allocator (as the root)
            let f = p.node.flags, rootFlags = pages.first?.node.flags ?? f
            if (f & 1 != 0) != (p.node.level > 0) || (f & 2 != 0) != (depth == 0) || f & 4 != rootFlags & 4 {
                throw Failure.invalid("node flags 0x\(String(f, radix: 16)) at level \(p.node.level)")
            }
            pages.append(p)
            if p.node.level == 0 {
                rows += p.node.rows
            } else {
                for row in p.node.rows {
                    guard let c = ReFS.PageRef(row.value, at: 0) else { throw Failure.invalid("index row") }
                    try walk(c, level: Int(p.node.level) - 1, depth: depth + 1)
                }
            }
        }
        try walk(ref, level: nil, depth: 0)
        return Table(pages: pages, rows: rows)
    }

    public func table(root i: Int) throws -> Table { try table(roots[i], physical: Self.physicalRoots.contains(i)) }

    /// The object table's rows: object id -> the row's value (its table's reference at 0x20)
    public func objects() throws -> [(id: UInt64, value: [UInt8])] {
        try table(root: 0).rows.map { (ReFS.get64($0.key, 8), $0.value) }
    }

    public func objectTable(_ id: UInt64) throws -> Table? {
        guard let o = try objects().first(where: { $0.id == id }), let ref = ReFS.PageRef(o.value, at: 0x20) else { return nil }
        return try table(ref)
    }

    /// The files of the root directory (object 0x600) whose records its name rows hold, by name
    public func rootFiles() throws -> [(name: String, record: ReFS.FileRecord)] {
        guard let root = try objectTable(0x600) else { throw Failure.invalid("no root directory") }
        return root.rows.compactMap { r in
            guard r.key.count > 4, r.key[0] == 0x30, r.key[2] == 1, let rec = ReFS.FileRecord(r.value) else { return nil }
            return (String(decoding: stride(from: 4, to: r.key.count - 1, by: 2).map { ReFS.get16(r.key, $0) }, as: UTF16.self), rec)
        }
    }

    /// A file's data, from its record or its clusters
    public func data(of rec: ReFS.FileRecord) throws -> [UInt8] {
        if let d = rec.inline { return Array(d.prefix(Int(rec.size))) }
        var out = [UInt8](repeating: 0, count: Int(rec.allocated))
        for x in rec.extents {
            for k in 0..<Int(x.count) {
                let at = (Int(x.fileCluster) + k) * clusterBytes
                guard at + clusterBytes <= out.count else { throw Failure.invalid("extent past the file's end") }
                out.replaceSubrange(at..<(at + clusterBytes), with: try Self.readCluster(read, try physical(x.vlcn + UInt64(k)), clusterBytes))
            }
        }
        return Array(out.prefix(Int(rec.size)))
    }

    // MARK: - Checks

    /// Problems found; empty when the volume is consistent.
    public func check() -> [String] {
        var problems: [String] = []
        // Boot sector and its copy in the volume's last sector
        if ReFS.bootChecksum(boot) != ReFS.get16(boot, 0x16) { problems.append("boot sector checksum") }
        if let last = try? read((sectors - 1) * UInt64(sectorBytes), 512), last != boot { problems.append("backup boot sector") }
        // Superblock and its two copies
        for l in [0x1E, clusters - 3, clusters - 2] {
            guard let s = try? Self.readCluster(read, l, clusterBytes), Self.selfReferenceHolds(s, at: 0x78, lcn: l, clusterBytes) else {
                problems.append("superblock at 0x\(String(l, radix: 16))"); continue
            }
            var a = s, b = superblock
            for z in [0x20, 0xD0] { a.replaceSubrange(z..<(z + 0x30), with: [UInt8](repeating: 0, count: 0x30)); b.replaceSubrange(z..<(z + 0x30), with: [UInt8](repeating: 0, count: 0x30)) }
            if a != b { problems.append("superblock copy at 0x\(String(l, radix: 16)) differs") }
        }
        // Tables
        var used: [UInt64: String] = [:]
        func claim(_ p: Page, _ name: String) {
            for l in p.lcns {
                if let o = used[l] { problems.append("cluster 0x\(String(l, radix: 16)) in \(o) and \(name)") }
                used[l] = name
            }
        }
        var tables: [(String, Int?, Table)] = []
        var directories = Set<String>()
        for i in 0..<roots.count {
            do { tables.append((Self.rootNames[i], i, try table(root: i))) } catch { problems.append("\(Self.rootNames[i]): \(error)") }
        }
        if let objs = try? objects() {
            for o in objs {
                guard let ref = ReFS.PageRef(o.value, at: 0x20) else { problems.append("object \(o.id): reference"); continue }
                if o.id >= 0x520 && o.id != 0x540 && o.id != 0x541 { directories.insert("object 0x\(String(o.id, radix: 16))") }
                do { tables.append(("object 0x\(String(o.id, radix: 16))", nil, try table(ref))) } catch {
                    problems.append("object 0x\(String(o.id, radix: 16)): \(error)")
                }
            }
        }
        for (name, _, t) in tables {
            for p in t.pages { claim(p, name) }
            problems += checkTable(name, t, ordered: !directories.contains(name))
        }
        // Files' data clusters (records embedded in directory rows)
        for (name, _, t) in tables where directories.contains(name) && name != "object 0x530" {
            for r in t.rows where r.key.count > 4 && r.key[0] == 0x30 && r.key[2] == 1 {
                let file = String(decoding: stride(from: 4, to: r.key.count - 1, by: 2).map { ReFS.get16(r.key, $0) }, as: UTF16.self)
                guard let rec = ReFS.FileRecord(r.value) else { problems.append("\(name): record of \(file)"); continue }
                var clustersMapped: UInt64 = 0
                for x in rec.extents {
                    clustersMapped += UInt64(x.count)
                    for k in 0..<UInt64(x.count) {
                        guard let p = try? physical(x.vlcn + k) else { problems.append("\(name): \(file) maps cluster 0x\(String(x.vlcn + k, radix: 16)) in no container"); break }
                        if let o = used[p] { problems.append("cluster 0x\(String(p, radix: 16)) in \(o) and \(file)") }
                        used[p] = "file \(file)"
                    }
                }
                if rec.inline == nil && clustersMapped * UInt64(clusterBytes) != rec.allocated {
                    problems.append("\(name): \(file) maps \(clustersMapped) clusters for \(rec.allocated) bytes")
                }
            }
        }
        // Allocators: every page in use is marked used in the allocator that serves its table
        if tables.count >= 13 {
            let alloc = allocatorBitmaps(tables)
            for (l, name) in used {
                if !alloc.isUsed(l) { problems.append("cluster 0x\(String(l, radix: 16)) of \(name) is free in its allocator") }
            }
            for l in checkpointLCNs + [0x1E, clusters - 3, clusters - 2] where !alloc.isUsed(l) {
                problems.append("cluster 0x\(String(l, radix: 16)) (checkpoint or superblock) is free")
            }
            problems += alloc.problems
        }
        return problems
    }

    func checkTable(_ name: String, _ t: Table, ordered: Bool) -> [String] {
        var p: [String] = []
        for (i, page) in t.pages.enumerated() {
            let n = page.node
            // Row area walked row by row must reach the end of the rows
            let h = 0x50 + Int(ReFS.get32(page.bytes, 0x50))
            var o = 0x28
            while o < Int(n.rowEnd) {
                let s = Int(ReFS.get32(page.bytes, h + o))
                if s < 0x10 || s % 8 != 0 { p.append("\(name): page \(i): row area broken at 0x\(String(o, radix: 16))"); break }
                o += s
            }
            if h + Int(n.indexEnd) != page.bytes.count {
                p.append("\(name): page \(i): key index does not end the page")
            }
            if n.flags & 8 != 0 {
                for (k, r) in n.rows.enumerated() where !r.key.isEmpty && r.key.count >= 8 {
                    let d = ReFS.get64(r.key, 0) &- n.base
                    if d < 0xFFFF && n.markers[k] != UInt16(d) { p.append("\(name): page \(i): key delta \(k)") }
                }
            }
            if i == 0 {
                let count = ReFS.get64(page.bytes, 0x50 + 0x20)
                if Int(count) != t.rows.count { p.append("\(name): descriptor counts \(count) rows, table has \(t.rows.count)") }
                let below = ReFS.get64(page.bytes, 0x50 + 0x18)
                if Int(below) != t.pages.count - 1 { p.append("\(name): descriptor counts \(below) pages below, table has \(t.pages.count - 1)") }
            }
        }
        // Keys in order and unique (directories sort names through the upcase table, security descriptors otherwise: not compared)
        for i in 1..<max(1, t.rows.count) where ordered && Self.compareKeys(t.rows[i - 1].key, t.rows[i].key) >= 0 {
            p.append("\(name): keys out of order at row \(i)")
        }
        return p
    }

    /// Keys compare as the little-endian numbers of their u64 words, word by word, then by length (as tables sort)
    static func compareKeys(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let n = min(a.count, b.count)
        var i = 0
        while i < n {
            let w = min(8, n - i)
            var x: UInt64 = 0, y: UInt64 = 0
            for k in (0..<w).reversed() { x = x << 8 | UInt64(a[i + k]); y = y << 8 | UInt64(b[i + k]) }
            if x != y { return x < y ? -1 : 1 }
            i += w
        }
        return a.count == b.count ? 0 : (a.count < b.count ? -1 : 1)
    }

    struct Allocation {
        /// (first cluster, clusters, bitmap or nil for a uniform range, uniform used)
        var ranges: [(UInt64, UInt64, [UInt8]?, Bool)] = []
        var problems: [String] = []
        func isUsed(_ l: UInt64) -> Bool {
            for (s, n, bm, u) in ranges where l >= s && l < s + n {
                guard let bm else { return u }
                let i = Int(l - s)
                return i / 8 < bm.count && bm[i / 8] & (1 << (i % 8)) != 0
            }
            return false
        }
    }

    /// The medium, container and small allocators' rows (roots 1, 2, 12).
    func allocatorBitmaps(_ tables: [(String, Int?, Table)]) -> Allocation {
        var a = Allocation()
        for (name, idx, t) in tables {
            guard let i = idx, [1, 2, 12].contains(i) else { continue }
            var total: UInt64 = 0, free: UInt64 = 0
            for r in t.rows {
                let v = r.value
                guard v.count >= 0x18 else { a.problems.append("\(name): short row"); continue }
                let s = ReFS.get64(v, 0), n = ReFS.get64(v, 8), f = UInt64(ReFS.get16(v, 0x10)), kind = ReFS.get16(v, 0x12)
                total += n
                if kind == 2 {
                    // All free: the count, or 0xFFFF where it does not fit
                    let allFree = f != 0
                    if allFree && f != min(n, 0xFFFF) { a.problems.append("\(name): uniform row with \(f) free") }
                    a.ranges.append((s, n, nil, !allFree))
                    if allFree { free += n }
                } else {
                    let bm = Array(v[0x18...])
                    var set = 0
                    for bit in 0..<Int(min(n, UInt64(bm.count * 8))) where bm[bit / 8] & (1 << (bit % 8)) != 0 { set += 1 }
                    if UInt64(set) + f != n { a.problems.append("\(name): row 0x\(String(s, radix: 16)) counts \(f) free, bitmap has \(Int(n) - set)") }
                    a.ranges.append((s, n, bm, true))
                    free += f
                }
            }
            _ = total; _ = free
        }
        return a
    }
}
