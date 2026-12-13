import Foundation
import Testing
import CMsSys
@testable import RufusCore

private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// https://rufus.ie/files/syslinux-6.03/ldlinux.bss and its .sig, as served (512 + 256 bytes).
private let signedBSS = Data(base64Encoded: "61iQU1lTTElOVVgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA+vwxyY7RvHZ7UgZXHlaOwbEmv3h786WO2bt4AA+0Nw+gViDSeBsxwLEGiT+JRwLzZKWKDhh8iE34UFBQUM0T62KLVaqLdajB7gQB8oP6T3YxgfqyB3Mr9kW0f3UlOE24dCBmPSFHUFR1EIB9uO11Cmb/dexm/3Xo6w9RUWb/dbzrB1FRZv82HHy0COjpAHITIOR1D8HqCEKJFhp8g+E/iQ4YfPu7qlW0QejLAHIQgftVqnUK9sEBdAXGBkZ9AGa4776t3ma6zvrt/rsAgOgOAGaBPhyAjsGAanV06fgCZgMGYHtmExZke7kQAOsrZlJmUAZTagFqEInmZmC0Quh3AGZhjWQQcgHDZmAxwOhoAGZh4trGBkZ9K2ZgZg+3Nhh8Zg+3Php8Zvf2McmHymb392Y9/wMAAHcXwOQGQQjhiMWI1rgBAugvAGZhcgHD4skx9o7WvGh7jt5mjwZ4AL7afawgwHQJtA67BwDNEOvyMcDNFs0Z9Ov9ihZ0ewbNEwfDQm9vdCBlcnJvcg0KAAAAAAAAAAAAAAAAAAAAAAAA/gKyPhg3Vao=")!
private let signedBSSSig = Data(base64Encoded: "EoAKlOgT1QkPgFazvQoLDWtQ5hJsjcHB/XDXlsGg1hOospV9fGjnGjr7o9ah2LOBVWYtOIVVYKyDFoEY2heAj8aAWQxuqKMXsPBnicPlT+E+R1e8efdKvgBUM22rHuQ3d6uMVHco2lZqelG6Oc36L8nZzJNN80fo7IzH0E3jmkHYFhhWWU62XWzB/xwG6hkQ/D7RZ0Jrb9Crw+fNvhmsiKc6cqzCaj6r+13HynDHSERJzcIrtWCxeo1Couns0P11NxVQON6wG7TFlM9TkIhIAviJwqTppwO0hIFqx9tPptV8SMYA+vyoKA2xe1yGU0bwG8EkGBAjzgSMXW3DWNV0dg==")!

/// The byte array of an ms-sys header (src/ms-sys/inc/*.h).
private func msSysArray(_ header: String) throws -> [UInt8] {
    let s = try String(contentsOf: repo.appendingPathComponent("Sources/CMsSys/inc/\(header)"), encoding: .utf8)
    let body = s[s.range(of: "{")!.upperBound..<s.range(of: "}")!.lowerBound]
    return body.split(whereSeparator: { ", \n\t".contains($0) }).compactMap { UInt8($0.dropFirst(2), radix: 16) }
}

/// A scratch file used as the ms-sys target (pread/pwrite work on regular files).
private final class ScratchDisk {
    let path: String
    let fd: Int32
    init(size: Int, fill: (inout Data) -> Void = { _ in }) {
        path = NSTemporaryDirectory() + "macrufus-boot-\(UUID().uuidString).img"
        var d = Data(count: size)
        fill(&d)
        FileManager.default.createFile(atPath: path, contents: d)
        fd = open(path, O_RDWR)
    }
    deinit { close(fd); unlink(path) }
    func call(offset: UInt64 = 0, _ body: (UnsafeMutablePointer<FILE>) -> Int32) -> Int32 {
        set_bytes_per_sector(512)
        var f = ms_sys_fd(fd, offset)
        return withUnsafeMutablePointer(to: &f) { body(ms_sys_fp($0)) }
    }
    var data: Data { FileManager.default.contents(atPath: path)! }
}

@Suite struct BootSignatures {
    @Test func rufusSignatureValidates() {
        #expect(RufusSignature.isValid(signedBSS, signature: signedBSSSig))
        var tampered = signedBSS
        tampered[100] ^= 1
        #expect(!RufusSignature.isValid(tampered, signature: signedBSSSig))
        #expect(!RufusSignature.isValid(signedBSS, signature: signedBSSSig.prefix(255)))
    }

