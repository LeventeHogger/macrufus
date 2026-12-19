import Foundation
import RufusCore
import CSyslinux

/// syslinux.c InstallSyslinux(): write ldlinux.sys (+ ADV) through the file system, map its sectors on the raw
/// partition (libfat for FAT, the MFT data runs for NTFS), patch it with syslinux_patch() and write it back, then
/// write the Syslinux boot sector, ldlinux.c32 (BT_SYSLINUX_V6) or the ReactOS mboot.c32 + syslinux.cfg.
///
/// Rufus writes and rewrites ldlinux.sys through the mounted drive letter and maps it through the open volume handle.
/// On macOS the volume is unmounted (closed) before the raw partition is read, so the patched file and the boot
/// sector are written to the sectors libfat / the MFT reported, which is where the file system put the file.
extension RufusBoot {
    func installSyslinux(_ ctx: FormatContext, partitionDevice: String) throws {
        let job = ctx.job, r = ctx.report, e = ctx.e
        BootCLog.install { e.log($0) }
        let f = files(ctx)
        let useV5 = BootRecords.syslinuxUsesV5(job, report: r)
        let fsType = job.fileSystem

        e.infoDebug("MSG_234", [job.bootType == .image ? r.slVersionStr : EmbeddedBootVersions.syslinuxStr[useV5 ? 1 : 0]])

        // 4K sector size workaround
        let ss = UInt32(ctx.sectorSize)
        syslinux_set_sector_size(ss)

        // Make sure we can read the boot sector
        var node: RawNode? = try RawNode(partitionDevice, write: true)
        var sectbuf: Data
        do { sectbuf = try node!.read(0, Int(ss)) } catch {
            e.log("Could not read VBR")
            throw error
        }
        var slFsType: Int32 = 0
        let errmsg = sectbuf.withUnsafeBytes { syslinux_check_bootsect($0.baseAddress, &slFsType) }
        if let m = errmsg {
            e.log("Error: \(String(cString: m))")
            throw IOErr(String(cString: m))
        }
        node = nil

        // Initialize the ADV -- this should be smarter
        syslinux_reset_adv(syslinux_adv_buffer())

        // Access a copy of the ldlinux.sys & ldlinux.bss resources (downloaded or embedded)
        var sys: Data, bss: Data
        if let d = f.downloadedLdlinux(job, r) {
            for (ext, buf) in [("sys", d.0), ("bss", d.1)] {
                e.log("Using existing '\(f.downloadedPath(BootDownloads.ldlinuxPath(r, ext: ext)))' \(RufusHashDB.mark(buf))")
            }
            (sys, bss) = d
        } else {
            sys = try f.embedded("syslinux/ldlinux_v\(useV5 ? 6 : 4).sys")
            bss = try f.embedded("syslinux/ldlinux_v\(useV5 ? 6 : 4).bss")
        }
        let advSize = Int(ADV_SIZE)
        let adv = Data(bytes: syslinux_adv_buffer(), count: 2 * advSize)

        // Create and write ldlinux.sys (+ the two ADV sectors) through the file system
        try withVolume(ctx) { v in
            do {
                if v.exists("ldlinux.sys") { try v.remove("ldlinux.sys") }
                try writeFile(v, "ldlinux.sys", sys + adv)
                // CreateFileA(..., FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_HIDDEN, ...)
                try? v.setCreateAttributes("ldlinux.sys", 0x07)
            } catch {
                e.log("Could not write 'ldlinux.sys': \(error)")
                throw error
            }
        }
        e.log("Successfully wrote 'ldlinux.sys'")
        if job.bootType != .image { e.progress(.fileCopy, -1) }

        // Map the file
        let ldlinuxSectors = (sys.count + 2 * advSize + Int(ss) - 1) / Int(ss)
        var sectors = [libfat_sector_t](repeating: 0, count: ldlinuxSectors)
        var nsectors = 0
        let part = try RawNode(partitionDevice, write: true)
        var dirent = libfat_direntry()
        switch fsType {
        case .ntfs:
            guard let ext = try? NTFSFileExtents(node: part, sectorSize: UInt64(ss)).sectors(ofRootFile: "ldlinux.sys", max: ldlinuxSectors) else {
                e.log("Could not translate 'ldlinux.sys' LCN to disk LBA")
                throw IOErr("NTFS extents")
            }
            for (i, s) in ext.enumerated() { sectors[i] = s }
            nsectors = ext.count
        case .fat16, .fat32, .exfat:
            nsectors = Int(syslinux_map_fat_file(part.fd, "LDLINUX SYS", &sectors, Int32(ldlinuxSectors), &dirent))
            if nsectors < 0 {
                e.log("Syslinux FAT access error")
                throw IOErr("libfat")
            }
        default:
            e.log("Unsupported Syslinux filesystem")
            throw IOErr("Unsupported Syslinux filesystem")
        }

        // Set the base directory and patch ldlinux.sys and the boot sector
        var w: Int32 = -1
        var cfg = Array(r.cfgPath.utf8)
        var i = cfg.count
        while i > 0 && (i >= cfg.count || cfg[i] != UInt8(ascii: "/")) { i -= 1 }
        if i > 0 { cfg = Array(cfg[0..<i]) }
        let subdir = String(decoding: cfg, as: UTF8.self)
        var sysBuf = [UInt8](sys), bssBuf = [UInt8](bss)
        var readError: Error?
        sysBuf.withUnsafeMutableBufferPointer { sp in
            bssBuf.withUnsafeMutableBufferPointer { bp in
                syslinux_set_ldlinux(sp.baseAddress, UInt32(sp.count), bp.baseAddress, UInt32(bp.count))
                w = sectors.withUnsafeBufferPointer { syslinux_patch($0.baseAddress, Int32(nsectors), 0, 0, subdir, nil) }
                // Read existing FAT data into boot sector, and make the syslinux boot sector (syslinux.c:299-311)
                if w >= 0 {
                    do {
                        sectbuf = try part.read(0, Int(ss))
                        sectbuf.withUnsafeMutableBytes { syslinux_make_bootsect($0.baseAddress, Int32(fsType == .ntfs ? NTFS.rawValue : VFAT.rawValue)) }
                    } catch {
                        readError = error
                    }
                }
                syslinux_set_ldlinux(nil, 0, nil, 0)
            }
        }
        if w < 0 {
            e.log("WARNING: Could not patch Syslinux files.")
            e.log("This could be caused by your firewall having modified downloaded content, such as 'ldlinux.sys'...")
            throw IOErr("syslinux_patch")
        }
        if let readError {
            e.log("Could not read Syslinux boot record: \(readError)")
            throw readError
        }

        // Rewrite the file (the patched ldlinux.sys, the ADV sectors are unchanged), sector by sector
        let content = Data(sysBuf)
        for k in 0..<nsectors {
            let start = k * Int(ss)
            if start >= content.count { break }
            var chunk = content.subdata(in: start..<min(start + Int(ss), content.count))
            if chunk.count < Int(ss) {
                // Partial last sector: keep what follows the file content (the first ADV bytes)
                let cur = try part.read(UInt64(sectors[k]) * UInt64(ss), Int(ss))
                chunk.append(cur.subdata(in: chunk.count..<Int(ss)))
            }
            do { try part.write(chunk, at: UInt64(sectors[k]) * UInt64(ss)) } catch {
                e.log("Could not rewrite 'ldlinux.sys': \(error)")
                throw error
            }
        }
        // FILE_ATTRIBUTE_READONLY | FILE_ATTRIBUTE_SYSTEM | FILE_ATTRIBUTE_HIDDEN on the FAT directory entry
        if fsType.isFAT, dirent.sector != 0 {
            var ds = try part.read(UInt64(dirent.sector) * UInt64(ss), Int(ss))
            ds[Int(dirent.offset) + 11] |= 0x07
            try part.writeOnce(ds, at: UInt64(dirent.sector) * UInt64(ss))
        }

        // Write boot sector back
        do { try part.write(sectbuf, at: 0) } catch {
            e.log("Could not write Syslinux boot record: \(error)")
            throw error
        }
        e.log("Successfully wrote Syslinux boot record")

        if job.bootType == .syslinuxV6 {
            let rel = BootDownloads.ldlinuxC32Path
            if !f.downloadedExists(rel) {
                e.log("Caution: No 'ldlinux.c32' was provided. The target will be missing a required Syslinux file!")
            } else if let d = f.downloaded(rel) {
                // A failed copy is only logged (syslinux.c:331-336)
                do {
                    try withVolume(ctx) { v in try writeFile(v, "ldlinux.c32", d) }
                    e.log("Created 'ldlinux.c32' (from '\(f.downloadedPath(rel))') \(RufusHashDB.mark(d))")
                } catch {
                    e.log("Failed to create 'ldlinux.c32': \(error)")
                }
            } else {
                e.log("Failed to create 'ldlinux.c32'")
            }
        } else if r.hasReactOS {
            e.log("Setting up ReactOS...")
            let mboot = try f.embedded("syslinux/mboot.c32")
            // Write the syslinux.cfg for ReactOS (fopen "w": text mode, CRLF)
            let cfgText = "DEFAULT ReactOS\r\nLABEL ReactOS\r\n  KERNEL mboot.c32\r\n  APPEND \(r.reactosPath)"
            try withVolume(ctx) { v in
                do { try writeFile(v, "mboot.c32", mboot) } catch {
                    e.log("Unable to create 'mboot.c32'")
                    throw error
                }
                do { try writeFile(v, "syslinux.cfg", Data(cfgText.utf8)) } catch {
                    e.log("Could not create ReactOS 'syslinux.cfg'")
                    throw error
                }
            }
        }
        if job.bootType != .image { e.progress(.fileCopy, -1) }
    }

    /// Run `body` with the main volume open for file writes, then flush and close it (the raw partition must show
    /// the files before libfat reads it). Uses an already open ctx.volume if FormatThread opened one.
    func withVolume(_ ctx: FormatContext, _ body: (VolumeWriter) throws -> Void) throws {
        let fs = self.fs ?? RufusFileSystems()
        if let v = ctx.volume {
            try body(v)
            try fs.closeVolume(ctx)
            return
        }
        try fs.openVolume(ctx, device: ctx.mainDevice, fs: ctx.job.fileSystem)
        guard let v = ctx.volume else { throw IOErr("Could not open the volume") }
        do { try body(v) } catch { try? fs.closeVolume(ctx); throw error }
        try fs.closeVolume(ctx)
    }
}
