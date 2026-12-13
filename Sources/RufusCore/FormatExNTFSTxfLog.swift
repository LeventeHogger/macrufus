import Foundation

/// The base block of TxF's CLFS log ($TxfLog.blf) as CLFS lays it out: a base record (at 0x70 in the block) whose
/// symbol zone holds, in the order they were added, each client and container as a symbol node, its context and its
/// name, every one 8-byte aligned. The first client's name is the log's path, \Device\HarddiskVolumeN\…, so the
/// volume's number moves everything after it; and a log without containers has neither their symbols nor the
/// client TxF registers after them.
extension FormatExNTFS {
    /// The volume number in the log's path. Windows writes the number its volume manager gave the new volume, which
    /// depends on the computer and on what was attached since it started: there is no single right value. On a
    /// standard Windows 11 PC (one GPT disk: EFI system partition, MSR, Windows as volume 3, recovery as 4) a USB
    /// drive plugged in after a restart becomes volume 5, and the partition Rufus creates on it in place of the old
    /// one keeps that number (measured, Windows 11 build 26300: a drive with a partition and a blank one, each
    /// partitioned again and formatted, both logged HarddiskVolume5, with another USB disk attached after them).
    public static let txfVolumeNumber = 5

    static func txfLogPath(volume: Int) -> String { "\\Device\\HarddiskVolume\(volume)\\$Extend\\$RmMetadata\\$TxfLog\\$TxfLog.blf" }

    enum CLFS {
        static let symbolNode: UInt32 = 0xC1FD_F006, clientContext: UInt32 = 0xC1FD_F007, containerContext: UInt32 = 0xC1FD_F008
        /// Block offsets of the base record's fields (the record starts at 0x70; offsets inside it are record-relative)
        static let record = 0x70, clientTable = 0x88, containerTable = 0xE0, tableSize = 11
        static let nextClient = 0x194, activeContainers = 0x19C, clients = 0x1A8, containers = 0x398
        static let symbolZoneSize = 0x1398, clientCount = 0x13A4, symbolZone = 0x13A8

        /// The PJW (ELF) hash of the up-cased name, CLFS' symbol hash.
        static func hash(_ name: [UInt16]) -> UInt32 {
            var h: UInt32 = 0
            for c in name {
                let u = c >= 0x61 && c <= 0x7A ? c - 0x20 : c
                h = (h << 4) &+ UInt32(u)
                let g = h & 0xF000_0000
                if g != 0 { h ^= g >> 24 }
                h &= ~g
            }
            return h
        }

        /// The block's bytes as CLFS sees them: the last two bytes of each sector hold its signature on disk, their
        /// own value is in the signature array.
        static func decode(_ b: inout [UInt8], at base: Int) -> [UInt8] {
            let sectors = get16(b, base + 4), sig = base + get32(b, base + 0x68)
            var saved: [UInt8] = []
            for i in 0..<sectors {
                let o = base + 512 * i + 510
                saved += [b[o], b[o + 1]]
                b[o] = b[sig + 2 * i]; b[o + 1] = b[sig + 2 * i + 1]
            }
            return saved
        }

        static func encode(_ b: inout [UInt8], at base: Int, signatures: [UInt8]) {
            let sectors = get16(b, base + 4), sig = base + get32(b, base + 0x68)
            for i in 0..<sectors {
                let o = base + 512 * i + 510
                b[sig + 2 * i] = b[o]; b[sig + 2 * i + 1] = b[o + 1]
            }
            for i in 0..<sectors { b[base + 512 * i + 510] = signatures[2 * i]; b[base + 512 * i + 511] = signatures[2 * i + 1] }
        }

        struct Symbol {
            var context: [UInt8]
            var name: [UInt16]
            var isClient: Bool { UInt32(get32(context, 0)) == clientContext }
        }

        /// The symbols of the zone, in the order they were added.
        static func symbols(_ b: [UInt8], at base: Int) -> [Symbol] {
            var out: [Symbol] = []
            var o = base + symbolZone
            let end = o + get32(b, base + symbolZoneSize)
            while o < end, UInt32(get32(b, o)) == symbolNode {
                let ctx = base + record + get32(b, o + 0x24), name = base + record + get32(b, o + 0x20)
                var n: [UInt16] = []
                var p = name
                while get16(b, p) != 0 { n.append(UInt16(get16(b, p))); p += 2 }
                out.append(Symbol(context: Array(b[ctx..<(ctx + get32(b, ctx + 4))]), name: n))
                o = (p + 2 + 7) & ~7
            }
            return out
        }