    @Test func readSignedFile() throws {
        let dir = NSTemporaryDirectory() + "macrufus-sig-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try signedBSS.write(to: URL(fileURLWithPath: dir + "/ldlinux.bss"))
        #expect(RufusSignature.readSignedFile(dir + "/ldlinux.bss") == nil)   // no .sig
        try signedBSSSig.write(to: URL(fileURLWithPath: dir + "/ldlinux.bss.sig"))
        #expect(RufusSignature.readSignedFile(dir + "/ldlinux.bss") == signedBSS)
    }

    /// The download directory is the user's: a symbolic link, a FIFO (which would block the reader) or an
    /// oversized .sig is never read
    @Test func readSignedFileRefusesWhatIsNotAPlainFile() throws {
        let dir = NSTemporaryDirectory() + "macrufus-sig-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try signedBSS.write(to: URL(fileURLWithPath: dir + "/real.bss"))
        try signedBSSSig.write(to: URL(fileURLWithPath: dir + "/real.bss.sig"))
        try FileManager.default.createSymbolicLink(atPath: dir + "/link.bss", withDestinationPath: dir + "/real.bss")
        try signedBSSSig.write(to: URL(fileURLWithPath: dir + "/link.bss.sig"))
        var log: [String] = []
        #expect(RufusSignature.readSignedFile(dir + "/link.bss", log: { log.append($0) }) == nil)
        #expect(log.last?.contains("is invalid") == true)
        #expect(mkfifo(dir + "/fifo.bss", 0o600) == 0)
        try signedBSSSig.write(to: URL(fileURLWithPath: dir + "/fifo.bss.sig"))
        #expect(RufusSignature.readSignedFile(dir + "/fifo.bss") == nil)
        #expect(mkfifo(dir + "/fifo2.bss.sig", 0o600) == 0)
        try signedBSS.write(to: URL(fileURLWithPath: dir + "/fifo2.bss"))
        #expect(RufusSignature.readSignedFile(dir + "/fifo2.bss") == nil)
        try (signedBSSSig + Data([0])).write(to: URL(fileURLWithPath: dir + "/real.bss.sig"))
        #expect(RufusSignature.readSignedFile(dir + "/real.bss") == nil)
        // RegularFile: a size cap, and errno for what it refuses
        #expect(RegularFile.read(dir + "/real.bss", maxSize: signedBSS.count) == signedBSS)
        #expect(RegularFile.read(dir + "/real.bss", maxSize: signedBSS.count - 1) == nil)
        #expect(RegularFile.open(dir + "/fifo.bss") == -1 && errno == EFTYPE)
        #expect(RegularFile.open(dir + "/link.bss") == -1 && errno == ELOOP)
        let fd = RegularFile.open(dir + "/link.bss", followLinks: true)
        #expect(fd >= 0)
        close(fd)
    }
}

@Suite struct BootVersions {
    @Test func embeddedSyslinuxVersions() throws {
        for (i, v) in [4, 6].enumerated() {
            let d = try Data(contentsOf: repo.appendingPathComponent("Resources/syslinux/ldlinux_v\(v).sys"))
            let (version, ext) = RufusParser.syslinuxVersion(d)
            #expect(version == EmbeddedBootVersions.syslinux[i])
            #expect(String(format: "%d.%02d", Int(version >> 8), Int(version & 0xff)) == EmbeddedBootVersions.syslinuxStr[i])
            #expect(ext == EmbeddedBootVersions.syslinuxExt[i])
        }
    }

    @Test func grubVersionHeaders() throws {
        let g4 = try String(contentsOf: repo.appendingPathComponent("Resources/grub/readme.txt"), encoding: .utf8)
        #expect(g4.contains(EmbeddedBootVersions.grub4dos))
        let g2 = try String(contentsOf: repo.appendingPathComponent("Resources/grub2/readme.txt"), encoding: .utf8)
        #expect(g2.contains("grub-\(EmbeddedBootVersions.grub2).tar.xz"))
    }

    /// hash.c IsBufferInDB(): db.h lists these files of Rufus' server, which Rufus also embeds; anything else
    /// (a changed byte, a missing file) gets the ✗
    @Test func hashDB() throws {
        #expect(HashDBData.sha256.count == 100 && RufusHashDB.sha256.count == 100)
        for rel in ["syslinux/ldlinux_v6.sys", "syslinux/ldlinux_v6.bss", "grub2/core.img", "grub/grldr.mbr"] {
            var d = try Data(contentsOf: repo.appendingPathComponent("Resources/" + rel))
            #expect(RufusHashDB.isBufferInDB(d), "\(rel)")
            #expect(RufusHashDB.mark(d) == "✓")
            d[d.count / 2] ^= 1
            #expect(!RufusHashDB.isBufferInDB(d) && RufusHashDB.mark(d) == "✗", "\(rel)")
        }
        #expect(RufusHashDB.mark(nil) == "✗" && RufusHashDB.mark(Data()) == "✗")
    }
}

