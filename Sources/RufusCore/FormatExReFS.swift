import Foundation

/// ReFS 3.14 the way Windows' format (fmifs FormatEx, which Rufus calls: format.c FormatNative) leaves a volume:
/// the same containers, checkpoints, log, tables and rows, with the page places Windows uses. MacRufus deviation:
/// macOS has no ReFS driver, so the volume is written here. Windows' own format is not deterministic (serial, GUIDs,
/// times and part of the page placement differ from one run to the next); FormatExReFS draws those afresh.
/// The size rules were measured on Windows 11 (refs.sys 10.0.26100) volumes from 1088 MiB to 4 TiB.
public enum FormatExReFS {
    /// Windows' smallest ReFS volume: 17 containers (1088 MiB); Format-Volume refuses anything smaller
    public static let minimumContainers: UInt64 = 17

    public enum Failure: Error, CustomStringConvertible {
        case tooSmall, geometry
        public var description: String {
            switch self {
            case .tooSmall: return "ReFS needs at least 1088 MiB"
            case .geometry: return "ReFS supports 512 and 4096-byte sectors, 4 KB and 64 KB clusters"
            }
        }
    }

    /// The volume: floor(partition / 64 MiB) containers
    public static func volumeBytes(partitionBytes: UInt64) -> UInt64 { partitionBytes / ReFS.containerBytes * ReFS.containerBytes }

    public struct Options: Sendable {
        public var partitionBytes: UInt64
        public var sectorBytes: Int
        public var clusterBytes: Int
        public var label: String
        /// FILETIME of the format
        public var time: UInt64
        /// The root directory's attributes after Rufus' SetFileAttributes(root, FILE_ATTRIBUTE_NOT_CONTENT_INDEXED)
        /// (format.c:1863-1866): Windows stores NOT_CONTENT_INDEXED | SYSTEM | HIDDEN for the root
        public var notContentIndexed = false
        public init(partitionBytes: UInt64, sectorBytes: Int, clusterBytes: Int, label: String, time: UInt64) {
            self.partitionBytes = partitionBytes; self.sectorBytes = sectorBytes; self.clusterBytes = clusterBytes
            self.label = label; self.time = time
        }
    }

    /// What to write, at byte offsets in the partition, in offset order. Nothing else needs writing.
    public struct Volume: Sendable {
        public var writes: [(offset: UInt64, bytes: [UInt8])]
        public var serial: UInt64
        public var clusters: UInt64
        public var freeClusters: UInt64
    }

    public static func filetime(_ d: Date) -> UInt64 { UInt64(max(0, (d.timeIntervalSince1970 + 11_644_473_600) * 10_000_000)) }

    // MARK: - Container layout

    /// Container classes in the container table
    enum Class: UInt32 { case metadata = 0x1, log = 0x4001, allocator = 0x4200, medium5 = 0x2040, medium9 = 0x2440, free = 0x2000 }

    struct Layout {
        let cb: Int, cpc: UInt64, n: Int, clusters: UInt64
        /// Clusters per metadata page (16 KB pages on 4 KB clusters)
        let ppc: Int
        let large: Bool
        var cls: [Class?]
        var ids: [UInt64]
        var nextId: UInt64 = 2
        var c1: UInt64 = 0, c2: UInt64 = 0
        var logStart = 0, logCount = 0
        var small: [Int] = []
        var formatter = 0
        var formatterBase: UInt64 = 0
        var allocators: [Int] = []
        var band5 = 0, band9: [Int] = []

        init(n: Int, cb: Int) {
            self.cb = cb; self.n = n
            cpc = ReFS.containerBytes / UInt64(cb); clusters = UInt64(n) * cpc
            ppc = cb == 4096 ? 4 : 1
            large = n >= 512  // 32 GiB and up: the formatter's tables in the first container, two allocation bands
            cls = Array(repeating: nil, count: n); ids = Array(repeating: 0, count: n)
        }

        mutating func take(_ p: Int, _ c: Class) { cls[p] = c; ids[p] = nextId; nextId += 1 }
        func lowestFree(from: Int = 0) -> Int { (from..<n).first { cls[$0] == nil }! }

        mutating func build() {
            // Checkpoints near 1% and 12% of the volume, on 4-cluster bounds at 4 KB (fitted on 75 Windows volumes)
            let al: UInt64 = cb == 4096 ? 4 : 1
            c1 = (clusters + 3565) / (100 * al) * al
            c2 = (12 * clusters + 3169) / (100 * al) * al
            for p in [0, Int(c1 / cpc), Int(c2 / cpc), n - 1] where cls[p] == nil { take(p, .metadata) }
            let s = lowestFree()
            take(s, .log)  // the small allocator's container
            small = [s]
            logCount = n >= 8192 ? 16 : n >= 64 ? 8 : 4
            logStart = (1..<n).first { s in s + logCount <= n && (s..<(s + logCount)).allSatisfy { cls[$0] == nil } }!
            for p in logStart..<(logStart + logCount) { take(p, .log) }
            // More small allocator containers on large volumes (fitted: 4 KB 1 to 4 TiB, 64 KB 512 GiB to 4 TiB)
            for _ in 0..<(cb == 4096 ? n * 100 / 524_288 : n / 3750) { let p = lowestFree(); take(p, .log); small.append(p) }
            if large {
                formatter = 0
                formatterBase = cb == 4096 ? 0x30 : 0x27
            } else {
                formatter = (2..<(n - 1)).first { cls[$0] == nil || cls[$0] == .metadata }!
                if cls[formatter] == nil { take(formatter, .metadata) }
                formatterBase = UInt64(formatter) * cpc
            }
            let logEnd = (small.last! > logStart ? small.last! : logStart + logCount - 1) + 1
            for _ in 0..<(2 + n / (cb == 4096 ? 200 : 2000)) { let p = lowestFree(from: logEnd); take(p, .allocator); allocators.append(p) }
            if !large {
                band5 = lowestFree()
            } else if cb == 4096 {
                band5 = lowestFree(from: 3 * n / 100 + 1 + logCount)
            } else {
                // 64 KB: 16 containers, then the log's length or 0.2% of the volume (measured: 40 GiB to 4 TiB)
                band5 = lowestFree(from: 16 + max(logCount, (n + 499) / 500))
            }
            // Small volumes number the bands' containers next; large ones number them with the free ones
            cls[band5] = .medium5
            if !large { ids[band5] = nextId; nextId += 1 }
            for _ in 0..<4 {
                let p = lowestFree(from: band5 + 1)
                cls[p] = .medium9; band9.append(p)
                if !large { ids[p] = nextId; nextId += 1 }
            }
            for p in 0..<n where ids[p] == 0 {
                if cls[p] == nil { cls[p] = .free }
                ids[p] = nextId; nextId += 1
            }
        }

