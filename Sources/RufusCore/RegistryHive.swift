import Foundation

/// An offline Windows registry hive ("regf") editor: what Rufus gets from RegLoadKey()/RegCreateKeyEx()/
/// RegSetValueEx()/RegUnLoadKey() on Windows (wue.c ApplyWindowsCustomization), and what bcdboot/bcdedit use to
/// write a BCD store. MacRufus deviation: macOS has no registry API, so MacRufus edits the hive file itself.
///
/// Layout (Windows' "regf" format, as documented in msuhanov's "Windows registry file format specification"):
/// a 4096-byte base block, then hive bins ("hbin", multiples of 4096 bytes) holding cells. A cell starts with
/// its size as a signed 32-bit integer (negative = allocated, a multiple of 8, header included). Cell offsets are
/// relative to the first hive bin. Key nodes ("nk") point to a subkey list ("lf"/"lh"/"li", or an "ri" index of
/// such lists), a value list (offsets of "vk" cells), and a security cell ("sk"). Value data up to 4 bytes is
/// stored in the vk cell itself; data over 16344 bytes uses a "db" (big data) cell from hive version 1.4 on.
///
/// Opening checks every cell a reader can reach from the root (keys, subkey lists, value lists, values, value data,
/// security cells): bounds, signatures, nesting and loops, so that a crafted hive throws there instead of trapping
/// later. A dirty hive (sequence numbers differ: its transaction logs hold changes) is refused: RegistryHiveLog
/// replays the logs first, as RegLoadKey() does.
///
/// Writing: new cells go into free cells (first fit, split) or new hive bins at the end; replaced cells are
/// freed and merged with free neighbours. `data()` bumps both sequence numbers (a clean hive whose sequence is
/// newer than any transaction log next to it, as hivex does) and recomputes the base block checksum.
public final class RegistryHive {
    public enum ValueType: UInt32, Sendable {
        case none = 0, sz = 1, expandSz = 2, binary = 3, dword = 4, dwordBigEndian = 5, link = 6, multiSz = 7, qword = 11
    }

    public struct Value: Equatable, Sendable {
        public var name: String
        public var type: UInt32
        public var data: [UInt8]
        /// REG_SZ / REG_EXPAND_SZ / REG_LINK as a string (UTF-16LE, up to the first NUL)
        public var string: String? {
            guard type == ValueType.sz.rawValue || type == ValueType.expandSz.rawValue || type == ValueType.link.rawValue
            else { return nil }
            return RegistryHive.utf16String(data).split(separator: "\0", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        }
        /// REG_MULTI_SZ strings
        public var strings: [String]? {
            guard type == ValueType.multiSz.rawValue else { return nil }
            return RegistryHive.utf16String(data).split(separator: "\0").map(String.init)
        }
        public var dword: UInt32? {
            guard type == ValueType.dword.rawValue, data.count >= 4 else { return nil }
            return UInt32(data[0]) | UInt32(data[1]) << 8 | UInt32(data[2]) << 16 | UInt32(data[3]) << 24
        }
    }

    public struct Error: Swift.Error, CustomStringConvertible, Equatable {
        public let description: String
        init(_ s: String) { description = s }
    }

    /// A key node (the offset of its nk cell)
    public struct Key: Hashable, Sendable { public let offset: UInt32 }

    static let baseBlockSize = 4096
    static let hbinHeaderSize: UInt32 = 0x20
    static let invalidOffset: UInt32 = 0xFFFF_FFFF
    static let bigDataSegment = 16344
    // nk flags
    static let keyHiveEntry: UInt16 = 0x0004, keyNoDelete: UInt16 = 0x0008, keyCompName: UInt16 = 0x0020
    static let valueCompName: UInt16 = 0x0001

    /// The whole hive file. Mutated in place; `data()` finalises the base block.
    private var b: [UInt8]
    /// Start offsets (relative to the first bin) and sizes of the hive bins
    private var bins: [(offset: UInt32, size: UInt32)] = []
    /// While opening: the start of every cell, and the cells already reached (each belongs to one key, list or
    /// value; security cells are shared by keys)
    private var cellStarts = Set<UInt32>()
    private var owned = Set<UInt32>()
    private var securityCells = Set<UInt32>()

    public var minorVersion: UInt32 { u32(at: 0x18) }
    public var root: Key { Key(offset: u32(at: 0x24)) }

    // MARK: Opening / creating

