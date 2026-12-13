import Foundation

/// fmifs.dll FormatEx("UDF") as format.c FormatNative() calls it (cluster size 0, default UDF revision): what uudf.dll
/// writes on a quick format. UDF 2.01 on an overwritable partition with a space bitmap, the sector as the logical
/// block. Every number in FormatExUDFTests comes from a volume Windows 11 (build 26100) formatted in WinPE (512-byte
/// sectors). On a 4K-native drive (Windows 11 build 26300, 1 and 8 GB) uudf writes 4 KB blocks, the volume
/// recognition descriptors still 2 KB apart, the main volume descriptor sequence at block 32 and the integrity sequence
/// (2 blocks) at block 64, and uses every block of the partition; anchors, partition and bitmap stay where they are.
public enum FormatExUDF {
    /// The partition starts at block 288, its space bitmap at partition block 32.
    public static let partitionStart: UInt32 = 288
    public static let bitmapBlock: UInt32 = 32
    static let firstAnchor: UInt32 = 256
    /// Volume descriptor sequences are 16 blocks long.
    static let sequenceBlocks: UInt32 = 16

    public struct Layout: Equatable, Sendable {
        /// The last block: an anchor. Windows uses the partition's size rounded down to whole 63-sector tracks.
        public var lastBlock: UInt32
        public var partitionLength: UInt32
        public var reserveVDS: UInt32
        /// The logical block: the sector.
        public var blockSize: UInt32 = 512

        var bs: Int { Int(blockSize) }
        var fourK: Bool { blockSize == 4096 }
        /// The main volume descriptor sequence, the integrity sequence and its length in blocks (8 KB)
        public var mainVDS: UInt32 { fourK ? 32 : 96 }
        public var integritySequence: UInt32 { fourK ? 64 : 128 }
        public var integrityBlocks: UInt32 { 8192 / blockSize }
        /// The volume recognition sequence: three descriptors from byte 32768, 2 KB apart. The block after it.
        public var recognitionBlock: UInt32 { 32768 / blockSize }
        public var recognitionEnd: UInt32 { recognitionBlock + (3 * 2048 + blockSize - 1) / blockSize }

        public var secondAnchor: UInt32 { lastBlock - 256 }
        /// Space Bitmap Descriptor: 24 header bytes, one bit per partition block.
        public var bitmapBytes: UInt32 { 24 + (partitionLength + 7) / 8 }
        public var bitmapBlocks: UInt32 { (bitmapBytes + blockSize - 1) / blockSize }
        /// The root directory's (extended) file entry, right after the bitmap.
        public var rootBlock: UInt32 { FormatExUDF.bitmapBlock + bitmapBlocks }
        /// The FSD, the bitmap and the root directory.
        public var usedBlocks: UInt32 { 1 + bitmapBlocks + 1 }
        /// The Unallocated Space Descriptor's extents (first block, blocks): the volume outside the descriptors and the
        /// partition, from the end of the volume recognition sequence (block 76 on 512-byte blocks).
        public var unallocated: [(UInt32, UInt32)] {
            let used: [(UInt32, UInt32)] = [
                (0, recognitionEnd), (mainVDS, FormatExUDF.sequenceBlocks),
                (integritySequence, integrityBlocks), (FormatExUDF.firstAnchor, 1),
                (FormatExUDF.partitionStart, partitionLength), (secondAnchor, 1), (reserveVDS, FormatExUDF.sequenceBlocks),
                (lastBlock, 1),
            ]
            var out: [(UInt32, UInt32)] = []
            for i in 0..<(used.count - 1) {
                let s = used[i].0 + used[i].1, e = used[i + 1].0
                if e > s { out.append((s, e - s)) }
            }
            return out
        }
    }

    public static func layout(partitionSize: UInt64, sectorSize: UInt32) throws -> Layout {
        let sectors = partitionSize / UInt64(sectorSize)
        guard sectors / 63 * 63 <= UInt64(UInt32.max) else { throw FormatEx.Failure.clusterSizeTooSmall }
        // Checked before subtracting: under 63 sectors there is no last block
        guard sectors / 63 * 63 > 1025 else { throw FormatEx.Failure.clusterSizeTooBig }
        // on 512-byte sectors whole 63-sector tracks, on 4 KB sectors every block
        let last = UInt32(sectorSize == 4096 ? sectors - 1 : sectors / 63 * 63 - 1)
        let a2 = last - 256
        return Layout(lastBlock: last, partitionLength: (a2 - partitionStart) / 32 * 32, reserveVDS: (last - 16) / 32 * 32,
                      blockSize: sectorSize)
    }