        func vlcn(_ phys: UInt64) -> UInt64 {
            let p = Int(phys / cpc)
            return ids[p] << UInt64(cpc.trailingZeroBitCount + 1) | (phys % cpc)
        }
    }

    // MARK: - Cluster bitmaps

    /// Used clusters of one container
    struct Bitmap {
        var bits: [UInt8]
        init(_ cpc: UInt64) { bits = [UInt8](repeating: 0, count: Int(cpc / 8)) }
        func isSet(_ i: Int) -> Bool { bits[i / 8] & (1 << (i % 8)) != 0 }
        mutating func set(_ i: Int, _ n: Int) { for k in i..<(i + n) { bits[k / 8] |= 1 << (k % 8) } }
        var used: Int { bits.reduce(0) { $0 + $1.nonzeroBitCount } }
        /// `n` free clusters at `preferred`, else the first free run after it (aligned to `n`)
        mutating func allocate(_ n: Int, preferred: Int) -> Int {
            var o = preferred
            while (o..<(o + n)).contains(where: { isSet($0) }) { o = (o / n + 1) * n }
            set(o, n)
            return o
        }
    }

    // MARK: - Building

    public static func make(_ o: Options, random: @escaping () -> UInt64 = { UInt64.random(in: .min ... .max) }) throws -> Volume {
        guard [512, 4096].contains(o.sectorBytes), [4096, 65536].contains(o.clusterBytes) else { throw Failure.geometry }
        let n = Int(o.partitionBytes / ReFS.containerBytes)
        guard n >= minimumContainers else { throw Failure.tooSmall }
        var L = Layout(n: n, cb: o.clusterBytes)
        L.build()
        var b = Builder(L: L, o: o, random: random)
        return try b.run()
    }

    struct Builder {
        var L: Layout
        let o: Options
        let random: () -> UInt64
        let cb: Int, pageBytes: Int
        let tables: [String: FormatExReFSData.Table]
        var bitmaps: [Int: Bitmap] = [:]
        var writes: [UInt64: [UInt8]] = [:]
        var volSig: UInt32 = 0
        let lsn: UInt32
        let k4: Bool

        init(L: Layout, o: Options, random: @escaping () -> UInt64) {
            self.L = L; self.o = o; self.random = random
            cb = o.clusterBytes; k4 = cb == 4096
            pageBytes = k4 ? 16384 : 65536
            tables = Dictionary(uniqueKeysWithValues: (k4 ? FormatExReFSData.tables4K : FormatExReFSData.tables64K).map { ($0.name, $0) })
            lsn = k4 ? 9 : 0xB
        }

        func bytes(_ hex: String) -> [UInt8] {
            let s = Array(hex.utf8.filter { !$0.isWhitespace() })
            return stride(from: 0, to: s.count, by: 2).map { UInt8(hexValue(s[$0]) << 4 | hexValue(s[$0 + 1])) }
        }

        mutating func bitmap(_ p: Int) -> Bitmap { bitmaps[p] ?? Bitmap(L.cpc) }
        /// Clusters `lcn..<lcn+count` in use (in the container's own allocator)
        mutating func mark(_ lcn: UInt64, _ count: Int) {
            let p = Int(lcn / L.cpc)
            var m = bitmap(p); m.set(Int(lcn % L.cpc), count); bitmaps[p] = m
        }
        /// A page's clusters in container `p`, at `preferred` (cluster in the container) or the next free place
        mutating func allocPage(_ p: Int, preferred: UInt64) -> UInt64 {
            var m = bitmap(p)
            let off = m.allocate(L.ppc, preferred: Int(preferred))
            bitmaps[p] = m
            return UInt64(p) * L.cpc + UInt64(off)
        }

        mutating func put(_ lcn: UInt64, _ data: [UInt8]) { writes[lcn * UInt64(cb)] = data }

        // MARK: Pages

        /// A table page: header, then descriptor (root) or the 8-byte non-root stub, then the node
        func makePage(table: FormatExReFSData.Table, lcns: [UInt64], descriptor: [UInt8]?, node: [UInt8]) -> [UInt8] {
            var d = [UInt8](repeating: 0, count: pageBytes)
            d.replaceSubrange(0..<4, with: Array("MSB+".utf8))
            ReFS.put32(&d, 4, 2); ReFS.put32(&d, 0xC, volSig)
            ReFS.put64(&d, 0x10, table.clock); ReFS.put64(&d, 0x18, table.clock2)
            for (i, l) in lcns.enumerated() { ReFS.put64(&d, 0x20 + 8 * i, l) }
            ReFS.put64(&d, 0x48, table.id)
            var at = 0x50
            if let desc = descriptor {
                d.replaceSubrange(at..<(at + desc.count), with: desc); at += desc.count
            } else {
                ReFS.put32(&d, at, 8); at += 8
            }
            d.replaceSubrange(at..<pageBytes, with: node)
            return d
        }

