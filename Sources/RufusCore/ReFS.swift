import Foundation

/// ReFS 3.14 on-disk primitives, shared by FormatExReFS (the volume Windows' FormatEx("ReFS") leaves) and ReFSVolume
/// (the reader the tests and the debug dump use). Everything is little-endian. A metadata page is 16 KB on 4 KB
/// clusters (four clusters, each named on its own) and one cluster on 64 KB clusters; it starts with a 0x50-byte
/// header ("MSB+"), then a table's descriptor (root pages) or the u32 8, then a B+-tree node.
public enum ReFS {
    public static let containerBytes: UInt64 = 64 << 20
    public static let versionMajor: UInt8 = 3
    public static let versionMinor: UInt8 = 14
    /// Page reference: four cluster numbers, then the checksum descriptor (kind 2 = CRC-64, at 0x28)
    public static let pageRefBytes = 0x30

    // MARK: - Checksums

    static let crc64Table: [UInt64] = (0..<256).map { i -> UInt64 in
        var c = UInt64(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x9A6C_9329_AC4B_C9B5 : c >> 1 }
        return c
    }
    static let crc32cTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F6_3B78 : c >> 1 }
        return c
    }

    /// CRC-64/NVME (reflected 0x9A6C9329AC4BC9B5, all-ones init and final XOR): the metadata pages' checksum.
    public static func crc64<C: Collection>(_ b: C) -> UInt64 where C.Element == UInt8 {
        var c = ~UInt64(0)
        crc64Table.withUnsafeBufferPointer { t in
            for x in b { c = t[Int(UInt8(truncatingIfNeeded: c) ^ x)] ^ (c >> 8) }
        }
        return ~c
    }

    /// CRC-32C: the superblock's own reference on 4 KB clusters.
    public static func crc32c<C: Collection>(_ b: C) -> UInt32 where C.Element == UInt8 {
        var c = ~UInt32(0)
        crc32cTable.withUnsafeBufferPointer { t in
            for x in b { c = t[Int(UInt8(truncatingIfNeeded: c) ^ x)] ^ (c >> 8) }
        }
        return ~c
    }

    /// The boot sector's u16 at 0x16: c = ror16(c, 1) + byte over the sector, the field itself left out.
    public static func bootChecksum(_ s: [UInt8]) -> UInt16 {
        var c: UInt16 = 0
        for i in 0..<512 where i != 0x16 && i != 0x17 { c = (c >> 1 | c << 15) &+ UInt16(s[i]) }
        return c
    }

    /// An MLog page's u32 at 0x80: the XOR of the page's 32-bit words, the field itself zero.
    public static func mlogChecksum(_ p: [UInt8]) -> UInt32 {
        var x: UInt32 = 0
        var i = 0
        while i + 4 <= p.count {
            if i != 0x80 { x ^= get32(p, i) }
            i += 4
        }
        return x
    }

    // MARK: - Bytes

    @inline(__always) public static func get16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    @inline(__always) public static func get32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    @inline(__always) public static func get64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(get32(b, o)) | UInt64(get32(b, o + 4)) << 32 }
    @inline(__always) static func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    @inline(__always) static func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        for i in 0..<4 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
    }
    @inline(__always) static func put64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) {
        for i in 0..<8 { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
    }
    static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
    static func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
    static func align8(_ n: Int) -> Int { (n + 7) & ~7 }

    // MARK: - Page references

    /// A page's clusters (four on 4 KB clusters, one on 64 KB) and its checksum: CRC-64 (kind 2) for B+-tree pages,
    /// CRC-32C (kind 1) for the superblock's and the checkpoint's references to themselves on 4 KB clusters.
    public struct PageRef: Equatable, Sendable {
        public var lcns: [UInt64]
        public var kind: UInt8
        public var checksum: UInt64

        public init(lcns: [UInt64], kind: UInt8 = 2, checksum: UInt64) { self.lcns = lcns; self.kind = kind; self.checksum = checksum }

        public init?(_ b: [UInt8], at o: Int) {
            guard o >= 0, o + ReFS.pageRefBytes <= b.count, b[o + 0x23] == 8 else { return nil }
            kind = b[o + 0x22]
            let len = ReFS.get16(b, o + 0x24)
            switch (kind, len) {
            case (1, 4): checksum = UInt64(ReFS.get32(b, o + 0x28))
            case (2, 8): checksum = ReFS.get64(b, o + 0x28)
            default: return nil
            }
            lcns = (0..<4).map { ReFS.get64(b, o + 8 * $0) }
        }

        public var bytes: [UInt8] {
            var b = [UInt8](repeating: 0, count: ReFS.pageRefBytes)
            for (i, l) in lcns.prefix(4).enumerated() { ReFS.put64(&b, 8 * i, l) }
            b[0x22] = kind; b[0x23] = 8
            if kind == 1 {
                ReFS.put16(&b, 0x24, 4); ReFS.put32(&b, 0x28, UInt32(truncatingIfNeeded: checksum))
            } else {
                ReFS.put16(&b, 0x24, 8); ReFS.put64(&b, 0x28, checksum)
            }
            return b
        }

        /// The checksum of `data` of this reference's kind
        public func matches(_ data: [UInt8]) -> Bool {
            kind == 1 ? UInt64(ReFS.crc32c(data)) == checksum : ReFS.crc64(data) == checksum
        }
    }

    /// Stores a page's reference to itself at `refOffset` (superblock 0xD0, checkpoint 0xE0): the checksum covers the
    /// first cluster with the reference zeroed.
    static func sealSelfReference(_ b: inout [UInt8], refOffset: Int, lcn: UInt64, clusterBytes: Int) {
        let kind: UInt8 = clusterBytes == 4096 ? 1 : 2
        b.replaceSubrange(refOffset..<(refOffset + pageRefBytes), with: [UInt8](repeating: 0, count: pageRefBytes))
        let data = Array(b[0..<clusterBytes])
        let sum: UInt64 = kind == 1 ? UInt64(crc32c(data)) : crc64(data)
        let r = PageRef(lcns: [lcn, 0, 0, 0], kind: kind, checksum: sum)
        b.replaceSubrange(refOffset..<(refOffset + pageRefBytes), with: r.bytes)
    }

    // MARK: - B+-tree nodes

    /// A row of a node: u32 size (8-aligned), u16 key offset, u16 key length, u16 flags, u16 value offset, u16 value
    /// length; the key from 0x10, the value 8-aligned after it (or over the key, where the key is the value's start).
    public struct Row: Equatable, Sendable {
        public var key: [UInt8]
        public var value: [UInt8]
        public var flags: UInt16
        /// The key is the first bytes of the value (container table, block reference counts)
        public var keyInValue: Bool

        public init(key: [UInt8], value: [UInt8], flags: UInt16 = 0, keyInValue: Bool = false) {
            self.key = key; self.value = value; self.flags = flags; self.keyInValue = keyInValue
        }

        var size: Int { keyInValue ? ReFS.align8(0x10 + value.count) : ReFS.align8(ReFS.align8(0x10 + key.count) + value.count) }

        func encoded() -> [UInt8] {
            var b = [UInt8](repeating: 0, count: size)
            let vo = keyInValue ? 0x10 : ReFS.align8(0x10 + key.count)
            ReFS.put32(&b, 0, UInt32(size))
            ReFS.put16(&b, 4, 0x10); ReFS.put16(&b, 6, UInt16(key.count)); ReFS.put16(&b, 8, flags)
            ReFS.put16(&b, 10, UInt16(vo)); ReFS.put16(&b, 12, UInt16(value.count))
            if !keyInValue { b.replaceSubrange(0x10..<(0x10 + key.count), with: key) }
            b.replaceSubrange(vo..<(vo + value.count), with: value)
            return b
        }
    }

    /// A parsed node: its header and its rows in key-index order.
    public struct Node: Sendable {
        public var level: UInt8
        public var flags: UInt8
        /// Key deltas (flag 8): the high half of each key index entry is the key's first u64 less `base`
        public var base: UInt64
        public var rows: [Row]
        /// The key index entries' high halves
        public var markers: [UInt16]
        public var freeBytes: UInt32
        public var rowEnd: UInt32
        public var indexEnd: UInt32
    }

    public enum NodeError: Error, CustomStringConvertible {
        case bounds(String)
        public var description: String { switch self { case .bounds(let s): return "bad node: \(s)" } }
    }

    /// Parses the node whose descriptor is at `at` (its first u32 is the offset of the node header), within `end`.
    public static func parseNode(_ b: [UInt8], at: Int, end: Int) throws -> Node {
        guard at >= 0, at + 4 <= end, end <= b.count else { throw NodeError.bounds("descriptor") }
        let h = at + Int(get32(b, at))
        guard h + 0x28 <= end else { throw NodeError.bounds("header") }
        let start = Int(get32(b, h)), rowEnd = get32(b, h + 4), free = get32(b, h + 8)
        let kis = Int(get32(b, h + 0x10)), n = Int(get32(b, h + 0x14)), kie = get32(b, h + 0x20)
        guard start >= 0x28, h + Int(rowEnd) <= end, h + kis + 4 * n <= end, Int(kie) == kis + 4 * n || n == 0 && Int(kie) >= kis else {
            throw NodeError.bounds("header fields")
        }
        var rows: [Row] = [], markers: [UInt16] = []
        for i in 0..<n {
            let e = get32(b, h + kis + 4 * i)
            let r = h + Int(e & 0xFFFF)
            guard r + 0x10 <= h + Int(rowEnd) else { throw NodeError.bounds("row \(i)") }
            let size = Int(get32(b, r)), ko = Int(get16(b, r + 4)), kl = Int(get16(b, r + 6))
            let fl = get16(b, r + 8), vo = Int(get16(b, r + 10)), vl = Int(get16(b, r + 12))
            guard size >= 0x10, r + size <= h + Int(rowEnd), ko + kl <= size, vo + vl <= size else { throw NodeError.bounds("row \(i) fields") }
            rows.append(Row(key: Array(b[(r + ko)..<(r + ko + kl)]), value: Array(b[(r + vo)..<(r + vo + vl)]), flags: fl,
                            keyInValue: ko == vo && kl <= vl && kl > 0))
            markers.append(UInt16(e >> 16))
        }
        return Node(level: b[h + 0x0C], flags: b[h + 0x0D], base: get64(b, h + 0x18), rows: rows, markers: markers,
                    freeBytes: free, rowEnd: rowEnd, indexEnd: kie)
    }

    /// Room for rows and their key index entries in a node of `bytes` (from its header to the end of its space).
    static func nodeCapacity(_ bytes: Int) -> Int { bytes - 0x28 }

    /// A node as Windows lays it out: header, the rows in key order from 0x28, the key index at the end of the space
    /// (`space` bytes from the header). `deltas`: key index high halves as key less `base` (node flag 8). `index`: the
    /// rows the key index lists, in its order, where the row area is not in key order or holds removed rows (flag 4).
    static func encodeNode(rows: [Row], level: UInt8, flags: UInt8, space: Int, base: UInt64 = 0, deltas: Bool = false,
                           index: [Int]? = nil) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: space)
        var o = 0x28
        var entries: [UInt32] = []
        for r in rows {
            let e = r.encoded()
            var marker: UInt32 = 0xFFFF
            if deltas, r.key.count >= 8 { marker = UInt32(truncatingIfNeeded: get64(r.key, 0) &- base) & 0xFFFF }
            if deltas, r.key.isEmpty { marker = 0xFFFF }
            entries.append(UInt32(o) | marker << 16)
            b.replaceSubrange(o..<(o + e.count), with: e)
            o += e.count
        }
        let listed = index ?? Array(rows.indices)
        let kie = space
        let kis = kie - 4 * listed.count
        precondition(kis >= o, "node overflow")
        for (i, r) in listed.enumerated() { put32(&b, kis + 4 * i, entries[r]) }
        // Free bytes: the room between the rows and the key index, and the removed rows
        let removed = rows.filter { $0.flags & 4 != 0 }.reduce(0) { $0 + $1.size }
        put32(&b, 0, 0x28); put32(&b, 4, UInt32(o)); put32(&b, 8, UInt32(kis - o + removed))
        b[0x0C] = level; b[0x0D] = flags
        put32(&b, 0x10, UInt32(kis)); put32(&b, 0x14, UInt32(listed.count)); put64(&b, 0x18, base); put32(&b, 0x20, UInt32(kie))
        return b
    }
}
