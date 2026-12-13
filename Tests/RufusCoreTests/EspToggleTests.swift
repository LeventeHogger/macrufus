import Foundation
import Testing
@testable import RufusCore

/// drive.c ToggleEsp(DriveIndex, 0) (Alt-P), StoreEspInfo(), GuidToString() / StringToGuid()
@Suite struct EspToggleTests {
    static let ss = 512
    static let espGUID = "{0FC63DAF-8483-4772-8E79-3D69D8477DE4}"   // the partition's own GUID (any value)

    /// A 1 MB GPT disk: an ESP (entry 0) and a Basic Data partition (entry 2, entry 1 empty)
    static func gptDisk() -> [UInt8] {
        let sectors = 2048
        var d = [UInt8](repeating: 0, count: sectors * ss)
        d[0x1BE + 4] = 0xEE; d[510] = 0x55; d[511] = 0xAA
        var t = [UInt8](repeating: 0, count: 128 * 128)
        func entry(_ i: Int, type: String, id: String, first: UInt64, last: UInt64, name: String) {
            let o = i * 128
            t.replaceSubrange(o..<(o + 16), with: EspToggle.WinGUID(string: type).onDisk)
            t.replaceSubrange((o + 16)..<(o + 32), with: EspToggle.WinGUID(string: id).onDisk)
            for k in 0..<8 { t[o + 32 + k] = UInt8((first >> (8 * UInt64(k))) & 0xFF); t[o + 40 + k] = UInt8((last >> (8 * UInt64(k))) & 0xFF) }
            for (k, u) in name.utf16.enumerated() { t[o + 56 + 2 * k] = UInt8(u & 0xFF); t[o + 57 + 2 * k] = UInt8(u >> 8) }
        }
        entry(0, type: "{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}", id: espGUID, first: 40, last: 1063, name: "EFI System Partition")
        entry(2, type: "{EBD0A0A2-B9E5-4433-87C0-68B6B72699C7}", id: "{11111111-2222-3333-4444-555555555555}",
              first: 1064, last: 2000, name: "Data")
        let tcrc = CRC32.checksum(t)
        func header(at lba: UInt64, alt: UInt64, entries: UInt64) -> [UInt8] {
            var h = [UInt8](repeating: 0, count: ss)
            h.replaceSubrange(0..<8, with: Array("EFI PART".utf8))
            EspToggle.put32(&h, 8, 0x10000); EspToggle.put32(&h, 12, 92)
            func put64(_ o: Int, _ v: UInt64) { EspToggle.put32(&h, o, UInt32(v & 0xFFFF_FFFF)); EspToggle.put32(&h, o + 4, UInt32(v >> 32)) }
            put64(24, lba); put64(32, alt); put64(40, 34); put64(48, UInt64(sectors) - 34); put64(72, entries)
            EspToggle.put32(&h, 80, 128); EspToggle.put32(&h, 84, 128); EspToggle.put32(&h, 88, tcrc)
            EspToggle.put32(&h, 16, CRC32.checksum(Array(h[0..<92])))
            return h
        }
        d.replaceSubrange(ss..<(2 * ss), with: header(at: 1, alt: UInt64(sectors - 1), entries: 2))
        d.replaceSubrange((2 * ss)..<(34 * ss), with: t)
        d.replaceSubrange(((sectors - 33) * ss)..<((sectors - 1) * ss), with: t)
        d.replaceSubrange(((sectors - 1) * ss)..<(sectors * ss), with: header(at: UInt64(sectors - 1), alt: 1, entries: UInt64(sectors - 33)))
        return d
    }

    static func plan(_ d: [UInt8], _ stored: [String]) throws -> EspToggle.Result {
        try EspToggle.plan(sectorSize: ss, stored: stored) { off, n in Array(d[Int(off)..<(Int(off) + n)]) }
    }
    static func apply(_ r: EspToggle.Result, to d: inout [UInt8]) {
        for w in r.writes {
            #expect(w.offset % UInt64(ss) == 0 && w.bytes.count % ss == 0)
            d.replaceSubrange(Int(w.offset)..<(Int(w.offset) + w.bytes.count), with: w.bytes)
        }
    }

    @Test func gptRoundTrip() throws {
        let original = Self.gptDisk()
        var d = original
        // ESP -> Basic Data, its GUID stored in the first free slot
        let a = try Self.plan(d, ["", "", ""])
        #expect(a.log == ["ESP name: 'EFI System Partition'"])
        #expect(a.settings.map { "\($0.0)=\($0.1)" } == ["ToggleEsp01=\(Self.espGUID)"])
        #expect(a.mountPartition == 1)
        #expect(a.writes.count == 4)   // primary entries and header, backup entries and header
        Self.apply(a, to: &d)
        #expect(EspToggle.WinGUID(onDisk: d[(2 * Self.ss)..<(2 * Self.ss + 16)]) == EspToggle.basicDataType)
        // The headers stay valid: a second plan reads them; nothing is an ESP now, and no slot names a partition
        let none = try Self.plan(d, ["{01234567-89AB-CDEF-0123-456789ABCDEF}", "garbage"])
        #expect(none.log == ["No partition to toggle"] && none.writes.isEmpty && none.settings.isEmpty)
        // Basic Data -> ESP: the slot that named it is cleared, and the disk is as it was
        let b = try Self.plan(d, ["", Self.espGUID.lowercased()])
        #expect(b.log.isEmpty && b.mountPartition == nil)
        #expect(b.settings.map { "\($0.0)=\($0.1)" } == ["ToggleEsp02="])
        Self.apply(b, to: &d)
        #expect(d == original)
    }