    public static func validLabel(_ label: String) -> Bool { label.utf16.count <= 63 }

    // MARK: - Timestamps

    /// ECMA-167 1/7.3 timestamp: local time (type 1) with the time zone offset in minutes; Windows fills the
    /// centiseconds and hundreds of microseconds, not the microseconds.
    public struct Timestamp: Equatable, Sendable {
        public var fileTime: UInt64
        public var timeZoneMinutes: Int

        public init(fileTime: UInt64, timeZoneMinutes: Int) {
            self.fileTime = fileTime
            self.timeZoneMinutes = timeZoneMinutes
        }

        public init(_ date: Date, timeZone: TimeZone = .current) {
            self.init(fileTime: FormatEx.fileTime(date), timeZoneMinutes: timeZone.secondsFromGMT(for: date) / 60)
        }

        /// (year, month, day, hour, minute, second, ticks of 100 ns) in local time.
        var fields: (Int, Int, Int, Int, Int, Int, Int) {
            let local = Int64(fileTime) + Int64(timeZoneMinutes) * 600_000_000
            let ticks = Int(local % 10_000_000)
            var secs = local / 10_000_000
            let s = Int(secs % 60); secs /= 60
            let mi = Int(secs % 60); secs /= 60
            let h = Int(secs % 24)
            var days = Int(secs / 24)   // since 1601-01-01
            var y = 1601
            func leap(_ y: Int) -> Bool { (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }
            while days >= (leap(y) ? 366 : 365) { days -= leap(y) ? 366 : 365; y += 1 }
            let ml = [31, leap(y) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            var m = 0
            while days >= ml[m] { days -= ml[m]; m += 1 }
            return (y, m + 1, days + 1, h, mi, s, ticks)
        }

        public var bytes: [UInt8] {
            let (y, mo, d, h, mi, s, t) = fields
            var b = [UInt8](repeating: 0, count: 12)
            FormatEx.put16(&b, 0, 0x1000 | UInt16(timeZoneMinutes & 0xFFF))
            FormatEx.put16(&b, 2, UInt16(y))
            b[4] = UInt8(mo); b[5] = UInt8(d); b[6] = UInt8(h); b[7] = UInt8(mi); b[8] = UInt8(s)
            b[9] = UInt8(t / 100_000); b[10] = UInt8(t / 1000 % 100)
            return b
        }

        /// The first 8 characters of the volume set identifier: the recording time's hour, minute, second and
        /// centiseconds in hexadecimal.
        public var volumeSetPrefix: String {
            let f = fields
            return String(format: "%02X%02X%02X%02X", f.3, f.4, f.5, f.6 / 100_000)
        }
    }

    /// The clock readings of a format: the PVD, the FSD, the root directory and the integrity descriptor.
    public struct Times: Equatable, Sendable {
        public var primary, fileSet, root, integrity: Timestamp
        public init(primary: Timestamp, fileSet: Timestamp, root: Timestamp, integrity: Timestamp) {
            self.primary = primary; self.fileSet = fileSet; self.root = root; self.integrity = integrity
        }
        public init(_ t: Timestamp) { self.init(primary: t, fileSet: t, root: t, integrity: t) }
    }

    // MARK: - Descriptors

    /// ECMA-167 7.2: CRC-ITU-T (x^16 + x^12 + x^5 + 1), initial value 0.
    public static func crc16(_ d: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for b in d {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    /// A descriptor tag (version 3, serial 1) over the first `length` bytes of `d`.
    static func tag(_ d: inout [UInt8], id: UInt16, location: UInt32, length: Int) {
        FormatEx.put16(&d, 0, id); FormatEx.put16(&d, 2, 3); FormatEx.put16(&d, 6, 1)
        FormatEx.put16(&d, 10, UInt16(length - 16))
        FormatEx.put32(&d, 12, location)
        seal(&d)
    }

    /// Recomputes a descriptor tag's CRC (over its CRC length) and checksum, after a change to the descriptor.
    public static func seal(_ d: inout [UInt8]) {
        let length = 16 + (Int(d[10]) | Int(d[11]) << 8)
        FormatEx.put16(&d, 8, crc16(d[16..<min(d.count, length)]))
        var sum: UInt8 = 0
        for i in 0..<16 where i != 4 { sum = sum &+ d[i] }
        d[4] = sum
    }

    /// OSTA CS0 dstring: 8-bit when `compressed`, else UTF-16BE (Windows writes labels that way); empty = all zero.
    public static func dstring(_ s: String, size: Int, compressed: Bool) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: size)
        guard !s.isEmpty else { return out }
        let u = Array(s.utf16)
        if compressed {
            out[0] = 8
            for (i, c) in u.prefix(size - 2).enumerated() { out[1 + i] = UInt8(truncatingIfNeeded: c) }
            out[size - 1] = UInt8(1 + min(u.count, size - 2))
        } else {
            let n = min(u.count, (size - 2) / 2)
            out[0] = 16
            for i in 0..<n { out[1 + 2 * i] = UInt8(u[i] >> 8); out[2 + 2 * i] = UInt8(u[i] & 0xFF) }
            out[size - 1] = UInt8(1 + 2 * n)
        }
        return out
    }

    static func regid(_ id: String, suffix: [UInt8]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 32)
        b.replaceSubrange(1..<(1 + id.utf8.count), with: Array(id.utf8))
        b.replaceSubrange(24..<(24 + suffix.count), with: suffix)
        return b
    }

