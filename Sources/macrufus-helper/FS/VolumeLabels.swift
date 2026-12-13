import Foundation
import RufusCore

/// GetVolumeInformation()'s label, read from the file system without mounting it.
enum VolumeLabels {
    static func read(device: String, fs: FileSystemType) -> String? {
        guard TargetIdentity.stillTarget(device) else { return nil }
        switch fs {
        case .fat16, .fat32: return try? fat(device)
        case .exfat: return try? exfat(device)
        case .ntfs: return try? NTFSVolumeWriter.label(device: device)
        case .ext2, .ext3, .ext4: return try? ExtVolumeWriter.label(device: device)
        case .udf: return try? UDFVolume.label(device: device)
        case .refs: return try? ReFSVolumeWriter.label(device: device)
        }
    }

    /// FAT: the root directory's volume label entry (what Windows reports), else the boot sector's BS_VolLab.
    static func fat(_ device: String) throws -> String? {
        let dev = try RawDevice(device, write: false)
        let bs = [UInt8](try dev.read(at: 0, count: Int(dev.sectorSize)))
        func u16(_ o: Int) -> Int { Int(bs[o]) | Int(bs[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        let bps = u16(11), spc = Int(bs[13]), rsvd = u16(14), nfats = Int(bs[16]), rootEnt = u16(17)
        guard bps >= 512, spc > 0 else { return nil }
        let fat16Size = u16(22)
        let fatSize = fat16Size != 0 ? fat16Size : u32(36)
        let isFAT32 = fat16Size == 0
        let bsLabelOffset = isFAT32 ? 71 : 43
        let bsLabel = String(decoding: bs[bsLabelOffset..<bsLabelOffset + 11], as: UTF8.self)
        func scan(_ d: [UInt8]) -> String?? {
            for i in stride(from: 0, to: d.count, by: 32) {
                if d[i] == 0 { return .some(nil) }
                if d[i] == 0xE5 || d[i + 11] == 0x0F { continue }
                if d[i + 11] & 0x08 != 0 && d[i + 11] & 0x10 == 0 {
                    var name = d[i..<i + 11].map { $0 }
                    if name[0] == 0x05 { name[0] = 0xE5 }
                    return .some(String(decoding: name, as: UTF8.self).trimmingCharacters(in: .whitespaces))
                }
            }
            return nil
        }
        let firstData = rsvd + nfats * fatSize + (rootEnt * 32 + bps - 1) / bps
        if isFAT32 {
            var cluster = u32(44), guardCount = 0
            while cluster >= 2 && cluster < 0x0FFF_FFF8 && guardCount < 256 {
                let off = UInt64(firstData + (cluster - 2) * spc) * UInt64(bps)
                if case .some(let r) = scan([UInt8](try dev.read(at: off, count: spc * bps))) {
                    return r ?? bsLabel.trimmingCharacters(in: .whitespaces)
                }
                let fatOff = UInt64(rsvd * bps + cluster * 4)
                let s = fatOff / UInt64(bps) * UInt64(bps)
                let sec = [UInt8](try dev.read(at: s, count: bps))
                let o = Int(fatOff - s)
                cluster = (Int(sec[o]) | Int(sec[o + 1]) << 8 | Int(sec[o + 2]) << 16 | Int(sec[o + 3]) << 24) & 0x0FFF_FFFF
                guardCount += 1
            }
        } else {
            let off = UInt64(rsvd + nfats * fatSize) * UInt64(bps)
            let size = (rootEnt * 32 + bps - 1) / bps * bps
            if case .some(let r) = scan([UInt8](try dev.read(at: off, count: size))) {
                return r ?? bsLabel.trimmingCharacters(in: .whitespaces)
            }
        }
        return bsLabel.trimmingCharacters(in: .whitespaces)
    }

    /// exFAT: the volume label directory entry (type 0x83) of the root directory.
    static func exfat(_ device: String) throws -> String? {
        let dev = try RawDevice(device, write: false)
        let bs = [UInt8](try dev.read(at: 0, count: Int(dev.sectorSize)))
        guard String(decoding: bs[3..<11], as: UTF8.self) == "EXFAT   " else { return nil }
        func u32(_ o: Int) -> UInt64 { UInt64(bs[o]) | UInt64(bs[o + 1]) << 8 | UInt64(bs[o + 2]) << 16 | UInt64(bs[o + 3]) << 24 }
        let heap = u32(88), root = u32(96)
        let bps = UInt64(1) << UInt64(bs[108]), spc = UInt64(1) << UInt64(bs[109])
        let off = (heap + (root - 2) * spc) * bps
        let d = [UInt8](try dev.read(at: off, count: Int(min(spc * bps, 64 * KB))))
        for i in stride(from: 0, to: d.count, by: 32) {
            if d[i] == 0 { break }
            if d[i] == 0x83 {
                let n = Int(min(d[i + 1], 11))
                var u: [UInt16] = []
                for k in 0..<n { u.append(UInt16(d[i + 2 + 2 * k]) | UInt16(d[i + 3 + 2 * k]) << 8) }
                return String(decoding: u, as: UTF16.self)
            }
        }
        return ""
    }
}