    /// `allowDirty`: the hive is only read (a dirty hive's transaction logs are not replayed)
    public init(data: Data, allowDirty: Bool = false) throws {
        b = [UInt8](data)
        guard b.count >= Self.baseBlockSize + 0x1000, b[0] == 0x72, b[1] == 0x65, b[2] == 0x67, b[3] == 0x66 else {
            throw Error("not a registry hive")
        }
        guard u32(at: 0x14) == 1, (2...6).contains(u32(at: 0x18)) else {
            throw Error("unsupported hive version \(u32(at: 0x14)).\(u32(at: 0x18))")
        }
        guard u32(at: 0x1C) == 0 else { throw Error("not a primary hive file") }
        // RegLoadKey() replays the transaction logs of a dirty hive (RegistryHiveLog.load()); data() marks the hive
        // clean, so opening one here directly would lose the logged changes
        guard allowDirty || u32(at: 4) == u32(at: 8) else { throw Error("dirty hive (pending transaction logs)") }
        let binsSize = u32(at: 0x28)
        guard binsSize % 0x1000 == 0, Self.baseBlockSize + Int(binsSize) <= b.count else { throw Error("bad hive bins size") }
        b.removeSubrange((Self.baseBlockSize + Int(binsSize))...)
        var off: UInt32 = 0
        while off < binsSize {
            let p = Int(off) + Self.baseBlockSize
            guard b[p] == 0x68, b[p + 1] == 0x62, b[p + 2] == 0x69, b[p + 3] == 0x6E else { throw Error("no hbin at 0x\(String(off, radix: 16))") }
            let size = u32(at: p + 8)
            guard size >= 0x1000, size % 0x1000 == 0, size <= binsSize - off else { throw Error("bad hbin size at 0x\(String(off, radix: 16))") }
            // The cells tile the bin (allocate() and free() walk them)
            var c = off + Self.hbinHeaderSize
            while c < off + size {
                let s = Int(cellSize(c).magnitude)
                guard s >= 8, s % 8 == 0, s <= Int(off + size - c) else { throw Error("bad cell at 0x\(String(c, radix: 16))") }
                cellStarts.insert(c)
                c += UInt32(s)
            }
            bins.append((off, size))
            off += size
        }
        guard isNK(root.offset) else { throw Error("bad root key") }
        try validateKey(root.offset, depth: 0)
        cellStarts = []; owned = []; securityCells = []
    }

    // MARK: Validation

    /// Windows' limit on key nesting
    static let maxKeyDepth = 512

    /// The data bytes of the allocated cell at `off` (at least `min` of them), or a throw. Unless `shared` (security
    /// cells), the cell must not be reached twice: a cell used for two things would be freed or rewritten for one
    /// of them under the other, and cells must not overlap.
    private func checkedCell(_ off: UInt32, min: Int, _ what: String, shared: Bool = false) throws -> Range<Int> {
        guard off % 8 == 0, cellStarts.contains(off),
              let bin = bins.first(where: { off >= $0.offset + Self.hbinHeaderSize && off < $0.offset + $0.size }) else {
            throw Error("bad \(what) cell offset 0x\(String(off, radix: 16))")
        }
        if shared ? owned.contains(off) : (securityCells.contains(off) || !owned.insert(off).inserted) {
            throw Error("\(what) cell 0x\(String(off, radix: 16)) is used twice")
        }
        if shared { securityCells.insert(off) }
        let s = cellSize(off)
        let size = Int(s.magnitude)
        guard s < 0, size >= 8, size % 8 == 0, Int(off) + size <= Int(bin.offset + bin.size), size - 4 >= min else {
            throw Error("bad \(what) cell at 0x\(String(off, radix: 16))")
        }
        return cellData(off)..<(Self.baseBlockSize + Int(off) + size)
    }

    private func validateKey(_ off: UInt32, depth: Int) throws {
        guard depth <= Self.maxKeyDepth else { throw Error("keys nested too deep") }
        let r = try checkedCell(off, min: 0x4C, "key")
        let p = r.lowerBound
        guard b[p] == 0x6E, b[p + 1] == 0x6B, 0x4C + Int(u16(at: p + 0x48)) <= r.count else { throw Error("bad key node") }
        let sk = u32(at: p + 0x2C)
        if sk != Self.invalidOffset && sk != 0 { _ = try checkedCell(sk, min: 16, "security", shared: true) }
        let subkeyCount = u32(at: p + 0x14)
        if subkeyCount > 0 {
            try checkList(u32(at: p + 0x1C), indexRoot: true)
            let keys = listEntries(u32(at: p + 0x1C))
            // insertSubkey() stores the count + 1, and expects the list to hold that many keys
            guard keys.count == Int(subkeyCount) else { throw Error("bad subkey count at 0x\(String(off, radix: 16))") }
            for k in keys { try validateKey(k, depth: depth + 1) }
        }
        let count = Int(u32(at: p + 0x24))
        if count > 0 {
            let l = try checkedCell(u32(at: p + 0x28), min: 4 * count, "value list").lowerBound
            for i in 0..<count { try validateValue(u32(at: l + 4 * i)) }
        }
    }