@Suite struct BootRecordChoice {
    func job(_ bt: BootType, fs: FileSystemType = .fat32, style: PartitionStyle = .mbr, target: TargetType = .bios,
             _ r: ImgReport = ImgReport(), configure: (inout FormatJob) -> Void = { _ in }) -> FormatJob {
        var j = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 8 * GB, mediaName: "x"))
        j.bootType = bt; j.fileSystem = fs; j.partitionStyle = style; j.targetType = target; j.imgReport = r
        configure(&j)
        return j
    }

    @Test func mbrSelection() {
        var sl = ImgReport(); sl.slVersion = 0x0604
        var g2 = ImgReport(); g2.hasGrub2 = 1
        var g4 = ImgReport(); g4.hasGrub4dos = true
        var kos = ImgReport(); kos.hasKolibrios = true
        var win = ImgReport(); win.hasBootmgr = true
        var pe = ImgReport(); pe.winpe = 0x0007
        var both = sl; both.hasGrub2 = 1
        func k(_ j: FormatJob) -> MBRKind { BootRecords.mbrKind(j, report: j.imgReport!) }
        #expect(k(job(.image, style: .gpt, sl)) == .rufusProtective)
        #expect(k(job(.nonBootable)) == .zeroed)
        #expect(k(job(.image, target: .uefi, win)) == .zeroed)
        #expect(k(job(.syslinuxV4)) == .syslinux)
        #expect(k(job(.image, both)) == .syslinux)          // Syslinux before GRUB
        #expect(k(job(.image, g2)) == .grub2)
        #expect(k(job(.grub2)) == .grub2)
        #expect(k(job(.image, g4)) == .grub4dos)
        #expect(k(job(.grub4dos)) == .grub4dos)
        #expect(k(job(.reactos)) == .reactos)
        #expect(k(job(.image, kos)) == .kolibrios)
        #expect(k(job(.image, fs: .ntfs, kos)) == .rufus)   // KolibriOS needs FAT
        #expect(k(job(.image, win)) == .rufus)
        #expect(k(job(.image, win) { $0.useRufusMBR = false }) == .windows7)
        #expect(k(job(.image, pe) { $0.useRufusMBR = false }) == .rufus)   // masquerading
        #expect(k(job(.freedos)) == .rufus)
        #expect(k(job(.msdos) { $0.useRufusMBR = false }) == .windows7)
        // Alt-E dual UEFI/BIOS Windows goes straight to the Windows MBR even with Syslinux present
        var winsl = win; winsl.slVersion = 0x0604
        #expect(k(job(.image, winsl) { $0.allowDualUEFIBIOS = true }) == .rufus)
        #expect(k(job(.image, winsl)) == .syslinux)
    }

    @Test func mbrFlags() {
        var pe = ImgReport(); pe.winpe = 0x0007
        #expect(BootRecords.bootIndicator(job(.freedos), report: ImgReport()) == 0x80)
        #expect(BootRecords.bootIndicator(job(.image, pe), report: pe) == 0x81)
        var minint = pe; minint.usesMinint = true
        #expect(BootRecords.bootIndicator(job(.image, minint), report: minint) == 0x80)
        #expect(BootRecords.bootIndicator(job(.nonBootable), report: ImgReport()) == nil)
        #expect(BootRecords.bootIndicator(job(.image, target: .uefi, pe), report: pe) == nil)
        #expect(BootRecords.fixedPartitionType(0x0b, fs: .fat32) == 0x0c)
        #expect(BootRecords.fixedPartitionType(0x06, fs: .fat16) == 0x0e)
        #expect(BootRecords.fixedPartitionType(0x07, fs: .ntfs) == 0x07)
    }

    @Test func sbrSelection() {
        var g2 = ImgReport(); g2.hasGrub2 = 1
        var g4 = ImgReport(); g4.hasGrub4dos = true
        var sl = g2; sl.slVersion = 0x0603
        var both = g4; both.hasGrub2 = 1
        func k(_ j: FormatJob) -> SBRKind { BootRecords.sbrKind(j, report: j.imgReport!) }
        #expect(k(job(.image, g2)) == .grub2)
        #expect(k(job(.image, g4)) == .grub4dos)
        #expect(k(job(.image, both)) == .grub2)
        #expect(k(job(.image, sl)) == .none)
        #expect(k(job(.grub2)) == .grub2)
        #expect(k(job(.grub4dos)) == .grub4dos)
        #expect(k(job(.freedos)) == .none)
        #expect(k(job(.freedos, style: .gpt)) == .protectiveMessage)
        #expect(k(job(.nonBootable, style: .gpt)) == .none)
    }

    @Test func pbrSelection() throws {
        var kos = ImgReport(); kos.hasKolibrios = true
        var win = ImgReport(); win.hasBootmgr = true
        var pe = ImgReport(); pe.winpe = 0x0007
        func k(_ j: FormatJob) throws -> PBRKind { try BootRecords.pbrKind(j, report: j.imgReport!, fs: j.fileSystem) }
        #expect(try k(job(.freedos, fs: .fat16)) == .fat16FreeDOS)
        #expect(try k(job(.reactos, fs: .fat16)) == .fat16ReactOS)
        #expect(throws: BootRecordError.self) { try k(job(.image, fs: .fat16, kos)) }
        #expect(try k(job(.msdos, fs: .fat16)) == .fat16)
        #expect(try k(job(.freedos)) == .fat32FreeDOS)
        #expect(try k(job(.reactos)) == .fat32ReactOS)
        #expect(try k(job(.image, kos)) == .fat32KolibriOS)
        #expect(try k(job(.image, win)) == .fat32PE)
        var efiOnly = ImgReport(); efiOnly.hasBootmgrEFI = true          // HAS_BOOTMGR() (format.c:1038)
        #expect(try k(job(.image, efiOnly)) == .fat32PE)
        #expect(try k(job(.image, pe)) == .fat32NT)
        #expect(try k(job(.msdos)) == .fat32)
        #expect(try k(job(.image, fs: .ntfs, win)) == .ntfs)
        #expect(try k(job(.image, fs: .ext3, win)) == PBRKind.none)
        #expect(throws: BootRecordError.self) { try k(job(.image, fs: .exfat, win)) }
        #expect(BootRecords.pbrBootName(job(.image, kos), report: kos) == "KolibriOS")
    }

    @Test func syslinuxUsesV5() {
        var sl = ImgReport(); sl.slVersion = 0x0604
        var ros = ImgReport(); ros.reactosPath = "/loader/setupldr.sys"
        #expect(BootRecords.syslinuxUsesV5(job(.image, ros), report: ros) == false)
        #expect(BootRecords.syslinuxUsesV5(job(.image, sl), report: sl) == true)
    }
}