    static let windows = regid("*Microsoft Windows", suffix: [6])
    static let udfDomain = regid("*OSTA UDF Compliant", suffix: [0x01, 0x02])
    static var osta: [UInt8] {
        var b = [UInt8](repeating: 0, count: 64)
        b.replaceSubrange(1..<24, with: Array("OSTA Compressed Unicode".utf8))
        return b
    }

    static func put(_ d: inout [UInt8], _ o: Int, _ v: [UInt8]) { d.replaceSubrange(o..<(o + v.count), with: v) }

    /// Volume Recognition Sequence: BEA01, NSR03, TEA01 at 32 KB, 2 KB apart (on 4 KB blocks too).
    public static func recognitionSequence(_ l: Layout) -> [UInt8] {
        let step = 2048
        var b = [UInt8](repeating: 0, count: Int(l.recognitionEnd - l.recognitionBlock) * l.bs)
        for (i, id) in ["BEA01", "NSR03", "TEA01"].enumerated() {
            put(&b, i * step + 1, Array(id.utf8)); b[i * step + 6] = 1
        }
        return b
    }

    /// The volume descriptor sequence (PVD, PD, LVD, USD, IUVD, TD) as it is written at `start`.
    public static func volumeDescriptors(_ l: Layout, label: String, times: Times, start: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        let bs = l.bs
        var pvd = [UInt8](repeating: 0, count: bs)
        FormatEx.put32(&pvd, 16, 1)
        put(&pvd, 24, dstring("UDF Volume", size: 32, compressed: true))
        FormatEx.put16(&pvd, 56, 1); FormatEx.put16(&pvd, 58, 1); FormatEx.put16(&pvd, 60, 2); FormatEx.put16(&pvd, 62, 2)
        FormatEx.put32(&pvd, 64, 1); FormatEx.put32(&pvd, 68, 1)
        put(&pvd, 72, dstring(times.primary.volumeSetPrefix + " UDF Volume Set", size: 128, compressed: true))
        put(&pvd, 200, osta); put(&pvd, 264, osta)
        put(&pvd, 376, times.primary.bytes); put(&pvd, 388, windows)
        tag(&pvd, id: 1, location: start, length: 512)
        out += pvd

        var pd = [UInt8](repeating: 0, count: bs)
        FormatEx.put32(&pd, 16, 2); FormatEx.put16(&pd, 20, 1); FormatEx.put16(&pd, 22, 0x2000)
        put(&pd, 24, regid("+NSR03", suffix: []))
        // Partition Header Descriptor: the unallocated space bitmap
        FormatEx.put32(&pd, 64, l.bitmapBlocks * l.blockSize); FormatEx.put32(&pd, 68, bitmapBlock)
        FormatEx.put32(&pd, 184, 4)   // overwritable
        FormatEx.put32(&pd, 188, partitionStart); FormatEx.put32(&pd, 192, l.partitionLength)
        put(&pd, 196, windows)
        tag(&pd, id: 5, location: start + 1, length: 512)
        out += pd

        var lvd = [UInt8](repeating: 0, count: bs)
        FormatEx.put32(&lvd, 16, 3); put(&lvd, 20, osta)
        put(&lvd, 84, dstring(label, size: 128, compressed: false))
        FormatEx.put32(&lvd, 212, l.blockSize); put(&lvd, 216, udfDomain)
        FormatEx.put32(&lvd, 248, l.blockSize)   // the FSD: a block at partition block 0
        FormatEx.put32(&lvd, 264, 6); FormatEx.put32(&lvd, 268, 1); put(&lvd, 272, windows)
        FormatEx.put32(&lvd, 432, l.integrityBlocks * l.blockSize); FormatEx.put32(&lvd, 436, l.integritySequence)
        lvd[440] = 1; lvd[441] = 6; FormatEx.put16(&lvd, 442, 1); FormatEx.put16(&lvd, 444, 0x2000)
        tag(&lvd, id: 6, location: start + 2, length: 446)
        out += lvd

        var usd = [UInt8](repeating: 0, count: bs)
        let ext = l.unallocated
        FormatEx.put32(&usd, 16, 4); FormatEx.put32(&usd, 20, UInt32(ext.count))
        for (i, e) in ext.enumerated() {
            FormatEx.put32(&usd, 24 + 8 * i, e.1 * l.blockSize); FormatEx.put32(&usd, 28 + 8 * i, e.0)
        }
        tag(&usd, id: 7, location: start + 3, length: 24 + 8 * ext.count)
        out += usd

        var iuvd = [UInt8](repeating: 0, count: bs)
        FormatEx.put32(&iuvd, 16, 5); put(&iuvd, 20, regid("*UDF LV Info", suffix: [0x01, 0x02, 0x06]))
        put(&iuvd, 52, osta); put(&iuvd, 116, dstring(label, size: 128, compressed: false)); put(&iuvd, 352, windows)
        tag(&iuvd, id: 4, location: start + 4, length: 512)
        out += iuvd

        out += terminator(start + 5, bs)
        return out + [UInt8](repeating: 0, count: Int(sequenceBlocks - 6) * bs)
    }

