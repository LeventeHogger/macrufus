import Foundation
import RufusCore
import CMsSys

/// The BootComponent: format.c WriteMBR/WriteSBR/WritePBR, syslinux.c InstallSyslinux,
/// dos.c ExtractDOS (+ dos_locale.c SetDOSLocale), the Grub4DOS grldr copy and icon.c SetAutorun.
final class RufusBoot: BootComponent {
    let resources: URL
    /// Used by installSyslinux() to write ldlinux.sys (and ldlinux.c32 / the ReactOS files) through the file
    /// system, as Rufus does through the drive letter, before mapping its sectors on the raw partition.
    var fs: FileSystemComponent?

    init(resources: URL = Paths.resources, fs: FileSystemComponent? = nil) {
        self.resources = resources
        self.fs = fs
    }

    func files(_ ctx: FormatContext) -> BootFiles {
        BootFiles(resources: resources, downloadDir: ctx.job.downloadDir, owner: Invoker.owner(ctx.job), log: { ctx.e.log($0) })
    }

    // MARK: - WriteMBR()

    func writeMBR(_ ctx: FormatContext, dev: RawDevice) throws {
        let job = ctx.job, r = ctx.report, e = ctx.e
        BootCLog.install { e.log($0) }
        let ss = dev.sectorSize
        guard ss >= 512 else { throw RufusFailure(RufusError.rufus(RufusError.writeFault), "sector size") }
        let t = MsSysTarget(fd: dev.fd)
        let kind = BootRecords.mbrKind(job, report: r)

        if job.partitionStyle == .gpt {
            // Add a notice with a protective MBR
            e.log("Using Rufus protective MBR")
            guard t.call(sectorSize: ss, { write_rufus_msg_mbr($0) }) else { throw writeFault("MBR") }
            return
        }

        // FormatEx rewrites the MBR and removes the LBA attribute of FAT16 and FAT32 partitions - we need to
        // correct this in the MBR
        var buffer: Data
        do { buffer = try dev.read(at: 0, count: Int(ss)) } catch {
            e.log("Could not read MBR")
            throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
        }
        switch job.fileSystem {
        case .fat16:
            if buffer[0x1c2] == 0x0e {
                e.log("Partition is already FAT16 LBA...")
            } else if buffer[0x1c2] != 0x04 && buffer[0x1c2] != 0x06 {
                e.log(String(format: "WARNING: converting a non FAT16 partition to FAT16 LBA: FS type=0x%02x", buffer[0x1c2]))
            }
        case .fat32:
            if buffer[0x1c2] == 0x0c {
                e.log("Partition is already FAT32 LBA...")
            } else if buffer[0x1c2] != 0x0b {
                e.log(String(format: "WARNING: converting a non FAT32 partition to FAT32 LBA: FS type=0x%02x", buffer[0x1c2]))
            }
        default: break
        }
        buffer[0x1c2] = BootRecords.fixedPartitionType(buffer[0x1c2], fs: job.fileSystem)
        if let b = BootRecords.bootIndicator(job, report: r) {
            // Set first partition bootable or masquerade as second disk
            buffer[0x1be] = b
            e.log(String(format: "Set bootable USB partition as 0x%02X", b))
        }
        // MacRufus deviation: write_sectors() returns -1 on error, which format.c's !write_sectors() test misses; the
        // port stops at the failed write
        do { try dev.writeSectors(buffer, at: 0, sectorSize: ss) } catch {
            e.log("Could not write MBR")
            throw writeFault("\(error)")
        }

        e.log("Using \(kind.rawValue) MBR")
        let ok: Bool
        switch kind {
        case .rufusProtective: ok = t.call(sectorSize: ss) { write_rufus_msg_mbr($0) }
        case .zeroed: ok = t.call(sectorSize: ss) { write_zero_mbr($0) }
        case .syslinux: ok = t.call(sectorSize: ss) { write_syslinux_mbr($0) }
        case .grub2: ok = t.call(sectorSize: ss) { write_grub2_mbr($0) }
        case .grub4dos: ok = t.call(sectorSize: ss) { write_grub4dos_mbr($0) }
        case .reactos: ok = t.call(sectorSize: ss) { write_reactos_mbr($0) }
        case .kolibrios: ok = t.call(sectorSize: ss) { write_kolibrios_mbr($0) }
        case .rufus: ok = t.call(sectorSize: ss) { write_rufus_mbr($0) }
        case .windows7: ok = t.call(sectorSize: ss) { write_win7_mbr($0) }
        }
        guard ok else { throw writeFault("MBR") }
    }

    // MARK: - WriteSBR()