nonisolated(unsafe) private var msSysLines: [String] = []

// Serialized: the tests set ms-sys' global log and cancel hooks
@Suite(.serialized) struct MsSysBytes {
    /// WriteFileWithRetry() stops on ErrorStatus == ERROR_CANCELLED, before the first try too: nothing is written,
    /// write_sectors() logs its failure.
    @Test func writeSectorsCancelled() throws {
        let disk = ScratchDisk(size: 4096)
        let saved = (ms_sys_log, ms_sys_cancelled)
        msSysLines = []
        ms_sys_log = { m in if let m { msSysLines.append(String(cString: m)) } }
        ms_sys_cancelled = { 1 }
        defer { (ms_sys_log, ms_sys_cancelled) = saved }
        let r = [UInt8](repeating: 0xAA, count: 1024).withUnsafeBytes {
            write_sectors(UnsafeMutableRawPointer(bitPattern: Int(disk.fd)), 512, 1, 2, $0.baseAddress)
        }
        let err = String(cString: strerror(ECANCELED))
        #expect(r == -1 && disk.data.allSatisfy { $0 == 0 })
        #expect(msSysLines == ["write_sectors: Write error \(err)", "  StartSector: 0x00000001, nSectors: 0x2, SectorSize: 0x200"])
    }

    /// write_sectors() through WriteFileWithRetry() (stdio.c): WRITE_RETRIES tries of the whole buffer, 5 s apart,
    /// with Rufus' log lines (takes 15 s).
    @Test func writeSectorsRetries() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        let p = dir.appendingPathComponent("ro.img").path
        FileManager.default.createFile(atPath: p, contents: Data(count: 4096))
        let fd = open(p, O_RDONLY)
        defer { close(fd) }
        let saved = ms_sys_log
        msSysLines = []
        ms_sys_log = { m in if let m { msSysLines.append(String(cString: m)) } }
        defer { ms_sys_log = saved }
        let start = Date()
        let r = [UInt8](repeating: 0, count: 1024).withUnsafeBytes {
            write_sectors(UnsafeMutableRawPointer(bitPattern: Int(fd)), 512, 1, 2, $0.baseAddress)
        }
        let err = String(cString: strerror(EBADF))
        #expect(r == -1 && Date().timeIntervalSince(start) >= 15)
        var expected: [String] = Array(repeating: ["Write error \(err)", "Retrying in 5 seconds..."], count: 3).flatMap { $0 }
        expected += ["Write error \(err)", "write_sectors: Write error \(err)",
                     "  StartSector: 0x00000001, nSectors: 0x2, SectorSize: 0x200"]
        #expect(msSysLines == expected)
    }

    /// write_*_mbr() write exactly the ms-sys arrays and the 0x55AA marker, nothing else.
    @Test func mbrWriters() throws {
        let cases: [(String, (UnsafeMutablePointer<FILE>) -> Int32)] = [
            ("mbr_rufus.h", write_rufus_mbr), ("mbr_win7.h", write_win7_mbr), ("mbr_syslinux.h", write_syslinux_mbr),
            ("mbr_grub2.h", write_grub2_mbr), ("mbr_grub.h", write_grub4dos_mbr), ("mbr_reactos.h", write_reactos_mbr),
            ("mbr_kolibri.h", write_kolibrios_mbr), ("mbr_msg_rufus.h", write_rufus_msg_mbr), ("mbr_zero.h", write_zero_mbr),
        ]
        for (h, w) in cases {
            let d = ScratchDisk(size: 4096) { $0.replaceSubrange(0x1b8..<0x200, with: [UInt8](repeating: 0xA5, count: 0x48)) }
            #expect(d.call(w) == 1)
            let a = try msSysArray(h)
            let out = d.data
            #expect(Array(out[0..<a.count]) == a, "\(h)")
            #expect(out[510] == 0x55 && out[511] == 0xAA)
            // The partition table is never touched (only mbr_zero reaches into the disk signature)
            #expect(Array(out[0x1be..<0x1fe]) == [UInt8](repeating: 0xA5, count: 0x40), "\(h)")
        }
    }

    /// write_ntfs_br(): 0x00..0x0A (jump + OEM id) and 0x54..0x1FF from br_ntfs_*.h, the BPB in between untouched.
    @Test func ntfsPBR() throws {
        let d = ScratchDisk(size: 16 * 512) { b in
            b.replaceSubrange(0..<11, with: [0xEB, 0x52, 0x90] + Array("NTFS    ".utf8))
            for i in 11..<0x54 { b[i] = UInt8(i) }
        }
        #expect(d.call(is_ntfs_fs) == 1)
        #expect(d.call(write_ntfs_br) == 1)
        let out = d.data
        let a0 = try msSysArray("br_ntfs_0x0.h"), a54 = try msSysArray("br_ntfs_0x54.h")
        #expect(Array(out[0..<a0.count]) == a0)
        #expect(Array(out[0x54..<0x54 + a54.count]) == a54)
        let bpb: [UInt8] = (11..<0x54).map { UInt8($0) }
        #expect(Array(out[11..<0x54]) == bpb)
        #expect(a54.count > 0x1fe - 0x54)   // the NTFS boot code continues past the first sector
        #expect(d.call(is_ntfs_fs) == 1)
    }

    /// write_fat_32_pe_br() + the drive id, primary then backup (offset 6 sectors), as WritePBR() does.
    @Test func fat32PEPBR() throws {
        let d = ScratchDisk(size: 32 * 512) { b in
            for base in [0, 6 * 512] { b.replaceSubrange(base + 0x52..<base + 0x5a, with: Array("FAT32   ".utf8)) }
        }
        for i in 0..<2 {
            #expect(d.call(offset: UInt64(i * 6 * 512), is_fat_32_fs) == 1)
            #expect(d.call(offset: UInt64(i * 6 * 512)) { write_fat_32_pe_br($0, 0) } == 1)
            #expect(d.call(offset: UInt64(i * 6 * 512), write_partition_physical_disk_drive_id_fat32) == 1)
        }
        let out = d.data
        let a0 = try msSysArray("br_fat32_0x0.h"), a52 = try msSysArray("br_fat32pe_0x52.h")
        let a3f0 = try msSysArray("br_fat32pe_0x3f0.h"), a1800 = try msSysArray("br_fat32pe_0x1800.h")
        for base in [0, 6 * 512] {
            #expect(Array(out[base..<base + a0.count]) == a0)
            #expect(Array(out[base + 0x47..<base + 0x52]) == Array("NO NAME    ".utf8))
            #expect(Array(out[base + 0x52..<base + 0x52 + a52.count]) == a52)
            #expect(Array(out[base + 0x3f0..<base + 0x3f0 + a3f0.count]) == a3f0)
            #expect(Array(out[base + 0x1800..<base + 0x1800 + a1800.count]) == a1800)
            #expect(out[base + 0x40] == 0x80)
        }
    }

    @Test func fat16FreeDOSPBR() throws {
        let d = ScratchDisk(size: 4 * 512) { b in b.replaceSubrange(0x36..<0x3e, with: Array("FAT16   ".utf8)) }
        #expect(d.call(is_fat_16_fs) == 1)
        #expect(d.call { write_fat_16_fd_br($0, 0) } == 1)
        #expect(d.call(write_partition_physical_disk_drive_id_fat16) == 1)
        let a3e = try msSysArray("br_fat16fd_0x3e.h")
        #expect(Array(d.data[0x3e..<0x3e + a3e.count]) == a3e)
        #expect(d.data[0x24] == 0x80)
    }
}

