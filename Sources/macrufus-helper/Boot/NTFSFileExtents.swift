import Foundation
import CSyslinux

/// The macOS stand-in for syslinux/win/ntfssect.c (NtfsSectGetFileVcnExtent + NtfsSectLcnToLba): the
/// partition-relative sectors of a file in the NTFS root directory, read from the MFT on the raw partition
/// (the unnamed $DATA attribute's data runs, in VCN order).
struct NTFSFileExtents {
    let node: RawNode
    let sectorSize: UInt64

    struct Geometry {
        var bytesPerSector: UInt64
        var clusterSize: UInt64
        var mftLCN: UInt64
        var recordSize: Int
    }

    func geometry() throws -> Geometry {
        let bs = try node.read(0, Int(sectorSize))
        guard bs[3..<11].elementsEqual("NTFS    ".utf8) else { throw IOErr("Not an NTFS boot sector") }
        let bps = UInt64(bs[11]) | UInt64(bs[12]) << 8
        let spc = UInt64(bs[13])
        let cluster = bps * (spc <= 0x80 ? spc : (1 << (256 - spc)))
        let mft = bs[0x30..<0x38].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let cpr = Int8(bitPattern: bs[0x40])
        let rec = cpr > 0 ? Int(cpr) * Int(cluster) : 1 << Int(-cpr)
        return Geometry(bytesPerSector: bps, clusterSize: cluster, mftLCN: mft, recordSize: rec)
    }

    /// Applies the update sequence array (512-byte strides, NTFS_BLOCK_SIZE); false if the record is not a valid "FILE" record.
    static func fixup(_ rec: inout [UInt8], bytesPerSector: Int) -> Bool {
        guard rec.count >= 48, rec[0] == 0x46, rec[1] == 0x49, rec[2] == 0x4C, rec[3] == 0x45 else { return false }
        let usaOff = Int(rec[4]) | Int(rec[5]) << 8
        let usaCount = Int(rec[6]) | Int(rec[7]) << 8
        guard usaCount >= 1, usaOff + 2 * usaCount <= rec.count else { return false }
        for i in 1..<usaCount {
            let end = i * bytesPerSector - 2
            guard end + 1 < rec.count else { break }
            guard rec[end] == rec[usaOff], rec[end + 1] == rec[usaOff + 1] else { return false }
            rec[end] = rec[usaOff + 2 * i]
            rec[end + 1] = rec[usaOff + 2 * i + 1]
        }
        return true
    }

    /// Data runs → [(vcn, lcn, length)] (sparse runs have lcn nil).
    static func runs(_ rec: [UInt8], at off: Int) -> [(vcn: UInt64, lcn: UInt64?, count: UInt64)] {
        var out: [(UInt64, UInt64?, UInt64)] = []
        var p = off, vcn: UInt64 = 0, lcn: Int64 = 0
        while p < rec.count, rec[p] != 0 {
            let lenSize = Int(rec[p] & 0x0f), offSize = Int(rec[p] >> 4)
            p += 1
            guard p + lenSize + offSize <= rec.count else { break }
            var len: UInt64 = 0
            for k in 0..<lenSize { len |= UInt64(rec[p + k]) << (8 * UInt64(k)) }
            p += lenSize
            var delta: Int64 = 0
            if offSize > 0 {
                for k in 0..<offSize { delta |= Int64(rec[p + k]) << (8 * Int64(k)) }
                if rec[p + offSize - 1] & 0x80 != 0 { delta -= Int64(1) << (8 * Int64(offSize)) }
                lcn += delta
                out.append((vcn, UInt64(lcn), len))
            } else {
                out.append((vcn, nil, len))
            }
            p += offSize
            vcn += len
        }
        return out
    }

    struct Attribute { var type: UInt32; var nonResident: Bool; var nameLength: Int; var offset: Int; var length: Int }