    func writeSBR(_ ctx: FormatContext, dev: RawDevice) throws {
        let job = ctx.job, r = ctx.report, e = ctx.e
        BootCLog.install { e.log($0) }
        var brSize: UInt64 = 0x200
        let buf: Data
        let kind = BootRecords.sbrKind(job, report: r)
        switch kind {
        case .grub4dos:
            e.log("Writing Grub4Dos SBR")
            let g = try? files(ctx).embedded("grub/grldr.mbr")
            guard let g, g.count > Int(brSize) else {
                e.log("grldr.mbr is either not present or too small")
                throw writeFault("grldr.mbr")
            }
            buf = g.subdata(in: Int(brSize)..<g.count)
        case .grub2:
            if let d = files(ctx).grub2Core(job, r) {
                e.log("Writing Grub 2.0 SBR (from download) \(RufusHashDB.mark(d))")
                buf = d
            } else {
                e.log("Writing Grub 2.0 SBR (from embedded)")
                guard let d = try? files(ctx).embedded("grub2/core.img") else {
                    e.log("Could not access core.img")
                    throw writeFault("core.img")
                }
                buf = d
            }
        case .protectiveMessage:
            // MacRufus deviation: Rufus writes the message at 17 KB on any drive, but with 4096-byte sectors the
            // primary GPT's entries run from 8 KB to 24 KB and the message would corrupt them (their CRC no
            // longer matches); it is only written where the 34 reserved sectors are 512 bytes
            guard dev.sectorSize == 512 else { return }
            e.log("Writing protective message SBR")
            brSize = 17 * KB   // 34 sectors are reserved for protective MBR + primary GPT
            guard let d = try? files(ctx).embedded("mbr/msg.txt") else {
                e.log("Could not access message")
                throw writeFault("msg.txt")
            }
            buf = d
        case .none:
            // No need to write secondary block
            return
        }
        // Ensure that we have sufficient space for the SBR
        let maxSize = ctx.plan?.partitions.first?.offset ?? 0
        if brSize + UInt64(buf.count) > maxSize {
            e.log("  SBR size is too large - You may need to uncheck 'Add fixes for old BIOSes'.")
            throw writeFault("SBR size")
        }
        guard MsSysTarget(fd: dev.fd).writeData(brSize, buf, sectorSize: dev.sectorSize) else { throw writeFault("SBR") }
    }

    // MARK: - WritePBR()

    func writePBR(_ ctx: FormatContext, partitionDevice: String) throws {
        let job = ctx.job, r = ctx.report, e = ctx.e
        BootCLog.install { e.log($0) }
        let node = try RawNode(partitionDevice, write: true)
        let ss = ctx.sectorSize
        var t = MsSysTarget(fd: node.fd)
        let name = BootRecords.pbrBootName(job, report: r)
        let fail = { () -> RufusFailure in RufusFailure(RufusError.rufus(RufusError.writeFault), "PBR") }

        switch job.fileSystem {
        case .fat16:
            e.log("Using \(name) FAT16 partition boot record")
            guard t.call(sectorSize: ss, { is_fat_16_fs($0) }) else {
                e.log("New volume does not have a FAT16 boot sector - aborting")
                throw fail()
            }
            e.log("Confirmed new volume has a FAT16 boot sector")
            let kind: PBRKind
            do { kind = try BootRecords.pbrKind(job, report: r, fs: .fat16) } catch { e.log("\(error)"); throw fail() }
            let ok: Bool
            switch kind {
            case .fat16FreeDOS: ok = t.call(sectorSize: ss) { write_fat_16_fd_br($0, 0) }
            case .fat16ReactOS: ok = t.call(sectorSize: ss) { write_fat_16_ros_br($0, 0) }
            default: ok = t.call(sectorSize: ss) { write_fat_16_br($0, 0) }
            }
            // Disk Drive ID needs to be corrected on XP
            guard ok, t.call(sectorSize: ss, { write_partition_physical_disk_drive_id_fat16($0) }) else { throw fail() }
        case .fat32:
            e.log("Using \(name) FAT32 partition boot record")
            let kind = try BootRecords.pbrKind(job, report: r, fs: .fat32)
            var i = 0
            while i < 2 {
                let which = i == 1 ? "secondary" : "primary"
                if !t.call(sectorSize: ss, { is_fat_32_fs($0) }) {
                    e.log("New volume does not have a \(which) FAT32 boot sector - aborting")
                    break
                }
                e.log("Confirmed new volume has a \(which) FAT32 boot sector")
                e.log("Setting \(which) FAT32 boot sector for boot...")
                let ok: Bool
                switch kind {
                case .fat32FreeDOS: ok = t.call(sectorSize: ss) { write_fat_32_fd_br($0, 0) }
                case .fat32ReactOS: ok = t.call(sectorSize: ss) { write_fat_32_ros_br($0, 0) }
                case .fat32KolibriOS: ok = t.call(sectorSize: ss) { write_fat_32_kos_br($0, 0) }
                case .fat32PE: ok = t.call(sectorSize: ss) { write_fat_32_pe_br($0, 0) }
                case .fat32NT: ok = t.call(sectorSize: ss) { write_fat_32_nt_br($0, 0) }
                default: ok = t.call(sectorSize: ss) { write_fat_32_br($0, 0) }
                }
                if !ok { break }
                // Disk Drive ID needs to be corrected on XP
                if !t.call(sectorSize: ss, { write_partition_physical_disk_drive_id_fat32($0) }) { break }
                t.offset += 6 * ss
                i += 1
            }
            // A boot sector that could not be written is a failure (format.c:1052-1053)
            if i < 2 { throw fail() }
        case .ntfs:
            e.log("Using \(name) NTFS partition boot record")
            guard t.call(sectorSize: ss, { is_ntfs_fs($0) }) else {
                e.log("New volume does not have an NTFS boot sector - aborting")
                throw fail()
            }
            e.log("Confirmed new volume has an NTFS boot sector")
            guard t.call(sectorSize: ss, { write_ntfs_br($0) }) else { throw fail() }
            // Note: NTFS requires a full remount after writing the PBR (FormatThread remounts afterwards)
        case .ext2, .ext3, .ext4:
            return
        default:
            e.log("Unsupported FS for FS BR processing - aborting")
            throw fail()
        }
    }