    /// A subkey list listEntries() can read: lf/lh/li, or (at the top only) an ri index of those
    private func checkList(_ off: UInt32, indexRoot: Bool) throws {
        let r = try checkedCell(off, min: 4, "subkey list")
        let p = r.lowerBound
        let n = Int(u16(at: p + 2))
        let entrySize: Int
        switch (b[p], b[p + 1]) {
        case (0x6C, 0x66), (0x6C, 0x68): entrySize = 8                       // lf, lh
        case (0x6C, 0x69): entrySize = 4                                     // li
        case (0x72, 0x69) where indexRoot: entrySize = 4                     // ri
        default: throw Error("bad subkey list at 0x\(String(off, radix: 16))")
        }
        guard 4 + entrySize * n <= r.count else { throw Error("bad subkey list at 0x\(String(off, radix: 16))") }
        // An empty index root: insertSubkey() has no sublist to insert into
        if b[p] == 0x72 {
            guard n > 0 else { throw Error("empty subkey index at 0x\(String(off, radix: 16))") }
            for i in 0..<n { try checkList(u32(at: p + 4 + 4 * i), indexRoot: false) }
        }
    }

    /// The cells readValue() and freeValueData() use
    private func validateValue(_ vk: UInt32) throws {
        let r = try checkedCell(vk, min: 0x14, "value")
        let v = r.lowerBound
        guard b[v] == 0x76, b[v + 1] == 0x6B, 0x14 + Int(u16(at: v + 2)) <= r.count else { throw Error("bad value") }
        let size = u32(at: v + 4), off = u32(at: v + 8)
        guard size & 0x8000_0000 == 0, size > 0, off != Self.invalidOffset else { return }
        let p = try checkedCell(off, min: 0, "value data").lowerBound
        if Int(size) > Self.bigDataSegment && minorVersion >= 4 && b[p] == 0x64 && b[p + 1] == 0x62 {   // "db"
            guard cellSize(off).magnitude >= 12 else { throw Error("bad big data cell at 0x\(String(off, radix: 16))") }
            let sl = try checkedCell(u32(at: p + 4), min: 4 * Int(u16(at: p + 2)), "big data list").lowerBound
            var got = 0
            for i in 0..<bigDataSegments(p, size: size) {
                let n = min(Self.bigDataSegment, Int(size) - got)
                _ = try checkedCell(u32(at: sl + 4 * i), min: n, "big data segment")
                got += n
            }
        }
    }

    /// The segments of a "db" cell that hold data: a list may name more than the size needs, which are not checked
    private func bigDataSegments(_ p: Int, size: UInt32) -> Int {
        min(Int(u16(at: p + 2)), (Int(size) + Self.bigDataSegment - 1) / Self.bigDataSegment)
    }

    /// A new, empty hive with a root key (KEY_HIVE_ENTRY | KEY_NO_DELETE) named `rootName`, as BCD stores have
    /// ("NewStoreRoot"). Version 1.3 uses "lf" subkey lists, like the BCD stores Windows writes.
    public init(rootName: String, minorVersion: UInt32 = 3, fileName: String = "",
                securityDescriptor: [UInt8] = RegistryHive.defaultSecurityDescriptor) {
        b = [UInt8](repeating: 0, count: Self.baseBlockSize)
        put(UInt32(0x6667_6572), at: 0)      // "regf"
        put(UInt32(1), at: 4); put(UInt32(1), at: 8)
        put(UInt32(1), at: 0x14); put(minorVersion, at: 0x18)
        put(UInt32(0), at: 0x1C)             // primary file
        put(UInt32(1), at: 0x20)             // direct memory load
        put(UInt32(1), at: 0x2C)             // clustering factor
        let fn = Array(fileName.utf16.suffix(31))
        for (i, c) in fn.enumerated() { put(c, at: 0x30 + 2 * i) }
        _ = addBin(minimum: 0)
        // Security cell first (a circular list of one), then the root key
        let skLen = 20 + securityDescriptor.count
        let sk = allocate(skLen)
        let s = cellData(sk)
        b[s] = 0x73; b[s + 1] = 0x6B
        put(sk, at: s + 4); put(sk, at: s + 8); put(UInt32(0), at: s + 12)
        put(UInt32(securityDescriptor.count), at: s + 16)
        b.replaceSubrange((s + 20)..<(s + 20 + securityDescriptor.count), with: securityDescriptor)
        let r = makeNK(name: rootName, parent: 0, security: sk)
        put(u16(at: cellData(r) + 2) | Self.keyHiveEntry | Self.keyNoDelete, at: cellData(r) + 2)
        put(r, at: 0x24)
    }