@Suite struct BootDownloadPlan {
    @Test func grub2Candidates() {
        #expect(BootDownloads.grub2CandidateURLs("2.06-13+deb12u1") == [
            "https://rufus.ie/files/grub-2.06-13+deb12u1/core.img",
            "https://rufus.ie/files/grub-2.06/core.img",
            "https://rufus.ie/files/grub-2/core.img",
        ])
        #expect(BootDownloads.grub2CandidateURLs("2.12") == ["https://rufus.ie/files/grub-2.12/core.img", "https://rufus.ie/files/grub-2/core.img"])
    }

    @Test func requiredLists() {
        let dir = NSTemporaryDirectory() + "macrufus-dl-\(UUID().uuidString)"
        var j = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 8 * GB, mediaName: "x"))
        j.bootType = .image
        var r = ImgReport(); r.hasGrub2 = 1; r.grub2Version = "2.06"; r.slVersion = 0x0603; r.slVersionStr = "6.03"
        j.imgReport = r
        let l = BootDownloads.required(for: j, downloadDir: dir)
        #expect(l.map(\.fileName) == ["grub-2.06/core.img", "syslinux-6.03/ldlinux.sys", "syslinux-6.03/ldlinux.bss"])
        #expect(l.map(\.url) == ["https://rufus.ie/files/grub-2.06/core.img", "https://rufus.ie/files/syslinux-6.03/ldlinux.sys",
                                 "https://rufus.ie/files/syslinux-6.03/ldlinux.bss"])
        #expect(l[0].promptTextID == "MSG_116" && l[0].promptArgs == ["2.06", "2.16"])
        #expect(l[1].promptTextID == "MSG_114" && l[1].promptArgs == ["6.03", "", "6.04", "/pre1"])
        // The embedded versions need nothing; GPT and UEFI targets skip the BIOS boot files
        r.grub2Version = "2.16"; r.slVersion = 0x0604; r.slVersionStr = "6.04"; r.slVersionExt = "/pre1"; j.imgReport = r
        #expect(BootDownloads.required(for: j, downloadDir: dir).isEmpty)
        r.grub2Version = "2.06"; j.imgReport = r; j.targetType = .uefi
        #expect(BootDownloads.required(for: j, downloadDir: dir).isEmpty)
        j.targetType = .bios; j.partitionStyle = .gpt
        #expect(BootDownloads.required(for: j, downloadDir: dir).isEmpty)
        j.partitionStyle = .mbr
        // Syslinux 4 ISOs: the old menu.c32 / vesamenu.c32 replacements
        r = ImgReport(); r.slVersion = 0x0403; r.slVersionStr = "4.03"; r.hasOldC32 = [true, true]; j.imgReport = r
        #expect(BootDownloads.required(for: j, downloadDir: dir).map(\.url) == ["https://rufus.ie/files/syslinux-4.07/menu.c32",
                                                                                 "https://rufus.ie/files/syslinux-4.07/vesamenu.c32"])
        j.bootType = .syslinuxV6
        #expect(BootDownloads.required(for: j, downloadDir: dir).map(\.url) == ["https://rufus.ie/files/syslinux-6.04/ldlinux.c32"])
        j.bootType = .grub4dos
        #expect(BootDownloads.required(for: j, downloadDir: dir).map(\.url) == ["https://rufus.ie/files/grub4dos-0.4.6a/grldr"])
        j.bootType = .msdos
        #expect(BootDownloads.required(for: j, downloadDir: dir).map(\.url) == [BootDownloads.diskcopyURL])
        j.bootType = .freedos
        #expect(BootDownloads.required(for: j, downloadDir: dir).isEmpty)
    }

    /// BootCheckThread's Syslinux v5+ flow: one prompt for both files, 404 on the extended version → main version,
    /// files duplicated under the extended path.
    @Test func syslinuxExtendedFallback() throws {
        final class UI: BootCheckUI {
            var prompts: [String] = [], urls: [String] = []
            let serve: Set<String>
            init(serve: Set<String>) { self.serve = serve }
            func notification(buttons: String, icon: String, titleID: String, titleArgs: [String], textID: String, textArgs: [String]) -> String {
                prompts.append(textID); return "yes"
            }
            func printInfo(_ id: String, _ args: [String]) {}
            func log(_ s: String) {}
            func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?) {
                urls.append(url)
                // Any served name gets the signed ldlinux.bss bytes (the signature covers the content, not the name)
                if serve.contains(url) { return (200, signedBSS) }
                if url.hasSuffix(".sig"), serve.contains(String(url.dropLast(4))) { return (200, signedBSSSig) }
                return (404, nil)
            }
        }
        let dir = NSTemporaryDirectory() + "macrufus-dl-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var j = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 8 * GB, mediaName: "x"))
        j.bootType = .image
        var r = ImgReport(); r.slVersion = 0x0603; r.slVersionStr = "6.03"; r.slVersionExt = "/2014-10-06"; j.imgReport = r
        // Nothing on the server and 6.03 is not the embedded version: download error
        let ui = UI(serve: [])
        #expect(BootDownloads.check(job: j, downloadDir: dir, ui: ui) == .downloadError)
        #expect(ui.prompts == ["MSG_114"])
        #expect(ui.urls == ["https://rufus.ie/files/syslinux-6.03/2014-10-06/ldlinux.sys",
                            "https://rufus.ie/files/syslinux-6.03/ldlinux.sys"])
        // Only the main version exists: one prompt, both files fetched from there and duplicated under the extended path
        let ui2 = UI(serve: ["https://rufus.ie/files/syslinux-6.03/ldlinux.sys", "https://rufus.ie/files/syslinux-6.03/ldlinux.bss"])
        #expect(BootDownloads.check(job: j, downloadDir: dir, ui: ui2) == .proceed)
        #expect(ui2.prompts == ["MSG_114"])
        for rel in ["syslinux-6.03/2014-10-06/ldlinux.sys", "syslinux-6.03/2014-10-06/ldlinux.bss", "syslinux-6.03/ldlinux.sys"] {
            #expect(RufusSignature.readSignedFile(dir + "/" + rel) == signedBSS, "\(rel)")
        }
        // A second START reuses them without asking
        let ui3 = UI(serve: [])
        #expect(BootDownloads.check(job: j, downloadDir: dir, ui: ui3) == .proceed)
        #expect(ui3.prompts.isEmpty && ui3.urls.isEmpty)
        #expect(BootDownloads.required(for: j, downloadDir: dir).isEmpty)
    }
}

