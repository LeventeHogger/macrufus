import Foundation
import CryptoKit
import RufusCore
import CSyslinux

/// dos.c ExtractDOS(): FreeDOS from the embedded files (res/freedos), MS-DOS from the WinME floppy image inside the
/// diskcopy.dll BootCheckThread downloaded from Microsoft's symbol server, then dos_locale.c SetDOSLocale().
extension RufusBoot {
    func extractDOS(_ ctx: FormatContext) throws {
        switch ctx.job.bootType {
        case .msdos: try extractMSDOS(ctx)
        case .freedos: try extractFreeDOS(ctx)
        default: throw IOErr("Not a DOS boot type")
        }
    }

    static let freeDOSFiles = ["COMMAND.COM", "KERNEL.SYS", "DISPLAY.EXE", "KEYB.EXE",
        "MODE.COM", "KEYBOARD.SYS", "KEYBRD2.SYS", "KEYBRD3.SYS", "KEYBRD4.SYS", "EGA.CPX",
        "EGA2.CPX", "EGA3.CPX", "EGA4.CPX", "EGA5.CPX", "EGA6.CPX",
        "EGA7.CPX", "EGA8.CPX", "EGA9.CPX", "EGA10.CPX", "EGA11.CPX",
        "EGA12.CPX", "EGA13.CPX", "EGA14.CPX", "EGA15.CPX", "EGA16.CPX",
        "EGA17.CPX", "EGA18.CPX"]

    /// ExtractFreeDOS()
    func extractFreeDOS(_ ctx: FormatContext) throws {
        let e = ctx.e
        guard let v = ctx.volume else { throw IOErr("No volume for FreeDOS") }
        // Reduce the visible mess by placing all the locale files into a subdir
        try? v.makeDirectory("LOCALE")
        let names = Self.freeDOSFiles
        for (i, name) in names.enumerated() {
            let data = try files(ctx).embedded("freedos/\(name)")
            let rel = i < 2 ? name : "LOCALE/\(name)"
            do {
                try writeFile(v, rel, data)
                // FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM for COMMAND.COM and KERNEL.SYS (dos.c:381)
                if i < 2 { try? v.setCreateAttributes(rel, 0x06) }
            } catch {
                e.log("Unable to create file '\(rel)': \(error).")
                throw error
            }
            // We don't restore timestamps for FreeDOS, as there's no metadata in the files
            e.log("Successfully wrote '\(rel)' (\(data.count) bytes)")
            if i == 4 || i == 10 || i == 16 || i == 22 || i == names.count - 1 { e.progress(.fileCopy, -1) }
        }
        try setDOSLocale(ctx, v, freeDOS: true)
        try setDOSAttributes(ctx, names.prefix(2).map { ($0, 0x06) })
    }

    /// The DOS attributes Rufus creates files with (CreateFile(…, dwFlagsAndAttributes)). The FAT and exFAT writers
    /// store them when the file is written (setCreateAttributes()). MacRufus deviation: a writer that only takes
    /// the hidden one (UF_HIDDEN) gets the system and read-only bits added to the root directory entries on the raw
    /// partition, as installSyslinux() does for ldlinux.sys; the volume is closed for that and opened again.
    func setDOSAttributes(_ ctx: FormatContext, _ files: [(name: String, attributes: UInt8)]) throws {
        guard !files.isEmpty else { return }
        if let a = ctx.volume as? DOSAttributesVolume, a.storesDOSAttributes { return }
        let fs = self.fs ?? RufusFileSystems()
        try fs.closeVolume(ctx)
        do { try patchDirectoryEntries(ctx, files) } catch {
            try? fs.openVolume(ctx, device: ctx.mainDevice, fs: ctx.job.fileSystem)
            throw error
        }
        try fs.openVolume(ctx, device: ctx.mainDevice, fs: ctx.job.fileSystem)
    }

    private func patchDirectoryEntries(_ ctx: FormatContext, _ files: [(name: String, attributes: UInt8)]) throws {
        let ss = UInt32(ctx.sectorSize)
        syslinux_set_sector_size(ss)
        let part = try RawNode(ctx.mainDevice, write: true)
        for f in files {
            let parts = f.name.split(separator: ".", maxSplits: 1).map(String.init)
            let name83 = parts[0].padding(toLength: 8, withPad: " ", startingAt: 0) +
                (parts.count > 1 ? parts[1] : "").padding(toLength: 3, withPad: " ", startingAt: 0)
            var dirent = libfat_direntry()
            var sector = libfat_sector_t(0)
            guard syslinux_map_fat_file(part.fd, name83, &sector, 1, &dirent) >= 0, dirent.sector != 0 else {
                ctx.e.log("Could not set the attributes of '\(f.name)'")
                throw IOErr("FAT directory entry of \(f.name)")
            }
            var ds = try part.read(UInt64(dirent.sector) * UInt64(ss), Int(ss))
            ds[Int(dirent.offset) + 11] |= f.attributes
            try part.writeOnce(ds, at: UInt64(dirent.sector) * UInt64(ss))
        }
    }