        /// Writes a table: rows into leaves (full, in key order), an index root above them if they do not fit the root.
        /// `place(i)` gives the i-th page's first cluster; `physical` tables name their pages by physical clusters.
        mutating func writeTable(_ name: String, rows: [ReFS.Row], descriptor patch: (inout [UInt8], _ pagesBelow: Int) -> Void = { _, _ in },
                                 physical: Bool = false, place: (inout Builder, Int) -> UInt64) -> ReFS.PageRef {
            let t = tables[name]!
            var desc = bytes(t.descriptor)
            desc += [UInt8](repeating: 0, count: Int(ReFS.get32(desc, 0)) - desc.count)
            // Node flags: 1 index, 2 root, 4 allocator (8, key deltas, where the keys allow)
            let alloc = t.allocator, kind: UInt8 = alloc ? 4 : 0
            let rootSpace = pageBytes - 0x50 - desc.count, leafSpace = pageBytes - 0x58
            func fits(_ rs: ArraySlice<ReFS.Row>, _ space: Int) -> Bool { rs.reduce(0x28) { $0 + $1.size + 4 } <= space }
            func flags(_ base: UInt8, _ rs: [ReFS.Row]) -> (UInt8, UInt64) {
                guard alloc else { return (base, 0) }
                let keys = rs.compactMap { $0.key.count >= 8 ? ReFS.get64($0.key, 0) : nil }
                let lo = keys.min().map { $0 == 0 ? 0 : $0 - 1 } ?? 0
                return keys.allSatisfy({ $0 - lo < 0xFFFF }) ? (base | 8, lo) : (base, lo)
            }
            func ref(_ lcns: [UInt64], _ data: [UInt8]) -> ReFS.PageRef {
                ReFS.PageRef(lcns: lcns + [UInt64](repeating: 0, count: 4 - lcns.count), kind: 2, checksum: ReFS.crc64(data))
            }
            func names(_ first: UInt64) -> [UInt64] { (0..<UInt64(L.ppc)).map { physical ? first + $0 : L.vlcn(first) + $0 } }
            if fits(rows[...], rootSpace) {
                let lcn = place(&self, 0)
                let (fl, base) = flags(kind | 2, rows)
                ReFS.put64(&desc, 0x20, UInt64(rows.count)); patch(&desc, 0)
                let node = ReFS.encodeNode(rows: rows, level: 0, flags: fl, space: rootSpace, base: base, deltas: fl & 8 != 0)
                let data = makePage(table: t, lcns: names(lcn), descriptor: desc, node: node)
                for i in 0..<L.ppc { put(lcn + UInt64(i), Array(data[(i * cb)..<((i + 1) * cb)])) }
                return ref(names(lcn), data)
            }
            let leaves = Builder.leaves(rows, space: leafSpace, rootSpace: rootSpace, alloc: alloc, coalesce: name == "medium", unit: L.cpc)
            let rootLcn = place(&self, 0)
            var pageIndex = 0, pagesBelow = 0
            func writeChild(_ rs: [ReFS.Row], level: UInt8, flags f: UInt8) -> ReFS.PageRef {
                pageIndex += 1; pagesBelow += 1
                let lcn = place(&self, pageIndex)
                let (fl, base) = flags(f, level == 0 ? rs : Array(rs.dropLast()))
                let node = ReFS.encodeNode(rows: rs, level: level, flags: fl, space: leafSpace, base: base, deltas: fl & 8 != 0)
                let data = makePage(table: t, lcns: names(lcn), descriptor: nil, node: node)
                for k in 0..<L.ppc { put(lcn + UInt64(k), Array(data[(k * cb)..<((k + 1) * cb)])) }
                return ref(names(lcn), data)
            }
            // Index rows: each child's last key (allocators: its last cluster, 1); a node's last row has flags 2,
            // and on the right edge of the tree an empty key
            func lastKey(_ r: ReFS.Row) -> [UInt8] {
                alloc ? ReFS.le64(ReFS.get64(r.value, 0) + ReFS.get64(r.value, 8) - 1) + ReFS.le64(1) : r.key
            }
            var children: [(key: [UInt8], ref: ReFS.PageRef)] = leaves.map { rs in
                (lastKey(rs.last!), writeChild(rs, level: 0, flags: kind))
            }
            func indexRows(_ cs: ArraySlice<(key: [UInt8], ref: ReFS.PageRef)>, rightEdge: Bool) -> [ReFS.Row] {
                cs.enumerated().map { i, c in
                    let last = i == cs.count - 1
                    return ReFS.Row(key: last && rightEdge ? [] : c.key, value: c.ref.bytes, flags: last ? 2 : 0)
                }
            }
            var level: UInt8 = 1
            while !fits(indexRows(children[...], rightEdge: true)[...], rootSpace) {
                var groups: [ArraySlice<(key: [UInt8], ref: ReFS.PageRef)>] = []
                var from = 0, used = 0x28
                for (i, c) in children.enumerated() {
                    let size = ReFS.Row(key: c.key, value: c.ref.bytes).size + 4
                    if used + size > leafSpace - Builder.indexReserve && i > from { groups.append(children[from..<i]); from = i; used = 0x28 }
                    used += size
                }
                groups.append(children[from...])
                // The last index node takes the rest when it fits a whole node (measured: 2 and 4 TiB containers)
                if groups.count > 2 {
                    let tail = children[groups[groups.count - 2].startIndex...]
                    if tail.reduce(0x28, { $0 + ReFS.Row(key: $1.key, value: $1.ref.bytes).size + 4 }) <= leafSpace {
                        groups.removeLast(2); groups.append(tail)
                    }
                }
                children = groups.enumerated().map { g, cs in
                    (cs.last!.key, writeChild(indexRows(cs, rightEdge: g == groups.count - 1), level: level, flags: kind | 1))
                }
                level += 1
            }
            let index = indexRows(children[...], rightEdge: true)
            let (fl, base) = flags(kind | 3, Array(index.dropLast()))
            ReFS.put64(&desc, 0x18, UInt64(pagesBelow)); ReFS.put64(&desc, 0x20, UInt64(leaves.reduce(0) { $0 + $1.count }))
            patch(&desc, pagesBelow)
            var node = ReFS.encodeNode(rows: index, level: level, flags: fl, space: rootSpace, base: base, deltas: fl & 8 != 0)
            // The root's empty key: entry 0xFFFF with key deltas, else 0 (as Windows writes it)
            let kis = Int(ReFS.get32(node, 0x10)) + 4 * (index.count - 1)
            ReFS.put16(&node, kis + 2, fl & 8 != 0 ? 0xFFFF : 0)
            let data = makePage(table: t, lcns: names(rootLcn), descriptor: desc, node: node)
            for k in 0..<L.ppc { put(rootLcn + UInt64(k), Array(data[(k * cb)..<((k + 1) * cb)])) }
            return ref(names(rootLcn), data)
        }

        /// Where a template table's i-th page goes: its Windows place, else the next free page after the last one
        func templatePlace(_ name: String) -> (inout Builder, Int) -> UInt64 {
            let t = tables[name]!
            return { b, i in
                let (p, base): (Int, UInt64)
                switch t.place {
                case "boot": p = 0; base = 0
                case "first": p = 0; base = 0
                case "formatter": p = b.L.formatter; base = b.L.formatterBase % b.L.cpc
                default: p = b.L.allocators[0]; base = 0
                }
                let pref = base + (i < t.pages.count ? t.pages[i] : t.pages.last! + UInt64(b.L.ppc))
                return b.allocPage(p, preferred: pref)
            }
        }

        // MARK: The volume

