import Foundation
import RufusCore

/// FormatEx("UDF"): the structures FormatExUDF builds, each clock reading taken where uudf takes it.
struct UDFFormatter {
    let e: RufusEmitter

    func format(device: String, size: UInt64, sectorSize: UInt32, label: String, times: FormatExUDF.Times? = nil) throws {
        let l = try FormatExUDF.layout(partitionSize: size, sectorSize: sectorSize)
        guard FormatExUDF.validLabel(label) else { throw FormatEx.Failure.badLabel }
        func now() -> FormatExUDF.Timestamp { FormatExUDF.Timestamp(Date()) }
        let primary = now(), fileSet = now()
        let t = times ?? FormatExUDF.Times(primary: primary, fileSet: fileSet, root: fileSet, integrity: now())
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        for s in FormatExUDF.structures(l, label: label, times: t) {
            try e.checkCancel()
            try dev.writeOnce(Data(s.data), at: UInt64(s.block) * UInt64(sectorSize))
        }
        dev.sync()
    }
}

/// UDF helpers. newfs_udf (drives without 512-byte sectors) writes the label only into the Logical Volume Descriptor
/// and puts "macOS UDF <date>" in the Primary Volume Descriptor's Volume Identifier, which Windows sets to
/// "UDF Volume": the PVDs (main and reserve VDS) are patched and their descriptor tags re-sealed.
enum UDFVolume {
    struct Descriptor { var block: UInt64; var tag: UInt16; var data: [UInt8] }

    static func decode(dstring d: ArraySlice<UInt8>) -> String {
        let a = Array(d)
        guard a.count > 1, let len = a.last, len > 1 else { return "" }
        let body = Array(a[1..<min(Int(len), a.count - 1)])
        if a[0] == 16 {
            var u: [UInt16] = []
            var i = 0
            while i + 1 < body.count { u.append(UInt16(body[i]) << 8 | UInt16(body[i + 1])); i += 2 }
            return String(decoding: u, as: UTF16.self)
        }
        return String(body.map { Character(Unicode.Scalar($0)) })
    }

    /// Descriptors of the main and reserve volume descriptor sequences (anchor at block 256).
    static func descriptors(_ dev: RawDevice, blockSize: UInt64) throws -> [Descriptor] {
        let avdp = [UInt8](try dev.read(at: 256 * blockSize, count: Int(blockSize)))
        guard avdp[0] == 2, avdp[1] == 0 else { return [] }
        func u32(_ o: Int) -> UInt64 { UInt64(avdp[o]) | UInt64(avdp[o + 1]) << 8 | UInt64(avdp[o + 2]) << 16 | UInt64(avdp[o + 3]) << 24 }
        var out: [Descriptor] = []
        for (len, loc) in [(u32(16), u32(20)), (u32(24), u32(28))] {
            for i in 0..<min(len / blockSize, 64) {
                let b = [UInt8](try dev.read(at: (loc + i) * blockSize, count: Int(blockSize)))
                let tag = UInt16(b[0]) | UInt16(b[1]) << 8
                if tag == 8 || tag == 0 { break }   // terminating descriptor
                out.append(Descriptor(block: loc + i, tag: tag, data: b))
            }
        }
        return out
    }

    /// Windows' PVD Volume Identifier, "UDF Volume" (the label is in the LVD).
    static func setPrimaryVolumeIdentifier(device: String) throws {
        let dev = try RawDevice(device, write: true)
        for var d in try descriptors(dev, blockSize: dev.sectorSize) where d.tag == 1 {
            d.data.replaceSubrange(24..<56, with: FormatExUDF.dstring("UDF Volume", size: 32, compressed: true))
            FormatExUDF.seal(&d.data)
            try dev.writeOnce(Data(d.data), at: d.block * dev.sectorSize)
        }
        dev.sync()
    }

    /// Apple's Implementation Identifier, as newfs_udf writes it (UDF 2.01, macOS).
    static let appleImplementation: [UInt8] = {
        var r = [UInt8](repeating: 0, count: 32)
        r.replaceSubrange(1..<20, with: Array("*Apple macOS UDF FS".utf8))
        r.replaceSubrange(24..<27, with: [3, 1, 2])
        return r
    }()

    /// MacRufus deviation: macOS' UDF driver mounts a volume read-write only when its Primary Volume Descriptor names
    /// Apple's implementation, and read-only when it names Windows'. For the files Rufus writes (SetAutorun()), the
    /// PVDs get Apple's Implementation Identifier while the volume is mounted; restore() puts Windows' back.
    static func claimForWriting(device: String) throws -> [Descriptor] {
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        let pvds = try descriptors(dev, blockSize: dev.sectorSize).filter { $0.tag == 1 }
        for var d in pvds {
            d.data.replaceSubrange(388..<420, with: appleImplementation)
            FormatExUDF.seal(&d.data)
            try dev.writeOnce(Data(d.data), at: d.block * dev.sectorSize)
        }
        dev.sync()
        return pvds
    }

    static func restore(device: String, _ pvds: [Descriptor]) throws {
        guard !pvds.isEmpty else { return }
        let dev = try RawDevice(device, write: true)
        defer { dev.close() }
        for d in pvds { try dev.writeOnce(Data(d.data), at: d.block * dev.sectorSize) }
        dev.sync()
    }

    /// restore() for a run that ended before it (killed helper): PVDs that still name Apple's implementation while
    /// the LVD names another get the LVD's back. FormatEx writes the same Implementation Identifier into the PVD and
    /// the LVD, and claimForWriting() changes nothing else, so this rebuilds the PVDs byte for byte. newfs_udf names
    /// Apple's in both, and such volumes are left alone. Returns whether anything was restored.
    static func restoreAfterAbort(device: String) throws -> Bool {
        let dev = try RawDevice(device, write: false)
        let ds = try descriptors(dev, blockSize: dev.sectorSize)
        dev.close()
        guard let lvd = ds.first(where: { $0.tag == 6 }) else { return false }
        let impl = Array(lvd.data[272..<304])
        let stale = ds.filter { $0.tag == 1 && Array($0.data[388..<420]) == appleImplementation }
        guard impl != appleImplementation, !stale.isEmpty else { return false }
        let w = try RawDevice(device, write: true)
        defer { w.close() }
        for var d in stale {
            d.data.replaceSubrange(388..<420, with: impl)
            FormatExUDF.seal(&d.data)
            try w.writeOnce(Data(d.data), at: d.block * w.sectorSize)
        }
        w.sync()
        return true
    }

    /// GetVolumeInformation() on UDF: the Logical Volume Identifier.
    static func label(device: String) throws -> String? {
        let dev = try RawDevice(device, write: false)
        guard let lvd = try descriptors(dev, blockSize: dev.sectorSize).first(where: { $0.tag == 6 }) else { return nil }
        return decode(dstring: lvd.data[84..<212])
    }
}