    /// O:BAG:SYD:(A;;KA;;;BA)(A;;KA;;;SY): Administrators and SYSTEM have full control, the DACL of a BCD store's
    /// root key without the machine-specific group SID.
    public static let defaultSecurityDescriptor: [UInt8] = {
        var d: [UInt8] = [1, 0, 0x04, 0x80]                       // revision 1, SE_SELF_RELATIVE | SE_DACL_PRESENT
        let ba: [UInt8] = [1, 2, 0, 0, 0, 0, 0, 5, 0x20, 0, 0, 0, 0x20, 0x02, 0, 0]  // S-1-5-32-544
        let sy: [UInt8] = [1, 1, 0, 0, 0, 0, 0, 5, 0x12, 0, 0, 0]                    // S-1-5-18
        func ace(_ sid: [UInt8]) -> [UInt8] {
            let size = 8 + sid.count
            return [0, 0, UInt8(size), 0] + [0x3F, 0, 0x0F, 0] + sid        // ACCESS_ALLOWED, KEY_ALL_ACCESS
        }
        let acl0 = ace(ba) + ace(sy)
        let acl: [UInt8] = [2, 0, UInt8(8 + acl0.count), 0, 2, 0, 0, 0] + acl0
        let ownerOff = 20, groupOff = ownerOff + ba.count, daclOff = groupOff + sy.count
        func le(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), 0, 0] }
        d += le(ownerOff) + le(groupOff) + le(0) + le(daclOff)
        return d + ba + sy + acl
    }()

    /// The hive file: both sequence numbers bumped (clean, and newer than any transaction log), the
    /// last-written time set and the base block checksum recomputed.
    public func data() -> Data {
        let seq = max(u32(at: 4), u32(at: 8)) &+ 1
        put(seq, at: 4); put(seq, at: 8)
        put(Self.fileTimeNow(), at: 0x0C)
        put(UInt32(b.count - Self.baseBlockSize), at: 0x28)
        put(Self.checksum(b), at: 0x1FC)
        return Data(b)
    }

    /// Base block checksum: XOR of the first 127 dwords, -1 → -2 and 0 → 1.
    public static func checksum(_ b: [UInt8]) -> UInt32 {
        var x: UInt32 = 0
        for i in 0..<127 {
            x ^= UInt32(b[4 * i]) | UInt32(b[4 * i + 1]) << 8 | UInt32(b[4 * i + 2]) << 16 | UInt32(b[4 * i + 3]) << 24
        }
        if x == 0xFFFF_FFFF { return 0xFFFF_FFFE }
        if x == 0 { return 1 }
        return x
    }

    // MARK: Keys

    public func name(of k: Key) -> String {
        let p = cellData(k.offset)
        let n = Int(u16(at: p + 0x48))
        let raw = Array(b[(p + 0x4C)..<(p + 0x4C + n)])
        return u16(at: p + 2) & Self.keyCompName != 0 ? String(decoding: raw.map { UInt16($0) }, as: UTF16.self) : Self.utf16String(raw)
    }

    public func subkeys(of k: Key) -> [Key] {
        let p = cellData(k.offset)
        guard u32(at: p + 0x14) > 0 else { return [] }
        return listEntries(u32(at: p + 0x1C)).map { Key(offset: $0) }
    }

    /// The subkey with this name, compared case-insensitively like Windows.
    public func subkey(_ k: Key, _ name: String) -> Key? {
        let n = Self.upcase(name)
        return subkeys(of: k).first { Self.upcase(self.name(of: $0)) == n }
    }

    /// A key by its path from the root ("Setup\LabConfig"; '\' separated, case-insensitive).
    public func key(_ path: String) -> Key? {
        var k = root
        for c in path.split(separator: "\\") where !c.isEmpty {
            guard let s = subkey(k, String(c)) else { return nil }
            k = s
        }
        return k
    }

    /// RegCreateKeyEx(): opens the subkey if it exists, creates it otherwise. The new key inherits the
    /// parent's security cell.
    @discardableResult
    public func createKey(_ parent: Key, _ name: String) throws -> Key {
        guard !name.isEmpty, name.utf16.count <= 255, !name.contains("\\") else { throw Error("invalid key name '\(name)'") }
        if let k = subkey(parent, name) { return k }
        let pp = cellData(parent.offset)
        let sk = u32(at: pp + 0x2C)
        let k = makeNK(name: name, parent: parent.offset, security: sk)
        try insertSubkey(parent, k, name: name)
        return Key(offset: k)
    }

    /// Creates every missing key of a path from the root.
    @discardableResult
    public func createKey(path: String) throws -> Key {
        var k = root
        for c in path.split(separator: "\\") where !c.isEmpty { k = try createKey(k, String(c)) }
        return k
    }

    // MARK: Values

    public func values(of k: Key) -> [Value] {
        let p = cellData(k.offset)
        let count = Int(u32(at: p + 0x24))
        guard count > 0 else { return [] }
        let l = cellData(u32(at: p + 0x28))
        return (0..<count).map { readValue(u32(at: l + 4 * $0)) }
    }

    public func value(_ k: Key, _ name: String) -> Value? {
        let n = Self.upcase(name)
        return values(of: k).first { Self.upcase($0.name) == n }
    }

    /// RegSetValueEx(): creates the value or replaces its type and data.
    public func setValue(_ k: Key, _ name: String, type: UInt32, data: [UInt8]) throws {
        guard name.utf16.count <= 16383 else { throw Error("value name too long") }
        let p = cellData(k.offset)
        let count = Int(u32(at: p + 0x24))
        var vk: UInt32?
        if count > 0 {
            let l = cellData(u32(at: p + 0x28))
            let n = Self.upcase(name)
            for i in 0..<count where Self.upcase(readValue(u32(at: l + 4 * i)).name) == n { vk = u32(at: l + 4 * i) }
        }
        if let vk {
            freeValueData(vk)
            let (size, off) = try storeData(data)
            let v = cellData(vk)
            put(size, at: v + 4); put(off, at: v + 8); put(type, at: v + 0x0C)
        } else {
            let compressed = name.unicodeScalars.allSatisfy { $0.value < 0x100 }
            let raw: [UInt8] = compressed ? name.unicodeScalars.map { UInt8($0.value) } : Self.utf16Bytes(name)
            let (size, off) = try storeData(data)
            let nv = allocate(0x14 + raw.count)
            let v = cellData(nv)
            b[v] = 0x76; b[v + 1] = 0x6B                                   // "vk"
            put(UInt16(raw.count), at: v + 2)
            put(size, at: v + 4); put(off, at: v + 8); put(type, at: v + 0x0C)
            put(compressed ? Self.valueCompName : 0, at: v + 0x10)
            b.replaceSubrange((v + 0x14)..<(v + 0x14 + raw.count), with: raw)
            // Append to the value list (a new list cell when the old one is too small)
            let p2 = cellData(k.offset)
            let oldList = u32(at: p2 + 0x28)
            var entries: [UInt32] = []
            if count > 0 { let l = cellData(oldList); entries = (0..<count).map { u32(at: l + 4 * $0) } }
            entries.append(nv)
            let list = try writeOffsets(entries, reuse: count > 0 ? oldList : nil)
            let p3 = cellData(k.offset)
            put(UInt32(entries.count), at: p3 + 0x24); put(list, at: p3 + 0x28)
            put(max(u32(at: p3 + 0x3C), UInt32(name.utf16.count * 2)), at: p3 + 0x3C)
        }
        let p4 = cellData(k.offset)
        put(max(u32(at: p4 + 0x40), UInt32(data.count)), at: p4 + 0x40)
        touch(k)
    }

    public func setDWORD(_ k: Key, _ name: String, _ v: UInt32) throws {
        try setValue(k, name, type: ValueType.dword.rawValue, data: Self.le32(v))
    }
    public func setString(_ k: Key, _ name: String, _ s: String, type: ValueType = .sz) throws {
        try setValue(k, name, type: type.rawValue, data: Self.utf16Bytes(s) + [0, 0])
    }
    public func setMultiString(_ k: Key, _ name: String, _ s: [String]) throws {
        try setValue(k, name, type: ValueType.multiSz.rawValue, data: s.flatMap { Self.utf16Bytes($0) + [0, 0] } + [0, 0])
    }
    public func setBinary(_ k: Key, _ name: String, _ d: [UInt8]) throws {
        try setValue(k, name, type: ValueType.binary.rawValue, data: d)
    }

    // MARK: - Cells

    private func cellData(_ off: UInt32) -> Int { Self.baseBlockSize + Int(off) + 4 }
    private func cellSize(_ off: UInt32) -> Int32 { Int32(bitPattern: u32(at: Self.baseBlockSize + Int(off))) }
    private func isNK(_ off: UInt32) -> Bool {
        guard Int(off) + Self.baseBlockSize + 8 < b.count else { return false }
        let p = cellData(off)
        return b[p] == 0x6E && b[p + 1] == 0x6B
    }

    /// A new hive bin at the end, large enough for a cell of `minimum` bytes; returns its offset.
    private func addBin(minimum: Int) -> UInt32 {
        let off = UInt32(b.count - Self.baseBlockSize)
        let size = UInt32((minimum + Int(Self.hbinHeaderSize) + 0xFFF) & ~0xFFF)
        let binSize = max(size, 0x1000)
        var h = [UInt8](repeating: 0, count: Int(binSize))
        h[0] = 0x68; h[1] = 0x62; h[2] = 0x69; h[3] = 0x6E                       // "hbin"
        func p32(_ v: UInt32, _ o: Int) { for i in 0..<4 { h[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
        p32(off, 4); p32(binSize, 8)
        let ft = Self.fileTimeNow()
        for i in 0..<8 { h[0x14 + i] = UInt8(ft >> (8 * UInt64(i)) & 0xFF) }
        p32(binSize - Self.hbinHeaderSize, Int(Self.hbinHeaderSize))             // one free cell
        b += h
        bins.append((off, binSize))
        put(UInt32(b.count - Self.baseBlockSize), at: 0x28)
        return off
    }

    /// Allocates a cell with room for `length` bytes of data (zeroed) and returns its offset.
    private func allocate(_ length: Int) -> UInt32 {
        let need = (length + 4 + 7) & ~7
        for bin in bins {
            var c = bin.offset + Self.hbinHeaderSize
            while c < bin.offset + bin.size {
                let s = cellSize(c)
                let size = Int(s.magnitude)
                guard size >= 8 else { break }
                if s > 0 && size >= need {
                    take(c, size: size, need: need)
                    return c
                }
                c += UInt32(size)
            }
        }
        let bin = addBin(minimum: need)
        let c = bin + Self.hbinHeaderSize
        take(c, size: Int(cellSize(c)), need: need)
        return c
    }

    private func take(_ c: UInt32, size: Int, need: Int) {
        var use = need
        if size - need >= 8 {
            put(UInt32(size - need), at: Self.baseBlockSize + Int(c) + need)          // the rest stays free
        } else {
            use = size
        }
        put(UInt32(bitPattern: -Int32(use)), at: Self.baseBlockSize + Int(c))
        let p = cellData(c)
        for i in p..<(p + use - 4) { b[i] = 0 }
    }

    /// Marks a cell free and merges the free cells of its bin.
    private func free(_ c: UInt32) {
        guard c != Self.invalidOffset, cellSize(c) < 0 else { return }
        put(UInt32(bitPattern: -cellSize(c)), at: Self.baseBlockSize + Int(c))
        guard let bin = bins.first(where: { c >= $0.offset && c < $0.offset + $0.size }) else { return }
        var x = bin.offset + Self.hbinHeaderSize
        while x < bin.offset + bin.size {
            let s = cellSize(x)
            guard s != 0 else { break }
            var size = UInt32(s.magnitude)
            if s > 0 {
                while x + size < bin.offset + bin.size, cellSize(x + size) > 0 { size += UInt32(cellSize(x + size)) }
                put(size, at: Self.baseBlockSize + Int(x))
            }
            x += size
        }
    }

    // MARK: Key nodes

    private func makeNK(name: String, parent: UInt32, security: UInt32) -> UInt32 {
        let compressed = name.unicodeScalars.allSatisfy { $0.value < 0x100 }
        let raw: [UInt8] = compressed ? name.unicodeScalars.map { UInt8($0.value) } : Self.utf16Bytes(name)
        let c = allocate(0x4C + raw.count)
        let p = cellData(c)
        b[p] = 0x6E; b[p + 1] = 0x6B                                             // "nk"
        put(compressed ? Self.keyCompName : 0, at: p + 2)
        put(Self.fileTimeNow(), at: p + 4)
        put(parent, at: p + 0x10)
        put(Self.invalidOffset, at: p + 0x1C); put(Self.invalidOffset, at: p + 0x20)  // subkey lists
        put(Self.invalidOffset, at: p + 0x28)                                    // value list
        put(security, at: p + 0x2C)
        put(Self.invalidOffset, at: p + 0x30)                                    // class name
        put(UInt16(raw.count), at: p + 0x48)
        b.replaceSubrange((p + 0x4C)..<(p + 0x4C + raw.count), with: raw)
        if security != Self.invalidOffset && security != 0 {
            let s = cellData(security)
            put(u32(at: s + 12) &+ 1, at: s + 12)                                // reference count
        }
        return c
    }

    private func touch(_ k: Key) { put(Self.fileTimeNow(), at: cellData(k.offset) + 4) }

    /// All key offsets of a subkey list (lf/lh/li, or ri of those)
    private func listEntries(_ off: UInt32) -> [UInt32] {
        let p = cellData(off)
        let n = Int(u16(at: p + 2))
        switch (b[p], b[p + 1]) {
        case (0x6C, 0x66), (0x6C, 0x68): return (0..<n).map { u32(at: p + 4 + 8 * $0) }   // lf, lh
        case (0x6C, 0x69): return (0..<n).map { u32(at: p + 4 + 4 * $0) }                 // li
        case (0x72, 0x69): return (0..<n).flatMap { listEntries(u32(at: p + 4 + 4 * $0)) } // ri
        default: return []
        }
    }

    private func insertSubkey(_ parent: Key, _ k: UInt32, name: String) throws {
        let pp = cellData(parent.offset)
        let count = u32(at: pp + 0x14)
        var list: UInt32
        if count == 0 {
            list = try writeList(kind: minorVersion >= 5 ? 0x686C : 0x666C, [k], reuse: nil)  // "lh" / "lf"
        } else {
            list = u32(at: pp + 0x1C)
            let p = cellData(list)
            if b[p] == 0x72 && b[p + 1] == 0x69 {
                // ri: insert into the first sublist whose last key sorts after the new name, else the last one
                let n = Int(u16(at: p + 2))
                var target = n - 1
                for i in 0..<n {
                    let entries = listEntries(u32(at: p + 4 + 4 * i))
                    if let last = entries.last, Self.compare(name, self.name(of: Key(offset: last))) < 0 { target = i; break }
                }
                let sub = u32(at: p + 4 + 4 * target)
                let newSub = try insertIntoList(sub, k, name: name)
                put(newSub, at: cellData(list) + 4 + 4 * target)
            } else {
                list = try insertIntoList(list, k, name: name)
            }
        }
        let p2 = cellData(parent.offset)
        put(count + 1, at: p2 + 0x14)
        put(list, at: p2 + 0x1C)
        let maxName = u32(at: p2 + 0x34)
        let len = UInt32(name.utf16.count * 2)
        if len > maxName & 0xFFFF { put(maxName & 0xFFFF_0000 | len, at: p2 + 0x34) }
        touch(parent)
    }

    /// Inserts a key into an lf/lh/li list at its sorted position; returns the (possibly moved) list cell.
    private func insertIntoList(_ list: UInt32, _ k: UInt32, name: String) throws -> UInt32 {
        let p = cellData(list)
        let kind = u16(at: p)
        var entries = listEntries(list)
        let i = entries.firstIndex { Self.compare(name, self.name(of: Key(offset: $0))) < 0 } ?? entries.count
        entries.insert(k, at: i)
        return try writeList(kind: kind, entries, reuse: list)
    }

    private func writeList(kind: UInt16, _ entries: [UInt32], reuse: UInt32?) throws -> UInt32 {
        guard entries.count <= 0xFFFF else { throw Error("subkey list too long") }
        let wide = kind != 0x696C                                                // li has no hash
        let len = 4 + entries.count * (wide ? 8 : 4)
        let c: UInt32
        if let reuse, Int(cellSize(reuse).magnitude) - 4 >= len {
            c = reuse
        } else {
            c = allocate(len)
            if let reuse { free(reuse) }
        }
        let p = cellData(c)
        put(kind, at: p); put(UInt16(entries.count), at: p + 2)
        for (i, e) in entries.enumerated() {
            if wide {
                put(e, at: p + 4 + 8 * i)
                let n = name(of: Key(offset: e))
                put(kind == 0x686C ? Self.lhHash(n) : Self.lfHint(n), at: p + 8 + 8 * i)
            } else {
                put(e, at: p + 4 + 4 * i)
            }
        }
        return c
    }

    private func writeOffsets(_ entries: [UInt32], reuse: UInt32?) throws -> UInt32 {
        let len = 4 * entries.count
        let c: UInt32
        if let reuse, Int(cellSize(reuse).magnitude) - 4 >= len {
            c = reuse
        } else {
            c = allocate(len)
            if let reuse { free(reuse) }
        }
        let p = cellData(c)
        for (i, e) in entries.enumerated() { put(e, at: p + 4 * i) }
        return c
    }

    // MARK: Value data

    private func readValue(_ vk: UInt32) -> Value {
        let v = cellData(vk)
        let nl = Int(u16(at: v + 2))
        let raw = Array(b[(v + 0x14)..<(v + 0x14 + nl)])
        let name = u16(at: v + 0x10) & Self.valueCompName != 0 ? String(decoding: raw.map { UInt16($0) }, as: UTF16.self) : Self.utf16String(raw)
        let size = u32(at: v + 4), off = u32(at: v + 8), type = u32(at: v + 0x0C)
        var data: [UInt8] = []
        if size & 0x8000_0000 != 0 {
            data = Array(Self.le32(off).prefix(Int(min(size & 0x7FFF_FFFF, 4))))
        } else if size > 0, off != Self.invalidOffset {
            let p = cellData(off)
            if Int(size) > Self.bigDataSegment && minorVersion >= 4 && b[p] == 0x64 && b[p + 1] == 0x62 {   // "db"
                let segs = bigDataSegments(p, size: size), sl = cellData(u32(at: p + 4))
                for i in 0..<segs {
                    let sp = cellData(u32(at: sl + 4 * i))
                    let n = min(Self.bigDataSegment, Int(size) - data.count)
                    data += b[sp..<(sp + n)]
                }
            } else {
                let avail = Int(cellSize(off).magnitude) - 4
                data = Array(b[p..<(p + min(Int(size), avail))])
            }
        }
        return Value(name: name, type: type, data: data)
    }

    /// Stores value data; returns the vk's (data size, data offset) fields.
    private func storeData(_ d: [UInt8]) throws -> (UInt32, UInt32) {
        if d.count <= 4 {
            var x = [UInt8](repeating: 0, count: 4)
            x.replaceSubrange(0..<d.count, with: d)
            return (UInt32(d.count) | 0x8000_0000, UInt32(x[0]) | UInt32(x[1]) << 8 | UInt32(x[2]) << 16 | UInt32(x[3]) << 24)
        }
        if d.count > Self.bigDataSegment && minorVersion >= 4 {
            var segs: [UInt32] = []
            var i = 0
            while i < d.count {
                let n = min(Self.bigDataSegment, d.count - i)
                let c = allocate(n)
                b.replaceSubrange(cellData(c)..<(cellData(c) + n), with: d[i..<(i + n)])
                segs.append(c)
                i += n
            }
            let list = try writeOffsets(segs, reuse: nil)
            let db = allocate(8)
            let p = cellData(db)
            b[p] = 0x64; b[p + 1] = 0x62
            put(UInt16(segs.count), at: p + 2); put(list, at: p + 4)
            return (UInt32(d.count), db)
        }
        let c = allocate(d.count)
        b.replaceSubrange(cellData(c)..<(cellData(c) + d.count), with: d)
        return (UInt32(d.count), c)
    }

    private func freeValueData(_ vk: UInt32) {
        let v = cellData(vk)
        let size = u32(at: v + 4), off = u32(at: v + 8)
        guard size & 0x8000_0000 == 0, size > 0, off != Self.invalidOffset else { return }
        let p = cellData(off)
        if Int(size) > Self.bigDataSegment && minorVersion >= 4 && b[p] == 0x64 && b[p + 1] == 0x62 {
            let segs = bigDataSegments(p, size: size), list = u32(at: p + 4)
            let sl = cellData(list)
            for s in (0..<segs).map({ u32(at: sl + 4 * $0) }) { free(s) }
            free(list)
        }
        free(off)
    }

    // MARK: Names

    /// Windows' case-insensitive key name order: upper-cased UTF-16 code units, compared one by one.
    static func compare(_ a: String, _ b: String) -> Int {
        let x = Array(upcase(a).utf16), y = Array(upcase(b).utf16)
        for (c, d) in zip(x, y) where c != d { return c < d ? -1 : 1 }
        return x.count == y.count ? 0 : (x.count < y.count ? -1 : 1)
    }

    /// RtlUpcaseUnicodeChar() per UTF-16 unit (simple one-to-one mappings only)
    static func upcase(_ s: String) -> String {
        String(decoding: s.utf16.map { c -> UInt16 in
            if c >= 0x61 && c <= 0x7A { return c - 0x20 }
            if c < 0x80 { return c }
            guard let u = Unicode.Scalar(c) else { return c }
            let up = String(u).uppercased().utf16
            return up.count == 1 ? up.first! : c
        }, as: UTF16.self)
    }

    /// "lh" hash: h = 37 * h + upcase(c) over the UTF-16 units of the name
    public static func lhHash(_ name: String) -> UInt32 {
        upcase(name).utf16.reduce(UInt32(0)) { $0 &* 37 &+ UInt32($1) }
    }

    /// "lf" hint: the first four characters of the name (one byte each, zero padded)
    static func lfHint(_ name: String) -> UInt32 {
        var h: UInt32 = 0
        for (i, c) in name.utf16.prefix(4).enumerated() { h |= UInt32(c & 0xFF) << (8 * UInt32(i)) }
        return h
    }

    // MARK: Bytes

    private func u16(at o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    private func u32(at o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
    private func put(_ v: UInt16, at o: Int) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8) }
    private func put(_ v: UInt32, at o: Int) { for i in 0..<4 { b[o + i] = UInt8(v >> (8 * UInt32(i)) & 0xFF) } }
    private func put(_ v: UInt64, at o: Int) { for i in 0..<8 { b[o + i] = UInt8(v >> (8 * UInt64(i)) & 0xFF) } }

    static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * UInt32($0)) & 0xFF) } }
    static func utf16Bytes(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
    static func utf16String(_ d: [UInt8]) -> String {
        String(decoding: stride(from: 0, to: d.count - 1, by: 2).map { UInt16(d[$0]) | UInt16(d[$0 + 1]) << 8 }, as: UTF16.self)
    }

    /// The current time as a Windows FILETIME (100 ns since 1601-01-01)
    static func fileTimeNow() -> UInt64 {
        UInt64((Date().timeIntervalSince1970 + 11_644_473_600) * 10_000_000)
    }
}