        mutating func run() throws -> Volume {
            let cpc = L.cpc, n = L.n, clusters = L.clusters
            let guid = (0..<2).flatMap { _ in ReFS.le64(random()) }
            volSig = (0..<4).reduce(0) { $0 ^ ReFS.get32(guid, 4 * $1) }
            let serial = random()
            let t0 = o.time

            // Fixed places: the boot region, superblock copies, checkpoints, the MLog control pages
            mark(0, k4 ? 0x30 : 0x27)
            mark(clusters - 4, 4)
            mark(L.c1, L.ppc); mark(L.c2, L.ppc)
            mark(L.formatterBase, max(2, L.ppc))

            // Constant tables
            var schema: [ReFS.Row] = FormatExReFSData.schemaRows.map { ReFS.Row(key: bytes($0.key), value: bytes($0.value)) }
            for i in schema.indices { ReFS.put32(&schema[i].value, 0x3C, UInt32(pageBytes)); ReFS.put32(&schema[i].value, 0x40, UInt32(pageBytes / 4)) }
            let refIndex = writeTable("containerIndex", rows: [], place: templatePlace("containerIndex"))
            let refSchema = writeTable("schema", rows: schema, place: templatePlace("schema"))
            let refSchemaCopy = writeTable("schemaCopy", rows: schema, place: templatePlace("schemaCopy"))

            // Upcase table (objects 7 and 8): the 128 KB table in 341-byte rows (16 KB pages) or 5461-byte rows (64 KB pages)
            var up = [UInt8](repeating: 0, count: 131072)
            for c in 0..<65536 { ReFS.put16(&up, 2 * c, UInt16(c)) }
            for (first, count, delta) in FormatExReFSData.upcaseRuns {
                for c in Int(first)..<(Int(first) + Int(count)) { ReFS.put16(&up, 2 * c, UInt16(truncatingIfNeeded: c + Int(delta))) }
            }
            var upRows = [ReFS.Row(key: ReFS.le32(0), value: Array("Upcase Table".utf8)), ReFS.Row(key: ReFS.le32(1), value: ReFS.le32(0x10000))]
            let slice = k4 ? 341 : 5461
            for (i, s) in stride(from: 0, to: up.count, by: slice).enumerated() {
                upRows.append(ReFS.Row(key: ReFS.le32(UInt32(i + 2)), value: Array(up[s..<min(s + slice, up.count)])))
            }
            // Windows interleaves the two copies' pages: object 8's index page comes first
            let ref8 = writeTable("o8", rows: upRows, place: templatePlace("o8"))
            let ref7 = writeTable("o7", rows: upRows, place: templatePlace("o7"))

            // Log information (objects 9 and a): the MLog's region and control pages, physical clusters
            let logStart = UInt64(L.logStart) * cpc, logSize = UInt64(L.logCount) * cpc
            let logInfo = [logStart, logStart + logSize, logSize, L.formatterBase, L.formatterBase + 1, 0].flatMap { ReFS.le64($0) }
            let logRows = [ReFS.Row(key: ReFS.le32(0), value: bytes(FormatExReFSData.logInfoName)), ReFS.Row(key: ReFS.le32(1), value: logInfo)]
            let refA = writeTable("oa", rows: logRows, place: templatePlace("oa"))
            let ref9 = writeTable("o9", rows: logRows, place: templatePlace("o9"))
            let refD = writeTable("od", rows: [], place: templatePlace("od"))

            // Volume information (objects 0x500 and 0x501): label, the info row with the format times
            var info = bytes(FormatExReFSData.volumeInfo)
            let tA = ReFS.get64(info, 0xA0), tB = ReFS.get64(info, 0x90)
            ReFS.put64(&info, 0xA0, t0); ReFS.put64(&info, 0x90, t0 &- (tA &- tB))  // 0x90 is the earlier one
            let label = Array(o.label.utf16).flatMap { ReFS.le16($0) }
            let infoRows = [ReFS.Row(key: ReFS.le64(0x510), value: label), ReFS.Row(key: ReFS.le64(0x520), value: info),
                            ReFS.Row(key: ReFS.le64(0x540), value: bytes(FormatExReFSData.volumeInfo540))]
            func retime(_ v: [UInt8]) -> [UInt8] {
                var v = v
                for i in stride(from: 0, to: v.count - 7, by: 8) where ReFS.get64(v, i) == tA { ReFS.put64(&v, i, t0) }
                return v
            }
            let fsm = FormatExReFSData.metadataDirectoryRow, root = FormatExReFSData.rootDirectoryRow
            let sec = FormatExReFSData.securityRows.map { ReFS.Row(key: bytes($0.key), value: bytes($0.value)) }

            // Tables in the first container, in Windows' places
            let ref30 = writeTable("o30", rows: [], place: templatePlace("o30"))
            let ref500 = writeTable("o500", rows: infoRows, place: templatePlace("o500"))
            let ref501 = writeTable("o501", rows: infoRows, place: templatePlace("o501"))
            let ref520 = writeTable("o520", rows: [ReFS.Row(key: bytes(fsm.key), value: retime(bytes(fsm.value)), flags: fsm.flags)], place: templatePlace("o520"))
            let ref530 = writeTable("o530", rows: sec, place: templatePlace("o530"))
            let ref540 = writeTable("o540", rows: [], place: templatePlace("o540"))
            let ref541 = writeTable("o541", rows: [], place: templatePlace("o541"))
            var rootValue = retime(bytes(root.value))
            if o.notContentIndexed { ReFS.put64(&rootValue, 0x48, 0x2006) }
            let ref600 = writeTable("o600", rows: [ReFS.Row(key: bytes(root.key), value: rootValue, flags: root.flags)], place: templatePlace("o600"))
            let pc = FormatExReFSData.parentChildRow
            let refPC = writeTable("parentChild", rows: [ReFS.Row(key: bytes(pc.key), value: bytes(pc.value))], place: templatePlace("parentChild"))

            let objRefs: [UInt64: ReFS.PageRef] = [7: ref7, 8: ref8, 9: ref9, 0xA: refA, 0xD: refD, 0x30: ref30, 0x500: ref500, 0x501: ref501,
                                                   0x520: ref520, 0x530: ref530, 0x540: ref540, 0x541: ref541, 0x600: ref600]
            let objRows = (k4 ? FormatExReFSData.objectRows4K : FormatExReFSData.objectRows64K).map { r in
                ReFS.Row(key: ReFS.le64(0) + ReFS.le64(r.id), value: bytes(r.head) + objRefs[r.id]!.bytes + bytes(r.tail))
            }
            let refObjCopy = writeTable("objectsCopy", rows: objRows, place: templatePlace("objectsCopy"))
            let refObj = writeTable("objects", rows: objRows, place: templatePlace("objects"))

            // Container table (and its copy): physical, in the boot region, leaves in the small allocator's container
            let ctRow = bytes(k4 ? FormatExReFSData.containerRow4K : FormatExReFSData.containerRow64K)
            let ctRows: [ReFS.Row] = (0..<n).map { p in L.ids[p] }.enumerated().sorted { $0.element < $1.element }.map { p, id in
                var v = ctRow
                ReFS.put64(&v, 0, id); ReFS.put32(&v, 0x14, L.cls[p]!.rawValue); ReFS.put64(&v, v.count - 16, UInt64(p) * cpc)
                return ReFS.Row(key: Array(v[0..<16]), value: v, keyInValue: true)
            }
            let smallP = L.small[0]
            // Windows alternates the two tables' pages there
            var ctLcns: [[UInt64]] = [[k4 ? 0x28 : 0x25], [k4 ? 0x2C : 0x26]]
            for _ in 1..<pagesNeeded("containers", ctRows) { for t in 0..<2 { ctLcns[t].append(allocPage(smallP, preferred: 0)) } }
            let ctPlace: (Int) -> (inout Builder, Int) -> UInt64 = { t in { _, i in ctLcns[t][i] } }
            let maxId = UInt64(n + 1)
            let refCT = writeTable("containers", rows: ctRows, descriptor: { d, _ in ReFS.put64(&d, 0x28, maxId) },
                                   physical: true, place: ctPlace(0))
            let refCTCopy = writeTable("containersCopy", rows: ctRows, descriptor: { d, _ in ReFS.put64(&d, 0x28, maxId) },
                                       physical: true, place: ctPlace(1))
            let refRC = writeTable("refcount", rows: [], place: templatePlace("refcount"))
            var integ = bytes(FormatExReFSData.integrityRow.value)
            ReFS.put64(&integ, 8, clusters); ReFS.put16(&integ, 0x10, UInt16(min(clusters, 0xFFFF)))
            let refInteg = writeTable("integrity", rows: [ReFS.Row(key: Array(integ[0..<16]), value: integ)], place: templatePlace("integrity"))

            // Allocators. Their own pages go into the first allocator container: lay them out before taking the
            // bitmaps, with rows of the final size (the bitmaps change, not the row count)
            let mediumPage0 = templatePlace("medium"), contPlace = templatePlace("containerAlloc")
            var mediumLcns: [UInt64] = [], contLcns: [UInt64] = []
            let medPreview = mediumRows()
            let contPreview = contAllocRows(medUsed0: 0)
            // Reserve the allocator pages first (the counts depend only on the row sizes)
            let medPages = pagesNeeded("medium", medPreview), contPages = pagesNeeded("containerAlloc", contPreview)
            for i in 0..<medPages { mediumLcns.append(mediumPage0(&self, i)) }
            for i in 0..<contPages { contLcns.append(contPlace(&self, i)) }
            // The small allocator's root is in the boot region, further pages (large volumes) in its own container
            let smallPages = pagesNeeded("small", self.smallRows())
            var smallLcns: [UInt64] = [0x24]
            for _ in 1..<max(1, smallPages) { smallLcns.append(allocPage(smallP, preferred: 0)) }
            let smallRows = self.smallRows()
            let medRows = mediumRows()
            let medUsed0 = Int(cpc) - Int(ReFS.get16(medRows[0].value, 0x10))
            let contRows = contAllocRows(medUsed0: medUsed0)
            var mFree: UInt64 = 0
            for r in medRows {
                let f = UInt64(ReFS.get16(r.value, 0x10))
                mFree += ReFS.get16(r.value, 0x12) == 2 ? (f == 0 ? 0 : ReFS.get64(r.value, 8)) : f
            }
            var cFree: UInt64 = 0
            for r in contRows { cFree += UInt64(ReFS.get16(r.value, 0x10)) }
            var sFree: UInt64 = 0, sTotal: UInt64 = 0
            for r in smallRows { sFree += UInt64(ReFS.get16(r.value, 0x10)); sTotal += ReFS.get64(r.value, 8) }
            let refSmall = writeTable("small", rows: smallRows, descriptor: { d, _ in ReFS.put64(&d, 0x30, sTotal); ReFS.put64(&d, 0x38, sFree) },
                                      physical: true, place: { _, i in smallLcns[i] })
            let contTotal = UInt64(L.allocators.count) * cpc, lay = L, k4 = self.k4
            let refCont = writeTable("containerAlloc", rows: contRows, descriptor: { d, _ in
                ReFS.put64(&d, 0x30, contTotal); ReFS.put64(&d, 0x38, cFree)
            }, place: { _, i in contLcns[i] })
            let refMed = writeTable("medium", rows: medRows, descriptor: { d, _ in Builder.mediumDescriptor(&d, lay, k4: k4, free: mFree) },
                                    place: { _, i in mediumLcns[i] })
            precondition(mediumRows().map { $0.value } == medRows.map { $0.value }, "ReFS: allocator pages moved")

            // Checkpoints, superblock and copies, boot sectors, MLog control pages
            let roots = [refObj, refMed, refCont, refSchema, refPC, refObjCopy, refRC, refCT, refCTCopy, refSchemaCopy, refIndex, refInteg, refSmall]
            for (lcn, clock, counter) in [(L.c1, UInt64(0x20), UInt64(0x1D)), (L.c2, 0x21, 0x1E)] {
                var c = [UInt8](repeating: 0, count: cb)
                c.replaceSubrange(0..<4, with: Array("CHKP".utf8))
                ReFS.put32(&c, 4, 2); ReFS.put32(&c, 0xC, volSig); ReFS.put64(&c, 0x10, clock); ReFS.put64(&c, 0x20, lcn)
                for at in [0x50, 0x54] { ReFS.put16(&c, at, 3); ReFS.put16(&c, at + 2, 14) }
                ReFS.put32(&c, 0x58, 0xE0); ReFS.put32(&c, 0x5C, 0x30); ReFS.put64(&c, 0x60, clock); ReFS.put64(&c, 0x68, counter)
                ReFS.put32(&c, 0x70, lsn); ReFS.put32(&c, 0x74, 1); ReFS.put32(&c, 0x78, 0x682); ReFS.put32(&c, 0x88, 0x380)
                ReFS.put32(&c, 0x8C, 0x20); ReFS.put32(&c, 0x90, 13); ReFS.put32(&c, 0x94, 0xA8); ReFS.put32(&c, 0x98, 0x38)
                for (i, r) in roots.enumerated() {
                    ReFS.put32(&c, 0xA8 + 4 * i, UInt32(0x110 + 0x30 * i))
                    c.replaceSubrange((0x110 + 0x30 * i)..<(0x140 + 0x30 * i), with: r.bytes)
                }
                ReFS.sealSelfReference(&c, refOffset: 0xE0, lcn: lcn, clusterBytes: cb)
                put(lcn, c)
            }
            for lcn in [UInt64(0x1E), clusters - 3, clusters - 2] {
                var s = [UInt8](repeating: 0, count: cb)
                s.replaceSubrange(0..<4, with: Array("SUPB".utf8))
                ReFS.put32(&s, 4, 2); ReFS.put32(&s, 0xC, volSig); ReFS.put64(&s, 0x20, lcn)
                s.replaceSubrange(0x50..<0x60, with: guid)
                ReFS.put64(&s, 0x68, 1); ReFS.put32(&s, 0x70, 0xC0); ReFS.put32(&s, 0x74, 2); ReFS.put32(&s, 0x78, 0xD0); ReFS.put32(&s, 0x7C, 0x30)
                ReFS.put64(&s, 0xC0, L.c1); ReFS.put64(&s, 0xC8, L.c2)
                ReFS.sealSelfReference(&s, refOffset: 0xD0, lcn: lcn, clusterBytes: cb)
                put(lcn, s)
            }
            let volumeBytes = UInt64(n) * ReFS.containerBytes
            var boot = [UInt8](repeating: 0, count: o.sectorBytes)
            boot.replaceSubrange(3..<11, with: Array("ReFS".utf8) + [0, 0, 0, 0])
            boot.replaceSubrange(0x10..<0x14, with: Array("FSRS".utf8))
            ReFS.put16(&boot, 0x14, 0x200)
            ReFS.put64(&boot, 0x18, volumeBytes / UInt64(o.sectorBytes)); ReFS.put32(&boot, 0x20, UInt32(o.sectorBytes))
            ReFS.put32(&boot, 0x24, UInt32(cb / o.sectorBytes))
            boot[0x28] = ReFS.versionMajor; boot[0x29] = ReFS.versionMinor; boot[0x2A] = 2
            ReFS.put32(&boot, 0x2C, 0x66); ReFS.put64(&boot, 0x38, serial); ReFS.put64(&boot, 0x40, ReFS.containerBytes)
            boot.replaceSubrange(0x48..<0x58, with: (0..<2).flatMap { _ in ReFS.le64(random()) })
            ReFS.put16(&boot, 0x16, ReFS.bootChecksum(Array(boot[0..<512])))
            writes[0] = boot + [UInt8](repeating: 0, count: cb - boot.count)
            writes[volumeBytes - UInt64(o.sectorBytes)] = boot

            var ctl = bytes(k4 ? FormatExReFSData.mlogControl4K : FormatExReFSData.mlogControl64K)
            ctl += [UInt8](repeating: 0, count: 4096 - ctl.count)
            let logGuid = (0..<2).flatMap { _ in ReFS.le64(random()) }
            ReFS.put32(&ctl, 4, volSig)
            ctl.replaceSubrange(0x10..<0x20, with: logGuid); ctl.replaceSubrange(0xD8..<0xE8, with: logGuid)
            // The log region in 4 KB log pages (64 KB clusters hold 16)
            let unit = UInt64(cb / 4096)
            ReFS.put64(&ctl, 0xB8, logStart * unit); ReFS.put64(&ctl, 0xC0, (logStart + logSize) * unit)
            for at in [0xC8, 0xD0] { ReFS.put32(&ctl, at, lsn); ReFS.put32(&ctl, at + 4, 1) }
            for (i, (copy, tail)) in [(UInt64(0x13), UInt32(0x20)), (0x12, 0x1F)].enumerated() {
                var c = ctl
                ReFS.put64(&c, 0xB0, copy); ReFS.put32(&c, 0xF4, tail)
                ReFS.put32(&c, 0x80, 0); ReFS.put32(&c, 0x80, ReFS.mlogChecksum(c))
                put(L.formatterBase + UInt64(i), c + [UInt8](repeating: 0, count: cb - 4096))
            }
            // Clear the start of the log region: there is no record to replay, and none may look like one
            for k in 0..<(k4 ? 16 : 1) { put(logStart + UInt64(k), [UInt8](repeating: 0, count: cb)) }

            let out = writes.keys.sorted().map { (offset: $0, bytes: writes[$0]!) }
            return Volume(writes: out, serial: serial, clusters: clusters, freeClusters: mFree)
        }

