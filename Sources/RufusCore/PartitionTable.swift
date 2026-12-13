import Foundation

/// On-disk MBR / GPT primitives shared by CreatePartition() and the VHDX writer.
public enum PartitionTable {
    /// LBA → CHS with 255 heads / 63 sectors, saturating at 1023/254/63 like Windows.
    static func chs(_ lba: UInt64) -> [UInt8] {
        let heads: UInt64 = 255, spt: UInt64 = 63
        let c = lba / (heads * spt)
        if c > 1023 { return [0xFE, 0xFF, 0xFF] }
        let h = (lba / spt) % heads
        let s = lba % spt + 1
        return [UInt8(h), UInt8((s & 0x3F) | ((c >> 2) & 0xC0)), UInt8(c & 0xFF)]
    }

    /// A 16-byte MBR partition entry. CreatePartition keeps MBR partitions within the first 2^32 sectors; values
    /// beyond (which an MBR cannot hold) saturate instead of wrapping around.
    static func mbrEntry(boot: Bool, type: UInt8, lba: UInt64, sectors: UInt64) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 16)
        e[0] = boot ? 0x80 : 0x00
        e.replaceSubrange(1...3, with: chs(lba))
        e[4] = type
        e.replaceSubrange(5...7, with: chs(lba + sectors - 1))
        withUnsafeBytes(of: UInt32(clamping: lba).littleEndian) { e.replaceSubrange(8...11, with: $0) }
        withUnsafeBytes(of: UInt32(clamping: sectors).littleEndian) { e.replaceSubrange(12...15, with: $0) }
        return e
    }

    /// Mixed-endian GUID bytes as stored on disk.
    public static func guidBytes(_ uuid: UUID) -> [UInt8] {
        let u = uuid.uuid
        return [u.3, u.2, u.1, u.0, u.5, u.4, u.7, u.6, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
    }
}

public enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}