    /// SetDOSLocale(path, bFreeDOS) with the keyboard/codepage the GUI resolved on the user's Mac.
    func setDOSLocale(_ ctx: FormatContext, _ v: VolumeWriter, freeDOS: Bool) throws {
        let e = ctx.e
        let kb: String, cp: Int
        if let k = ctx.job.dosKeyboardLayout, let c = ctx.job.dosCodePage {
            (kb, cp) = (k, c)
        } else {
            // Not filled by the GUI: resolve here (the helper runs in the user's session)
            (kb, cp) = DOSLocale.forCurrentMac(log: { e.log($0) })
        }
        for (name, data) in DOSLocale.files(keyboard: kb, codePage: cp, freeDOS: freeDOS, log: { e.log($0) }) {
            do { try writeFile(v, name, data) } catch {
                e.log("Unable to create '\(name)': \(error)")
                throw error
            }
            e.log("Successfully wrote '\(name)'")
        }
    }

    // MARK: - MS-DOS

    static let diskcopyImageOffset = 0x66d8      // DISKCOPY_IMAGE_OFFSET
    static let diskcopyImageSize = 0x168000      // DISKCOPY_IMAGE_SIZE

    /// ExtractMSDOS()
    func extractMSDOS(_ ctx: FormatContext) throws {
        let e = ctx.e
        guard let v = ctx.volume else { throw IOErr("No volume for MS-DOS") }
        guard let dll = files(ctx).downloadedUnsigned(BootDownloads.diskcopyPath, maxSize: BootDownloads.diskcopySize),
              dll.count == BootDownloads.diskcopySize,
              SHA256.hash(data: dll).map({ String(format: "%02x", $0) }).joined() == BootDownloads.diskcopyHash else {
            e.log("'diskcopy.dll' was either not found or is invalid")
            throw IOErr("diskcopy.dll")
        }
        var image = [UInt8](dll[Self.diskcopyImageOffset..<Self.diskcopyImageOffset + Self.diskcopyImageSize])
        // Reduce the visible mess by placing all the locale files into a subdir
        try? v.makeDirectory("LOCALE")
        var attributes: [(name: String, attributes: UInt8)] = []
        for f in try MSDOSImage.extract(&image, log: { e.log($0) }, progress: { e.progress(.fileCopy, -1) }) {
            let rel = f.toRoot ? f.name : "LOCALE/\(f.name)"
            do {
                try writeFile(v, rel, f.data)
            } catch {
                e.log("Unable to create file '\(rel)': \(error).")
                throw error
            }
            // Create a file using the same attributes as found in the FAT (dos.c:251; read-only and system are
            // set once the files are written, see setDOSAttributes())
            try? v.setCreateAttributes(rel, f.attributes & 0x07)
            if f.toRoot && f.attributes & 0x05 != 0 { attributes.append((f.name, f.attributes & 0x07)) }
            // Restore timestamps from FAT
            do { try v.setTimes(rel, created: f.created, modified: f.modified, accessed: f.accessed) } catch {
                e.log("Could not set timestamps: \(error)")
            }
            e.log("Successfully wrote '\(rel)' (\(f.data.count) bytes)")
        }
        try setDOSLocale(ctx, v, freeDOS: false)
        try setDOSAttributes(ctx, attributes)
    }
}

/// The FAT12 1.4 MB floppy image of diskcopy.dll (dos.c ExtractFAT + the WinME patches).
enum MSDOSImage {
    static let rootDirOffset = 0x2600     // FAT12_ROOTDIR_OFFSET
    static let clusterSize = 0x200        // FAT12_CLUSTER_SIZE
    static let clusterOffset = 0x4200 / 0x200 - 2
    static let dirEntries = 0x40          // FAT_FN_DIR_ENTRY_LAST
    static let extractList = ["MSDOS   SYS", "COMMAND COM", "IO      SYS", "MODE    COM",
        "KEYB    COM", "KEYBOARDSYS", "KEYBRD2 SYS", "KEYBRD3 SYS", "KEYBRD4 SYS",
        "DISPLAY SYS", "EGA     CPI", "EGA2    CPI", "EGA3    CPI"]