        func pagesNeeded(_ name: String, _ rows: [ReFS.Row]) -> Int {
            let t = tables[name]!
            let descBytes = Int(ReFS.get32(bytes(t.descriptor), 0))
            let rootSpace = pageBytes - 0x50 - descBytes, leafSpace = pageBytes - 0x58
            if rows.reduce(0x28, { $0 + $1.size + 4 }) <= rootSpace { return 1 }
            // Allocator index rows: a 16-byte key and a page reference
            let indexRow = ReFS.Row(key: [UInt8](repeating: 0, count: 16), value: [UInt8](repeating: 0, count: ReFS.pageRefBytes)).size + 4
            var count = Builder.leaves(rows, space: leafSpace, rootSpace: rootSpace, alloc: t.allocator, coalesce: name == "medium",
                                       unit: L.cpc).count, pages = count
            while 0x28 + count * indexRow > rootSpace {
                let perNode = (leafSpace - 384 - 0x28) / indexRow
                count = (count + perNode - 1) / perNode; pages += count
            }
            return pages + 1
        }

        /// Bytes an index node keeps free (Windows fills 16 KB container index nodes to 184 rows)
        static let indexReserve = 768

        /// Rows into leaves the way Windows' format leaves them: filled in key order, each with at least 384 bytes
        /// (a 64th of a 64 KB page) free (Windows' upcase and container leaves). Allocator tables: see
        /// `allocatorLeaves`.
        static func leaves(_ rows: [ReFS.Row], space: Int, rootSpace: Int, alloc: Bool, coalesce: Bool = false,
                           unit: UInt64 = 0) -> [[ReFS.Row]] {
            if alloc { return allocatorLeaves(rows, space: space, rootSpace: rootSpace, coalesce: coalesce, unit: unit) }
            var out: [[ReFS.Row]] = [[]]
            var used = 0x28
            for r in rows {
                if used + r.size + 4 > space - max(384, space / 64) && !out[out.count - 1].isEmpty { out.append([]); used = 0x28 }
                out[out.count - 1].append(r); used += r.size + 4
            }
            return out
        }