@Suite struct DOSLocales {
    @Test func keyboardFromKBID() {
        #expect(DOSLocale.keyboard(kbid: 0x0000040e, systemLangID: 0x09) == "hu")
        #expect(DOSLocale.keyboard(kbid: 0x00000407, systemLangID: 0x09) == "gr")
        #expect(DOSLocale.keyboard(kbid: 0x00000807, systemLangID: 0x09) == "sg")
        #expect(DOSLocale.keyboard(kbid: 0x00010409, systemLangID: 0x09) == "dv")
        // pass 2: unknown KLID, matched through its primary language
        #expect(DOSLocale.keyboard(kbid: 0x00ff040e, systemLangID: 0x09) == "hu")
        // pass 3: the system language
        #expect(DOSLocale.keyboard(kbid: 0x0000047f, systemLangID: 0x0e) == "hu")
        #expect(DOSLocale.keyboard(kbid: 0x0000047f, systemLangID: 0x7f) == "us")
    }

    @Test func freeDOSHungarian() {
        let f = DOSLocale.files(keyboard: "hu", codePage: 852, freeDOS: true)
        #expect(f.map(\.name) == ["CONFIG.SYS", "AUTOEXEC.BAT"])
        let cfg = String(decoding: f[0].data, as: UTF8.self)
        #expect(f[0].data.contains(0xCD) && !cfg.contains("\n\n"))
        #expect(cfg.hasPrefix("!MENUCOLOR=7,0\r\nMENU\r\nMENU   FreeDOS Language Selection Menu\r\nMENU   "))
        #expect(cfg.hasSuffix("\r\nMENU\r\nMENUDEFAULT=1,5\r\nMENU 1) Use Hungarian keyboard with Central-European codepage [852]\r\n" +
                              "MENU 2) Use US-English keyboard with US-English codepage [437]\r\nMENU\r\n12?\r\n"))
        #expect(String(decoding: f[1].data, as: UTF8.self) ==
            "@echo off\r\nset PATH=.;\\;\\LOCALE\r\ndisplay con=(ega,,1)\r\nGOTO %CONFIG%\r\n:1\r\n" +
            "mode con codepage prepare=((852) \\locale\\ega.cpx) > NUL\r\nmode con codepage select=852 > NUL\r\n" +
            "keyb hu,,\\locale\\keyboard.sys\r\n:2\r\n")
    }

    @Test func fallbacks() {
        // US/437: only AUTOEXEC.BAT
        let us = DOSLocale.files(keyboard: "us", codePage: 437, freeDOS: true)
        #expect(us.map(\.name) == ["AUTOEXEC.BAT"])
        #expect(String(decoding: us[0].data, as: UTF8.self) ==
            "@echo off\r\nset PATH=.;\\;\\LOCALE\r\necho Using US-English keyboard with US-English codepage [437]\r\n")
        // FreeDOS upgrades 850 to 858; an OEM codepage without EGA file takes the keyboard driver's default
        #expect(DOSLocale.choose(keyboard: "gr", oemCodePage: 850, freeDOS: true).codePage == 858)
        #expect(DOSLocale.choose(keyboard: "gr", oemCodePage: 850, freeDOS: false).codePage == 850)
        let c = DOSLocale.choose(keyboard: "ru", oemCodePage: 1, freeDOS: true)
        #expect(c.codePage == 850 && c.driver == "keybrd2.sys" && c.ega == "ega.cpx")
        // Unsupported keyboard for MS-DOS falls back to "us"
        #expect(DOSLocale.choose(keyboard: "dv", oemCodePage: 437, freeDOS: false).keyboard == "us")
        let ms = DOSLocale.files(keyboard: "hu", codePage: 852, freeDOS: false)
        #expect(String(decoding: ms[0].data, as: UTF8.self) ==
            "[MENU]\r\nMENUDEFAULT=1,5\r\nMENUITEM=1, Use Hungarian keyboard with Central-European codepage [852]\r\n" +
            "MENUITEM=2, Use US-English keyboard with US-English codepage [437]\r\n[1]\r\ndevice=\\locale\\display.sys con=(ega,,1)\r\n[2]\r\n")
    }

    @Test func macInputs() {
        let hu = DOSLocale.inputs(sourceID: "com.apple.keylayout.Hungarian", sourceLanguages: ["hu"], locale: "hu-HU", region: "HU")
        #expect(DOSLocale.keyboard(kbid: hu.kbid, systemLangID: hu.systemLangID) == "hu")
        #expect(hu.oemCodePage == 852)
        let us = DOSLocale.inputs(sourceID: "com.apple.keylayout.ABC", sourceLanguages: ["en"], locale: "en-US", region: "US")
        #expect(DOSLocale.keyboard(kbid: us.kbid, systemLangID: us.systemLangID) == "us" && us.oemCodePage == 437)
        let de = DOSLocale.inputs(sourceID: "com.apple.keylayout.German", sourceLanguages: ["de"], locale: "de-DE", region: "DE")
        #expect(DOSLocale.keyboard(kbid: de.kbid, systemLangID: de.systemLangID) == "gr" && de.oemCodePage == 850)
        // An input method with no table entry: its language
        let ja = DOSLocale.inputs(sourceID: "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese", sourceLanguages: ["ja"], locale: "ja-JP", region: "JP")
        #expect(DOSLocale.keyboard(kbid: ja.kbid, systemLangID: ja.systemLangID) == "jp" && ja.oemCodePage == 932)
    }
}