    // MARK: - Grub4DOS (FormatThread)

    func installGrub4DOS(_ ctx: FormatContext) throws {
        let e = ctx.e
        let rel = BootDownloads.grldrPath
        let f = files(ctx)
        guard let v = ctx.volume else { throw IOErr("No volume for Grub4DOS") }
        // IsFileInDB(): ✗ also when the file is missing or unreadable
        let d = f.downloaded(rel)
        e.log("Installing: grldr (Grub4DOS loader) \(RufusHashDB.mark(d))")
        // copy_signed_file()
        guard let d else {
            e.log("Failed to copy file: \(f.downloadedPath(rel))")
            return
        }
        do { try writeFile(v, "grldr", d) } catch { e.log("Failed to copy file: \(error)") }
    }

    // MARK: - SetAutorun() (icon.c)

    /// The text Rufus takes from its main dialog title (GetWindowTextW(hMainDialog)) for "; Created by …": the title
    /// of the non-portable Rufus whose version MacRufus ports, so that the file is the one Rufus writes.
    static let creator = "Rufus \(RufusBaseVersion.string)"

    func setAutorun(_ ctx: FormatContext) throws {
        let e = ctx.e
        guard let v = ctx.volume else { throw IOErr("No volume for autorun.inf") }
        // If there's an existing autorun, don't overwrite
        if v.exists("autorun.inf") {
            e.log("autorun.inf already exists - keeping it")
            return
        }
        // "w, ccs=UTF-16LE": BOM + text mode (CRLF)
        let text = "; Created by \(Self.creator)\r\n; https://rufus.ie\r\n[autorun]\r\nicon  = autorun.ico\r\nlabel = \(ctx.job.label)\r\n"
        var d = Data([0xFF, 0xFE])
        d.append(text.data(using: .utf16LittleEndian)!)
        // fclose() writes the stream's buffer in one go, to a file created without a size
        do { try writeFile(v, "autorun.inf", [d]) } catch {
            e.log("Unable to create autorun.inf")
            return
        }
        e.log("Created: autorun.inf")
        // .inf -> .ico: ExtractAppIcon() writes the icon directory, then each entry (12 bytes and the 4-byte
        // offset), then each image, one WriteFile() each; exFAT allocates a growing file in steps, so the calls matter
        guard let ico = try? files(ctx).embedded("autorun.ico") else { return }
        do {
            try writeFile(v, "autorun.ico", Self.iconWrites(ico))
            e.log("Created: autorun.ico")
        } catch {
            e.log("Unable to create icon 'autorun.ico': \(error).")
        }
    }

    // MARK: - helpers

    func writeFile(_ v: VolumeWriter, _ rel: String, _ data: Data) throws {
        let f = try v.createFile(rel, size: UInt64(data.count))
        try data.withUnsafeBytes { try f.write($0) }
        try f.close()
    }

    /// CreateFile() without a size, then one WriteFile() per part.
    func writeFile(_ v: VolumeWriter, _ rel: String, _ parts: [Data]) throws {
        let f = try v.createFile(rel, size: 0)
        for p in parts { try p.withUnsafeBytes { try f.write($0) } }
        try f.close()
    }

    /// The WriteFile() calls of ExtractAppIcon() (icon.c) for an .ico laid out as it writes it.
    static func iconWrites(_ ico: Data) -> [Data] {
        let b = [UInt8](ico)
        guard b.count >= 6 else { return [ico] }
        let n = Int(b[4]) | Int(b[5]) << 8
        guard b.count >= 6 + 16 * n else { return [ico] }
        var parts = [Data(b[0..<6])]
        for i in 0..<n {
            let o = 6 + 16 * i
            parts.append(Data(b[o..<o + 12])); parts.append(Data(b[o + 12..<o + 16]))
        }
        var o = 6 + 16 * n
        for i in 0..<n {
            let e = 6 + 16 * i + 8
            let size = Int(b[e]) | Int(b[e + 1]) << 8 | Int(b[e + 2]) << 16 | Int(b[e + 3]) << 24
            guard o + size <= b.count else { return [ico] }
            parts.append(Data(b[o..<o + size]))
            o += size
        }
        return o == b.count ? parts : [ico]
    }

    func writeFault(_ what: String) -> RufusFailure { RufusFailure(RufusError.rufus(RufusError.writeFault), what) }
}