        private final class AllocLeaf {
            var rows: [ReFS.Row]
            var marked = false, queued = false
            init(_ rows: [ReFS.Row]) { self.rows = rows }
        }

        /// An allocator table as Windows' format leaves it (the B+ tree code of the user-mode ReFS that formats).
        /// The format writes an allocator in one flush of its in-memory ranges: a row each, in key order.
        /// - The root takes rows until one does not fit; then they all move into a new leaf below it.
        /// - A full leaf splits at half: its rows are counted in order (4 bytes of index each, the new row in its
        ///   place) until they reach half of the node's space for rows and index and would free room for the new
        ///   row; the old page keeps the rows before the last one counted (that one too if it was the one that
        ///   freed the room), and a new page on its right takes the rest.
        /// The medium allocator (`coalesce`) then tidies its leaves:
        /// - a row wholly used or wholly free (not a band row) queues the leaf it lands in (never the root) to be
        ///   coalesced; after each row, the pages it created (newest first) are queued when over 24 % of them is
        ///   free; the queue is worked newest first;
        /// - coalescing: in key order, a run of adjacent rows in the same state becomes one uniform row (a free run
        ///   only up to one container, unless a bitmap row is in it); a lone row stays, and the row after it does not
        ///   start a run;
        /// - merging: a queued leaf over 24 % free takes its left neighbour's rows when both fill at most 85 % of a
        ///   node, else its right neighbour's on the same terms.
        /// From 256 rows (4 KB volumes from about 2.8 TiB) Windows flushes on two threads at once, whose rows
        /// interleave differently from one format to the next; this is the order of one thread.
        static func allocatorLeaves(_ rows: [ReFS.Row], space: Int, rootSpace: Int, coalesce: Bool, unit: UInt64) -> [[ReFS.Row]] {
            let cap = space - 0x28
            func used(_ rs: [ReFS.Row]) -> Int { rs.reduce(0) { $0 + $1.size + 4 } }
            func free(_ l: AllocLeaf) -> Int { cap - used(l.rows) }
            var root: [ReFS.Row] = [], leaves: [AllocLeaf] = [], queue: [AllocLeaf] = []
            func enqueue(_ l: AllocLeaf, mark: Bool) {
                if mark { l.marked = true }
                if !l.queued { l.queued = true; queue.insert(l, at: 0) }
            }
            for r in rows {
                var created: [AllocLeaf] = []
                if leaves.isEmpty {
                    if 0x28 + used(root) + r.size + 4 <= rootSpace { root.append(r); continue }
                    leaves = [AllocLeaf(root)]; root = []; created.append(leaves[0])
                }
                // In key order every row goes to the end of the last leaf
                var t = leaves.count - 1
                while r.size + 4 > free(leaves[t]) {
                    let l = leaves[t].rows, count = l.count, p = count, add = r.size + 4
                    let target = (space - 4 * count - 0x28) * 50 / 100
                    var acc = 0, i = 0, enough = 0
                    while (acc < target && i <= count) || enough == 0 {
                        if i > count { break }
                        acc += i == p ? add : l[i < p ? i : i - 1].size + 4
                        i += 1
                        if enough == 0 && add - free(leaves[t]) + 0x10 <= acc { enough = i }
                    }
                    let s = enough - 1 < i - 1 ? i - 2 : i - 1
                    let cut = s + 1 <= p ? s + 1 : s
                    let right = AllocLeaf(Array(l[cut...]))
                    leaves[t].rows = Array(l[..<cut])
                    leaves.insert(right, at: t + 1); created.append(right)
                    if p > s { t += 1 }
                }
                leaves[t].rows.append(r)
                guard coalesce else { continue }
                if Builder.runState(r) != nil { enqueue(leaves[t], mark: true) }
                for l in created.reversed() where free(l) * 100 / cap > 24 { enqueue(l, mark: false) }
            }
            guard !leaves.isEmpty else { return [root] }
            for l in queue where l.marked { l.rows = Builder.coalesced(l.rows, unit: unit) }
            let limit = cap * 85 / 100
            for l in queue {
                guard let i = leaves.firstIndex(where: { $0 === l }), free(l) * 100 / cap > 24 else { continue }
                if i > 0, used(leaves[i - 1].rows) + used(l.rows) <= limit {
                    l.rows = leaves[i - 1].rows + l.rows; leaves.remove(at: i - 1)
                } else if i + 1 < leaves.count, used(l.rows) + used(leaves[i + 1].rows) <= limit {
                    l.rows += leaves[i + 1].rows; leaves.remove(at: i + 1)
                }
            }
            return leaves.map { $0.rows }
        }