    @Test func storeShiftsWhenFull() throws {
        let full = (1...8).map { String(format: "{%08X-0000-0000-0000-000000000000}", $0) }
        let r = try Self.plan(Self.gptDisk(), full)
        #expect(r.settings.map(\.0) == EspToggle.settingKeys)
        #expect(r.settings.map(\.1) == Array(full.dropFirst()) + [Self.espGUID])
    }

    @Test func mbrToggle() throws {
        var d = [UInt8](repeating: 0, count: 64 * 1024)
        d[0x1B8] = 0x78; d[0x1B9] = 0x56; d[0x1BA] = 0x34; d[0x1BB] = 0x12
        d[510] = 0x55; d[511] = 0xAA
        d[0x1BE + 4] = 0xEF; d[0x1BE + 8] = 4                 // starts at LBA 4 (offset 2048)
        d[0x1CE + 4] = 0x07; d[0x1CE + 8] = 64                // another partition
        d.replaceSubrange((2048 + 0x36)..<(2048 + 0x3E), with: Array("FAT16   ".utf8))
        let original = d
        let a = try Self.plan(d, [])
        // Data1 = disk signature, Data4 = the starting offset's bytes
        #expect(a.settings.map { "\($0.0)=\($0.1)" } == ["ToggleEsp01={12345678-0000-0000-0008-000000000000}"])
        #expect(a.log.isEmpty && a.mountPartition == 1)
        Self.apply(a, to: &d)
        #expect(d[0x1BE + 4] == 0x0e)
        let b = try Self.plan(d, ["{12345678-0000-0000-0008-000000000000}"])
        #expect(b.settings.map { "\($0.0)=\($0.1)" } == ["ToggleEsp01="])
        Self.apply(b, to: &d)
        #expect(d == original)
        // No FAT signature: FAT32 non-LBA (0x0b); a FAT32 one at 0x52 gives 0x0c
        d.replaceSubrange((2048 + 0x36)..<(2048 + 0x3E), with: [UInt8](repeating: 0, count: 8))
        var c = try Self.plan(d, []); Self.apply(c, to: &d)
        #expect(d[0x1BE + 4] == 0x0b)
        d[0x1BE + 4] = 0xEF
        d.replaceSubrange((2048 + 0x52)..<(2048 + 0x5A), with: Array("FAT32   ".utf8))
        c = try Self.plan(d, []); Self.apply(c, to: &d)
        #expect(d[0x1BE + 4] == 0x0c)
    }

    @Test func notPartitioned() {
        #expect(throws: EspToggle.LayoutError.self) { try Self.plan([UInt8](repeating: 0, count: 4096), []) }
        var d = Self.gptDisk()
        d[Self.ss + 20] ^= 1   // primary header CRC broken
        #expect(throws: EspToggle.LayoutError.self) { try Self.plan(d, []) }
    }

    /// GuidToString(guid, TRUE) and StringToGuid() (stdio.c:428-458)
    @Test func guidStrings() {
        let g = EspToggle.WinGUID(string: "{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}")
        #expect(g.string == "{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}")
        #expect(g.onDisk == [0x28, 0x73, 0x2A, 0xC1, 0x1F, 0xF8, 0xD2, 0x11, 0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B])
        #expect(EspToggle.WinGUID(string: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B") == g)
        #expect(EspToggle.WinGUID(string: "").isNull)
        #expect(EspToggle.WinGUID(string: "{C12A7328-F81F-11D2-BA4B}").isNull)
        #expect(EspToggle.settingKey(1) == "ToggleEsp01" && EspToggle.settingKeys.last == "ToggleEsp08")
    }

    /// OpticalDiscSaveImage(): the buffer size and the default file name
    @Test func opticalDisc() {
        #expect(OpticalDisc.bufferSize(deviceSize: 4_700_000_000) == 32 << 20)   // DVD
        #expect(OpticalDisc.bufferSize(deviceSize: 700 << 20) == 8 << 20)        // CD: 32 → 16 → 8 MB
        #expect(OpticalDisc.bufferSize(deviceSize: 1536 << 20) == 16 << 20)
        #expect(OpticalDisc.fileName(label: "") == "disc_image.iso")
        #expect(OpticalDisc.fileName(label: "UBUNTU") == "UBUNTU.iso")
    }
}