    static func attributes(_ rec: [UInt8]) -> [Attribute] {
        var out: [Attribute] = []
        var p = Int(rec[0x14]) | Int(rec[0x15]) << 8
        while p + 16 <= rec.count {
            let type = UInt32(rec[p]) | UInt32(rec[p + 1]) << 8 | UInt32(rec[p + 2]) << 16 | UInt32(rec[p + 3]) << 24
            if type == 0xFFFF_FFFF { break }
            let len = Int(rec[p + 4]) | Int(rec[p + 5]) << 8 | Int(rec[p + 6]) << 16 | Int(rec[p + 7]) << 24
            guard len > 0, p + len <= rec.count else { break }
            out.append(Attribute(type: type, nonResident: rec[p + 8] != 0, nameLength: Int(rec[p + 9]), offset: p, length: len))
            p += len
        }
        return out
    }

    func record(_ n: UInt64, mftRuns: [(vcn: UInt64, lcn: UInt64?, count: UInt64)], g: Geometry) throws -> [UInt8]? {
        let byteOff = n * UInt64(g.recordSize)
        let vcn = byteOff / g.clusterSize
        guard let run = mftRuns.first(where: { vcn >= $0.vcn && vcn < $0.vcn + $0.count }), let lcn = run.lcn else { return nil }
        let pos = (lcn + vcn - run.vcn) * g.clusterSize + byteOff % g.clusterSize
        var rec = [UInt8](try node.read(pos, g.recordSize))
        return Self.fixup(&rec, bytesPerSector: 512) ? rec : nil
    }

    /// The sectors of `/<name>` (case-insensitive), at most `max`.
    func sectors(ofRootFile name: String, max: Int) throws -> [libfat_sector_t] {
        let g = try geometry()
        // $MFT's own record gives the runs of the MFT
        var rec0 = [UInt8](try node.read(g.mftLCN * g.clusterSize, g.recordSize))
        guard Self.fixup(&rec0, bytesPerSector: 512),
              let data = Self.attributes(rec0).first(where: { $0.type == 0x80 && $0.nonResident }) else { throw IOErr("Bad $MFT record") }
        let runOff = data.offset + (Int(rec0[data.offset + 0x20]) | Int(rec0[data.offset + 0x21]) << 8)
        let mftRuns = Self.runs(rec0, at: runOff)
        let mftSize = (0..<8).reduce(UInt64(0)) { $0 | UInt64(rec0[data.offset + 0x30 + $1]) << (8 * UInt64($1)) }
        let count = mftSize / UInt64(g.recordSize)
        let want = name.lowercased()
        for n in UInt64(16)..<count {
            guard let rec = try record(n, mftRuns: mftRuns, g: g), rec[0x16] & 0x01 != 0 else { continue }
            let attrs = Self.attributes(rec)
            let named = attrs.contains { a in
                guard a.type == 0x30, !a.nonResident else { return false }
                let v = a.offset + (Int(rec[a.offset + 0x14]) | Int(rec[a.offset + 0x15]) << 8)
                let parent = (0..<6).reduce(UInt64(0)) { $0 | UInt64(rec[v + $1]) << (8 * UInt64($1)) }
                let nlen = Int(rec[v + 0x40])
                guard parent == 5, v + 0x42 + 2 * nlen <= rec.count else { return false }
                let u16 = (0..<nlen).map { UInt16(rec[v + 0x42 + 2 * $0]) | UInt16(rec[v + 0x43 + 2 * $0]) << 8 }
                return String(decoding: u16, as: UTF16.self).lowercased() == want
            }
            guard named else { continue }
            guard let d = attrs.first(where: { $0.type == 0x80 && $0.nameLength == 0 }), d.nonResident else {
                throw IOErr("'\(name)' has no non-resident data")
            }
            let ro = d.offset + (Int(rec[d.offset + 0x20]) | Int(rec[d.offset + 0x21]) << 8)
            let spc = g.clusterSize / sectorSize
            var out: [libfat_sector_t] = []
            for r in Self.runs(rec, at: ro) {
                guard let lcn = r.lcn else { throw IOErr("'\(name)' is sparse") }
                var lba = lcn * spc
                var len = r.count * spc
                while len > 0 && out.count < max {
                    out.append(lba); lba += 1; len -= 1
                }
            }
            return out
        }
        throw IOErr("'\(name)' not found in the MFT")
    }
}