        /// An allocator row that may join a run: not a band row, wholly free or wholly used (free and, in the
        /// medium allocator, allocated counts both 0 or the row's count)
        static func runState(_ r: ReFS.Row) -> (start: UInt64, count: UInt64, free: Bool, allocated: Bool, x15: UInt8, bitmap: Bool)? {
            let v = r.value
            guard v.count >= 0x18 else { return nil }
            let kind = ReFS.get16(v, 0x12)
            guard kind & 0xC == 0 else { return nil }
            let start = ReFS.get64(v, 0), count = ReFS.get64(v, 8), f = ReFS.get16(v, 0x10), x = ReFS.get16(v, 0x16)
            let free: UInt64 = kind & 2 != 0 && f != 0 ? count : UInt64(f)
            let allocated: UInt64 = x == 0xFFFF ? count : UInt64(x)
            guard free == 0 || free == count, v[0x15] == 1 || allocated == 0 || allocated == count else { return nil }
            return (start, count, free != 0, allocated != 0, v[0x15], kind & 1 != 0)
        }

        /// A leaf's rows after Windows coalesces them (see `allocatorLeaves`)
        static func coalesced(_ rows: [ReFS.Row], unit: UInt64) -> [ReFS.Row] {
            var out = rows
            var acc: (start: UInt64, count: UInt64, free: Bool, allocated: Bool, x15: UInt8)?
            var first = 0, n = 0, bitmaps = 0
            func apply() -> Bool {
                guard let a = acc, n > 1 || bitmaps > 0 else { return false }
                var v = ReFS.le64(a.start) + ReFS.le64(a.count) + ReFS.le16(a.free ? UInt16(min(a.count, 0xFFFF)) : 0)
                v += ReFS.le16(2) + [0, a.x15] + ReFS.le16(a.allocated ? 0xFFFF : 0)
                out.replaceSubrange(first..<(first + n), with: [ReFS.Row(key: Array(v[0..<16]), value: v, keyInValue: true)])
                return true
            }
            var i = 0
            while i < out.count {
                let x = runState(out[i]); i += 1
                guard let a = acc else {
                    if let x { acc = (x.start, x.count, x.free, x.allocated, x.x15); first = i - 1; n = 1; bitmaps = x.bitmap ? 1 : 0 }
                    continue
                }
                if let x, a.start + a.count == x.start, a.x15 == x.x15, x.free == a.free,
                   x.x15 == 1 || x.allocated == a.allocated, !a.free || bitmaps > 0 || (a.count + x.count) / unit <= 1 {
                    acc!.count += x.count; n += 1; bitmaps += x.bitmap ? 1 : 0
                    continue
                }
                // The row that ended a run is looked at again only when the run was replaced
                if apply() { i = first + 1 }
                acc = nil
            }
            _ = apply()
            return out
        }