    struct File {
        var name: String
        var toRoot: Bool
        var data: Data
        var attributes: UInt8
        var created: Date?, modified: Date?, accessed: Date?
    }

    static func le16(_ b: [UInt8], _ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
    static func le32(_ b: [UInt8], _ o: Int) -> Int { le16(b, o) | le16(b, o + 2) << 16 }

    /// FatDateTimeToSystemTime(): FAT date/time (+10 ms units) → Date, nil when RtlTimeFieldsToTime() rejects it.
    static func fatDate(date: Int, time: Int, tenMs: Int = 0) -> Date? {
        var c = DateComponents()
        c.year = (date >> 9) + 1980; c.month = (date >> 5) & 0x0f; c.day = date & 0x1f
        c.hour = time >> 11; c.minute = (time >> 5) & 0x3f
        var sec = (time & 0x1f) << 1
        sec += tenMs / 100
        c.nanosecond = (tenMs % 100) * 10 * 1_000_000
        if sec > 59 { sec = 0 }
        c.second = sec
        guard let m = c.month, (1...12).contains(m), let d = c.day, d >= 1, let h = c.hour, h <= 23, let mi = c.minute, mi <= 59
        else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        guard cal.range(of: .day, in: .month, for: cal.date(from: DateComponents(year: c.year, month: m))!)!.contains(d) else { return nil }
        return cal.date(from: c)
    }

    /// Patch_COMMAND_COM / Patch_IO_SYS: the WinME files removed real mode DOS; re-enable it.
    static func patch(_ img: inout [UInt8], name: String, start: Int, size: Int, log: (String) -> Void) {
        if name == "COMMAND.COM" {
            log("Patching COMMAND.COM...")
            let expected: [UInt8] = [0x15, 0x80, 0xFA, 0x03, 0x75, 0x10, 0xB8, 0x0E]
            if size != 93040 { log("  unexpected file size"); return }
            if Array(img[start + 0x650c..<start + 0x6514]) != expected { log("  unexpected binary data"); return }
            img[start + 0x6510] = 0xeb
        } else if name == "IO.SYS" {
            log("Patching IO.SYS...")
            let expected: [UInt8] = [0xFA, 0x80, 0x75, 0x09, 0x8D, 0xB6, 0x99, 0x00]
            if size != 116736 { log("  unexpected file size"); return }
            if Array(img[start + 0x3a8..<start + 0x3b0]) != expected { log("  unexpected binary data"); return }
            img[start + 0x3aa] = 0xeb
        }
    }

    /// The ExtractMSDOS() loop over the root directory: the listed files, in directory order (the first three to
    /// the root, the others to LOCALE), with a progress step after entries 2, 7 and 12 of the list.
    static func extract(_ img: inout [UInt8], log: (String) -> Void, progress: () -> Void) throws -> [File] {
        var out: [File] = []
        for i in 0..<dirEntries {
            let o = rootDirOffset + i * 32
            if img[o] == 0xe5 { continue }   // FAT_DIRENT_DELETED
            for (j, want) in extractList.enumerated() where Array(img[o..<o + 11]) == Array(want.utf8) {
                var name = String(decoding: img[o..<o + 8].prefix { $0 != 0x20 }, as: UTF8.self) + "."
                name += String(decoding: img[o + 8..<o + 11].prefix { $0 != 0x20 }, as: UTF8.self)
                let start = (le16(img, o + 26) + clusterOffset) * clusterSize
                let size = le32(img, o + 28)
                guard start + size <= img.count else {
                    log(String(format: "FAT File %@ would be out of bounds: %zX, %zX", name, start, size))
                    throw IOErr("FAT file out of bounds")
                }
                patch(&img, name: name, start: start, size: size, log: log)
                out.append(File(name: name, toRoot: j < 3, data: Data(img[start..<start + size]), attributes: img[o + 11],
                                created: fatDate(date: le16(img, o + 16), time: le16(img, o + 14), tenMs: Int(img[o + 13])),
                                modified: fatDate(date: le16(img, o + 24), time: le16(img, o + 22)),
                                accessed: fatDate(date: le16(img, o + 18), time: 0)))
                if j == 2 || j == 7 || j == 12 { progress() }
            }
        }
        return out
    }
}