    static func terminator(_ location: UInt32, _ bs: Int) -> [UInt8] {
        var td = [UInt8](repeating: 0, count: bs)
        tag(&td, id: 8, location: location, length: 512)
        return td
    }

    /// The Logical Volume Integrity Descriptor (closed) and its terminator.
    public static func integritySequence(_ l: Layout, times: Times) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: l.bs)
        put(&d, 16, times.integrity.bytes)
        FormatEx.put32(&d, 28, 1)
        FormatEx.put64(&d, 40, 16)   // next unique ID
        FormatEx.put32(&d, 72, 1); FormatEx.put32(&d, 76, 48)
        FormatEx.put32(&d, 80, l.partitionLength - l.usedBlocks); FormatEx.put32(&d, 84, l.partitionLength)
        put(&d, 88, windows)
        FormatEx.put32(&d, 120, 0); FormatEx.put32(&d, 124, 1)   // files, directories
        FormatEx.put16(&d, 128, 0x201); FormatEx.put16(&d, 130, 0x201); FormatEx.put16(&d, 132, 0x201)
        tag(&d, id: 9, location: l.integritySequence, length: 136)
        return d + terminator(l.integritySequence + 1, l.bs) + [UInt8](repeating: 0, count: Int(l.integrityBlocks - 2) * l.bs)
    }

    public static func anchor(_ l: Layout, at location: UInt32) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: l.bs)
        FormatEx.put32(&d, 16, sequenceBlocks * l.blockSize); FormatEx.put32(&d, 20, l.mainVDS)
        FormatEx.put32(&d, 24, sequenceBlocks * l.blockSize); FormatEx.put32(&d, 28, l.reserveVDS)
        tag(&d, id: 2, location: location, length: 512)
        return d
    }

    /// The File Set Descriptor (partition block 0).
    public static func fileSetDescriptor(_ l: Layout, label: String, times: Times) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: l.bs)
        put(&d, 16, times.fileSet.bytes)
        FormatEx.put16(&d, 28, 3); FormatEx.put16(&d, 30, 3); FormatEx.put32(&d, 32, 1); FormatEx.put32(&d, 36, 1)
        put(&d, 48, osta); put(&d, 112, dstring(label, size: 128, compressed: false)); put(&d, 240, osta)
        put(&d, 304, dstring("UDF Volume Set", size: 32, compressed: true))
        FormatEx.put32(&d, 400, l.blockSize); FormatEx.put32(&d, 404, l.rootBlock)
        put(&d, 416, udfDomain)
        tag(&d, id: 256, location: 0, length: 512)
        return d
    }

    /// The Space Bitmap Descriptor and its bitmap (bitmapBlocks): a set bit is a free block.
    public static func spaceBitmap(_ l: Layout) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: Int(l.bitmapBlocks) * l.bs)
        FormatEx.put32(&d, 16, l.partitionLength); FormatEx.put32(&d, 20, (l.partitionLength + 7) / 8)
        for b in 0..<l.partitionLength where b != 0 && !(bitmapBlock...l.rootBlock).contains(b) {
            d[24 + Int(b / 8)] |= 1 << UInt8(b % 8)
        }
        tag(&d, id: 264, location: bitmapBlock, length: 24)
        return d
    }

    /// The root directory: an Extended File Entry with its parent FID embedded.
    public static func rootDirectory(_ l: Layout, times: Times) -> [UInt8] {
        var d = [UInt8](repeating: 0, count: l.bs)
        // ICB tag: strategy 4, 1 entry, a directory, allocation descriptors in the ICB
        FormatEx.put16(&d, 20, 4); FormatEx.put16(&d, 24, 1); d[27] = 4; FormatEx.put16(&d, 34, 3)
        FormatEx.put32(&d, 36, 0xFFFF_FFFF); FormatEx.put32(&d, 40, 0xFFFF_FFFF); FormatEx.put32(&d, 44, 0x3DEF)
        FormatEx.put16(&d, 48, 1)
        FormatEx.put64(&d, 56, 40); FormatEx.put64(&d, 64, 40)
        for o in [80, 92, 104, 116] { put(&d, o, times.root.bytes) }
        FormatEx.put32(&d, 128, 1)
        put(&d, 168, windows)
        FormatEx.put32(&d, 212, 40)
        var fid = [UInt8](repeating: 0, count: 40)
        FormatEx.put16(&fid, 16, 1); fid[18] = 0x0A
        FormatEx.put32(&fid, 20, l.blockSize); FormatEx.put32(&fid, 24, l.rootBlock)
        tag(&fid, id: 257, location: l.rootBlock, length: 40)
        put(&d, 216, fid)
        tag(&d, id: 266, location: l.rootBlock, length: 256)
        return d
    }

    /// Everything FormatEx writes on a quick format, as (block, bytes).
    public static func structures(_ l: Layout, label: String, times: Times) -> [(block: UInt32, data: [UInt8])] {
        let p = partitionStart
        return [
            (l.recognitionBlock, recognitionSequence(l)),
            (l.mainVDS, volumeDescriptors(l, label: label, times: times, start: l.mainVDS)),
            (l.reserveVDS, volumeDescriptors(l, label: label, times: times, start: l.reserveVDS)),
            (l.integritySequence, integritySequence(l, times: times)),
            (p, fileSetDescriptor(l, label: label, times: times)),
            (p + bitmapBlock, spaceBitmap(l)),
            (p + l.rootBlock, rootDirectory(l, times: times)),
            (firstAnchor, anchor(l, at: firstAnchor)),
            (l.secondAnchor, anchor(l, at: l.secondAnchor)),
            (l.lastBlock, anchor(l, at: l.lastBlock)),
        ]
    }
}