        /// Writes `symbols` into the zone of the base record at `base` as CLFS adds them one by one: node, context and
        /// name, the hash tables (a binary tree by hash under each bucket), the clients' and containers' context
        /// offsets and the counts.
        static func layOut(_ b: inout [UInt8], at base: Int, _ symbols: [Symbol]) {
            let oldEnd = base + symbolZone + get32(b, base + symbolZoneSize)
            for i in (base + symbolZone)..<oldEnd { b[i] = 0 }
            for i in 0..<(2 * tableSize) { FormatEx.put64(&b, base + clientTable + 8 * i, 0) }
            for i in 0..<124 { FormatEx.put32(&b, base + clients + 4 * i, 0) }
            for i in 0..<1024 { FormatEx.put32(&b, base + containers + 4 * i, 0) }
            var o = base + symbolZone
            var nClients = 0, nContainers = 0
            for s in symbols {
                let ctx = o + 0x30, name = ctx + s.context.count
                let h = hash(s.name)
                FormatEx.put32(&b, o, symbolNode); FormatEx.put32(&b, o + 4, 0x30)
                FormatEx.put32(&b, o + 8, h); FormatEx.put32(&b, o + 0xC, UInt32(0x30 + s.context.count))
                FormatEx.put32(&b, o + 0x20, UInt32(name - base - record)); FormatEx.put32(&b, o + 0x24, UInt32(ctx - base - record))
                b.replaceSubrange(ctx..<name, with: s.context)
                for (k, c) in s.name.enumerated() { FormatEx.put16(&b, name + 2 * k, c) }
                // the hash table
                let table = base + (s.isClient ? clientTable : containerTable) + 8 * Int(h % UInt32(tableSize))
                var link = table
                while get64(b, link) != 0 {
                    let node = base + record + Int(get64(b, link))
                    link = node + (h < UInt32(get32(b, node + 8)) ? 0x10 : 0x18)
                }
                FormatEx.put64(&b, link, UInt64(o - base - record))
                if s.isClient {
                    FormatEx.put32(&b, base + clients + 4 * Int(s.context[8]), UInt32(ctx - base - record))
                    nClients += 1
                } else {
                    FormatEx.put32(&b, base + containers + 4 * get32(s.context, 0x10), UInt32(ctx - base - record))
                    nContainers += 1
                }
                o = (name + 2 * s.name.count + 2 + 7) & ~7
            }
            FormatEx.put32(&b, base + symbolZoneSize, UInt32(o - base - symbolZone))
            FormatEx.put32(&b, base + nextClient, UInt32(nClients))
            FormatEx.put32(&b, base + activeContainers, UInt32(nContainers))
            b[base + clientCount] = UInt8(nClients)
        }
    }

    /// CLFS on a drive with 4 KB sectors (Windows 11 build 26300, a 4Kn USB disk): the same blocks, still in 512-byte
    /// sectors with their signatures, but each one starting on a 4 KB boundary and rounded up to whole 4 KB sectors
    /// (the base and shadow blocks to 40 sectors, which their records fit in), so the offsets in the log (the control
    /// record's block descriptors, the blocks' LSNs, the clients' LSNs) are 8 times larger.
    enum CLFS4K {
        static let scale = 8

        /// An LSN of the 512-byte layout in the 4 KB one: the block's offset scaled, the record's index kept.
        static func lsn(_ v: UInt64) -> UInt64 {
            v >> 32 == 0xFFFF_FFFF ? v : (v & ~0xFFFF_FFFF) | (v & 0xFFFF_FE00) * UInt64(scale) | v & 0x1FF
        }