        /// A bitmap allocator row: first cluster, count, free, kind, flags, x16, bitmap
        func bitmapRow(_ start: UInt64, _ count: UInt64, kind: UInt16, flags: UInt16, bitmap: Bitmap?, x16: UInt16? = nil) -> ReFS.Row {
            let used = bitmap?.used ?? 0
            var v = ReFS.le64(start) + ReFS.le64(count)
            v += ReFS.le16(UInt16(Int(count) - used)) + ReFS.le16(kind) + ReFS.le16(flags) + ReFS.le16(x16 ?? UInt16(used))
            v += bitmap?.bits ?? [UInt8](repeating: 0, count: Int(count / 8))
            return ReFS.Row(key: Array(v[0..<16]), value: v, keyInValue: true)
        }

        func uniformRow(_ start: UInt64, _ count: UInt64, used: Bool) -> ReFS.Row {
            let v = ReFS.le64(start) + ReFS.le64(count) + ReFS.le16(used ? 0 : UInt16(min(count, 0xFFFF))) + ReFS.le16(2)
                + ReFS.le16(0x200) + ReFS.le16(used ? 0xFFFF : 0)
            return ReFS.Row(key: Array(v[0..<16]), value: v, keyInValue: true)
        }

        /// The medium allocator: a bitmap row per metadata container, the two bands' containers, uniform rows for the
        /// rest (the log as one row, free runs merged)
        func mediumRows() -> [ReFS.Row] {
            var rows: [ReFS.Row] = []
            let cpc = L.cpc
            var p = 0
            while p < L.n {
                let start = UInt64(p) * cpc
                switch L.cls[p]! {
                case .metadata: rows.append(bitmapRow(start, cpc, kind: 1, flags: 0x218, bitmap: bitmaps[p] ?? Bitmap(cpc)))
                case .medium5: rows.append(bitmapRow(start, cpc, kind: 5, flags: 0x218, bitmap: Bitmap(cpc)))
                case .medium9: rows.append(bitmapRow(start, cpc, kind: 9, flags: 0x218, bitmap: Bitmap(cpc)))
                case .allocator: rows.append(uniformRow(start, cpc, used: true))
                case .log:
                    if p == L.logStart {
                        // At 4 KB, with the band before the log, the allocators' containers after it share its row
                        // (measured: 2.5 to 5 GiB and 32 GiB; not with the band after them, nor at 64 KB, 32 GiB)
                        var e = p + L.logCount
                        while k4 && L.band5 < L.logStart && e < L.n && L.cls[e] == .allocator { e += 1 }
                        rows.append(uniformRow(start, UInt64(e - p) * cpc, used: true)); p = e; continue
                    }
                    rows.append(uniformRow(start, cpc, used: true))
                case .free:
                    var e = p
                    while e < L.n && L.cls[e] == .free { e += 1 }
                    rows.append(uniformRow(start, UInt64(e - p) * cpc, used: false))
                    p = e; continue
                }
                p += 1
            }
            return rows
        }

        func contAllocRows(medUsed0: Int) -> [ReFS.Row] {
            L.allocators.enumerated().map { i, p in
                bitmapRow(UInt64(p) * L.cpc, L.cpc, kind: 1, flags: 0x118, bitmap: bitmaps[p] ?? Bitmap(L.cpc), x16: i == 0 ? UInt16(medUsed0) : 0)
            }
        }

        func smallRows() -> [ReFS.Row] {
            let f = k4 ? FormatExReFSData.smallFirstRow4K : FormatExReFSData.smallFirstRow64K
            return [ReFS.Row(key: bytes(f.key), value: bytes(f.value), keyInValue: true)] + L.small.map { p in
                var b = bitmapRow(UInt64(p) * L.cpc, L.cpc, kind: 1, flags: 0x118, bitmap: bitmaps[p] ?? Bitmap(L.cpc))
                ReFS.put16(&b.value, 0x16, 0)
                return b
            }
        }

        /// Totals and the allocation bands (measured: see the type's comment)
        static func mediumDescriptor(_ d: inout [UInt8], _ L: Layout, k4: Bool, free: UInt64) {
            let cpc = L.cpc, clusters = L.clusters, n = UInt64(L.n), cb = Int(ReFS.containerBytes / cpc)
            ReFS.put64(&d, 0x28, 2); ReFS.put64(&d, 0x30, clusters); ReFS.put64(&d, 0x38, free); ReFS.put64(&d, 0x48, clusters - free)
            // 0x50: 256 MiB, or 4 in 1000 of the volume's 4 KB blocks (counted per thousand), in clusters
            let blocks = clusters * UInt64(cb) / 4096
            ReFS.put64(&d, 0x50, max((256 << 20) / UInt64(cb), blocks / 1000 * 4 / (UInt64(cb) / 4096)))
            ReFS.put64(&d, 0x58, (16 << 20) / UInt64(cb))
            for at in stride(from: 0x60, to: 0xA8, by: 4) { ReFS.put32(&d, at, 0) }
            if !L.large {
                let start = 2 * cpc
                ReFS.put64(&d, 0x68, start); ReFS.put64(&d, 0x70, start << 16 | 0x11); ReFS.put64(&d, 0x78, (n - 2) * cpc << 16)
                ReFS.put32(&d, 0x80, 0x0111_0000)
            } else {
                let b = UInt64(L.band5), x = (n * (k4 ? 7 : 5) + (k4 ? 99 : 199)) / (k4 ? 100 : 200), c = b + x
                ReFS.put64(&d, 0x68, b * cpc); ReFS.put64(&d, 0x70, b * cpc << 16 | 0x11); ReFS.put64(&d, 0x78, x * cpc << 16)
                ReFS.put32(&d, 0x80, 0x0111_0000); ReFS.put64(&d, 0x84, c * cpc); ReFS.put64(&d, 0x8C, (n - c) * cpc)
                ReFS.put64(&d, 0x94, c * cpc << 16 | 0x12); ReFS.put64(&d, 0x9C, (n - c) * cpc << 16); ReFS.put32(&d, 0xA4, 0x0211_0000)
            }
        }
    }
}

private func hexValue(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x57 }
private extension UInt8 { func isWhitespace() -> Bool { self == 0x20 || self == 0x0A } }