        /// The block at `base` of `f` in `sectors` sectors: its content as CLFS sees it, the signature array moved to
        /// the new end, the sector signatures redone (0x40 on the first sector, 0x20 on the last, the block type and
        /// the update count of the original), its LSNs scaled.
        static func relay(_ f: [UInt8], at base: Int, sectors n: Int) -> [UInt8] {
            var s = f
            let saved = CLFS.decode(&s, at: base)
            let old = get16(f, base + 4), oldSig = get32(f, base + 0x68)
            var b = Array(s[base..<(base + 512 * min(old, n))])
            for i in oldSig..<(oldSig + 2 * old) where i < b.count { b[i] = 0 }
            b += [UInt8](repeating: 0, count: 512 * n - b.count)
            FormatEx.put16(&b, 4, UInt16(n)); FormatEx.put16(&b, 6, UInt16(n))
            FormatEx.put32(&b, 0x68, UInt32(512 * n - Int(FormatEx.alignUp(UInt64(2 * n), 8))))
            for o in [0x18, 0x20] { FormatEx.put64(&b, o, lsn(get64(b, o))) }
            let type = saved[0] & 0x1F, usn = saved[1]
            var sigs: [UInt8] = []
            for i in 0..<n {
                var t: UInt8 = type
                if i == 0 { t |= 0x40 }
                if i == n - 1 { t |= 0x20 }
                sigs += [t, usn]
            }
            CLFS.encode(&b, at: 0, signatures: sigs)
            return b
        }

        /// The clients' LSNs in a base block laid out by `relay` (encoded: the fields are not at sector ends).
        static func scaleClients(_ b: inout [UInt8]) {
            for i in 0..<Int(b[CLFS.clientCount]) {
                let ctx = CLFS.record + get32(b, CLFS.clients + 4 * i)
                for o in stride(from: 0x38, to: 0x68, by: 8) { FormatEx.put64(&b, ctx + o, lsn(get64(b, ctx + o))) }
            }
        }

        /// $TxfLog.blf: control block and its shadow, base block and its shadow, scratch block and its shadow.
        static func logFile(_ f: [UInt8]) -> [UInt8] {
            var g = [UInt8](repeating: 0, count: 0x10000)
            var control = relay(f, at: 0, sectors: 16)
            let blocks: [(size: Int, offset: Int)] = [(0x2000, 0), (0x2000, 0x2000), (0x5000, 0x4000), (0x5000, 0x9000),
                                                      (0x1000, 0xE000), (0x1000, 0xF000)]
            for (i, d) in blocks.enumerated() {
                FormatEx.put32(&control, 0xC8 + 0x18 * i, UInt32(d.size)); FormatEx.put32(&control, 0xCC + 0x18 * i, UInt32(d.offset))
            }
            g.replaceSubrange(0..<0x2000, with: control)
            for (from, to) in [(0x800, 0x4000), (0x8200, 0x9000)] {
                var b = relay(f, at: from, sectors: 40)
                scaleClients(&b)
                g.replaceSubrange(to..<(to + 0x5000), with: b)
            }
            g.replaceSubrange(0xE000..<0xF000, with: relay(f, at: 0xFC00, sectors: 8))
            return g
        }

        /// A container's first three blocks (its header and two log blocks), each in a 4 KB sector.
        static func containerStart(_ c: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            for k in 0..<3 {
                var b = relay(c, at: 512 * k, sectors: 8)
                if k == 2 { FormatEx.put64(&b, 0x70, lsn(get64(b, 0x70))) }   // the record's LSN
                out += b
            }
            return out
        }
    }

    /// The base block of `f` (at `base`) for the log of volume `volume`, its containers `containerBytes` each. None
    /// (0): the log TxF keeps when it finds no room for its containers (measured, Windows 11 build 26300): the two
    /// clients it registered before adding them, neither with an LSN (the log was never written), the block flushed
    /// twice (its update count 2, its dump count 3, the shadow's 4).
    static func txfLogBase(_ f: inout [UInt8], at base: Int, volume: Int, containerBytes: UInt64) {
        let signatures = CLFS.decode(&f, at: base)
        var s = CLFS.symbols(f, at: base)
        s[0].name = Array(txfLogPath(volume: volume).utf16)
        if containerBytes == 0 {
            s = Array(s.filter(\.isClient).prefix(2))
            let none: UInt64 = 0xFFFF_FFFF_0000_0000
            FormatEx.put64(&s[0].context, 0x50, 0)
            for (o, v) in [(0x40, 0), (0x48, none), (0x50, 0), (0x58, none), (0x60, none)] { FormatEx.put64(&s[1].context, o, v) }
            f[base + 2] = 2
            f[base + 0x70] -= 0x10
        } else {
            for i in s.indices where !s[i].isClient { FormatEx.put64(&s[i].context, 8, containerBytes) }
        }
        CLFS.layOut(&f, at: base, s)
        var sigs = signatures
        if containerBytes == 0 { for i in stride(from: 1, to: sigs.count, by: 2) { sigs[i] = 2 } }
        CLFS.encode(&f, at: base, signatures: sigs)
    }
}
