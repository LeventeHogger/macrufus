import Foundation
import RufusCore

/// Rufus "Save drive image" (vhd.c SaveImage + VhdSaveImageThread / IsoSaveImageThread).
/// - VHD: uncompressed fixed VHD (raw data + 512-byte footer; usable as a DD image), like
///   CreateVirtualDisk(…FULL_PHYSICAL_ALLOCATION).
/// - VHDX: dynamic VHDX (MS-VHDX spec) with the Windows defaults (32 MB blocks, 512-byte logical sectors);
///   all-zero blocks stay unallocated.
/// - ISO: UDF 1.02 only image of the mounted volume (Rufus: oscdimg -g -h -k -l<label> -m -u2 -udfver102).
/// - FFU: FfuSaveImageThread runs dism /Capture-Ffu; MacRufus writes the image itself (FFUCapture). GPT drives only.
struct DriveImageSaver {
    let job: FormatJob
    let e: RufusEmitter
    let disk: String

    func run() throws {
        guard let path = job.saveImagePath, let type = job.saveImageType else {
            throw RufusFailure(RufusError.rufus(RufusError.genFailure), "no save path")
        }
        // MacRufus deviation: no idle sleep while the drive is read (see SleepAssertion)
        let awake = SleepAssertion(reason: "MacRufus is saving \(disk) to an image")
        defer { awake.release() }
        // OpticalDiscSaveImage(): the GUI has logged "Save to ISO operation started"; the thread has its own lines
        if type == .opticalISO { return try saveOpticalDisc(path) }
        e.log("")
        e.log("Save to image operation started")
        switch type {
        case .vhd: try saveVHD(path)
        case .vhdx: try saveVHDX(path)
        case .iso: try saveISO(path)
        case .ffu: try FFUCapture(job: job, e: e, disk: disk, path: path).run()
        case .opticalISO: break
        }
        e.log("Saved '\(path)'")
    }

    /// The image file, created for the user (UserFiles): CreateVirtualDisk() does not have an overwrite flag, so an
    /// existing file (the save dialog asked) is deleted first.
    private func createOutput(_ path: String) throws -> Int32 {
        let o = Invoker.owner(job)
        do { return try UserFiles.create(path, uid: o.uid, gid: o.gid) } catch {
            e.log("Could not create '\(path)': \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
        }
    }

    /// WriteFile()'s error: ERROR_DISK_FULL for a full volume, ERROR_WRITE_FAULT otherwise
    static func writeError(_ err: Int32 = errno) -> RufusFailure {
        RufusFailure(RufusError.rufus(err == ENOSPC || err == EDQUOT ? RufusError.diskFull : RufusError.writeFault),
                     String(cString: strerror(err)))
    }

    private func copyLoop(_ dev: RawDevice, block: Int, _ body: (UnsafeRawBufferPointer, UInt64) throws -> Void) throws {
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: block, alignment: 16384)
        defer { buf.deallocate() }
        var off: UInt64 = 0
        while off < dev.size {
            try e.checkCancel()
            let n = Int(min(UInt64(block), dev.size - off))
            do { try dev.read(into: UnsafeMutableRawBufferPointer(rebasing: buf[0..<n]), at: off) } catch {
                e.log("Could not read from drive: \(error)")
                throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
            }
            try body(UnsafeRawBufferPointer(rebasing: buf[0..<n]), off)
            off += UInt64(n)
            e.progressInfo(.format, "MSG_261", off, dev.size)
        }
    }

    private func writeAll(_ fd: Int32, _ p: UnsafeRawBufferPointer, at off: UInt64) throws {
        var w = 0
        while w < p.count {
            let k = pwrite(fd, p.baseAddress! + w, p.count - w, off_t(off) + off_t(w))
            if k < 0 && errno == EINTR { continue }
            if k <= 0 { throw Self.writeError() }
            w += k
        }
    }

    // MARK: Optical disc (iso.c OpticalDiscSaveImageThread())

    func saveOpticalDisc(_ path: String) throws {
        e.infoDebug("MSG_225")
        let dev: RawDevice
        do { dev = try RawDevice("/dev/r\(disk)", write: false) } catch {
            e.log("\(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
        }
        defer { dev.close() }
        let fd: Int32
        do { let o = Invoker.owner(job); fd = try UserFiles.create(path, uid: o.uid, gid: o.gid) } catch {
            e.log("Could not open image '\(path)': \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
        }
        defer { close(fd) }
        let bufSize = OpticalDisc.bufferSize(deviceSize: dev.size)
        e.log("Will use a buffer size of \(e.size(UInt64(bufSize)))")
        e.log("Saving to image '\(path)'...")
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: bufSize, alignment: 16384)
        defer { buf.deallocate() }
        var wb: UInt64 = 0
        while wb < dev.size {
            let n = Int(min(UInt64(bufSize), dev.size - wb))
            do { try dev.read(into: UnsafeMutableRawBufferPointer(rebasing: buf[0..<n]), at: wb) } catch {
                e.log("Read error: \(error)")
                throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
            }
            e.progressInfo(.format, "MSG_261", wb, dev.size)
            try e.checkCancel()
            // iso.c:2188-2212
            var i = 1
            while true {
                try e.checkCancel()
                do { try writeAll(fd, UnsafeRawBufferPointer(rebasing: buf[0..<n]), at: wb); break } catch {
                    e.log("Write error: \(error)")
                    guard i < WriteRetry.writeRetries else {
                        throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
                    }
                    e.log("Retrying in \(WriteRetry.writeTimeout / 1000) seconds...")
                    usleep(WriteRetry.writeTimeout * 1000)
                }
                usleep(200_000)
                i += 1
            }
            wb += UInt64(n)
        }
        e.log("Operation complete (Wrote \(e.size(wb))).")
    }

    // MARK: VHD (fixed)

    func saveVHD(_ path: String) throws {
        let dev = try RawDevice("/dev/r\(disk)", write: false)
        // "The VHD size is too large for the target drive"
        let dir = (path as NSString).deletingLastPathComponent
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: dir),
           let free = a[.systemFreeSize] as? UInt64, free < dev.size + 512 {
            e.log("The VHD size is too large for the target drive")
            throw RufusFailure(RufusError.rufus(RufusError.fileTooLarge), "not enough space")
        }
        let fd = try createOutput(path)
        defer { close(fd) }
        try copyLoop(dev, block: Int(8 * MB)) { p, off in try writeAll(fd, p, at: off) }
        let footer = VHD.footer(size: dev.size)
        try footer.withUnsafeBytes { try writeAll(fd, $0, at: dev.size) }
        guard fsync(fd) == 0 else { throw RufusFailure(RufusError.rufus(RufusError.writeFault), "fsync") }
    }

    // MARK: VHDX (dynamic)

    func saveVHDX(_ path: String) throws {
        let dev = try RawDevice("/dev/r\(disk)", write: false)
        let w = VHDX.Writer(diskSize: dev.size, logicalSectorSize: 512, physicalSectorSize: UInt32(dev.sectorSize))
        let fd = try createOutput(path)
        defer { close(fd) }
        try w.writeMetadata { data, off in try data.withUnsafeBytes { try writeAll(fd, $0, at: off) } }
        try copyLoop(dev, block: Int(VHDX.blockSize)) { p, off in
            // Leave blocks that only contain zeroes unallocated
            if !p.allSatisfy({ $0 == 0 }) {
                let fileOff = w.allocate(blockIndex: Int(off / VHDX.blockSize))
                try writeAll(fd, p, at: fileOff)
                if p.count < Int(VHDX.blockSize) {   // pad the last partial block
                    let pad = [UInt8](repeating: 0, count: Int(VHDX.blockSize) - p.count)
                    try pad.withUnsafeBytes { try writeAll(fd, $0, at: fileOff + UInt64(p.count)) }
                }
            }
        }
        try w.bat().withUnsafeBytes { try writeAll(fd, $0, at: VHDX.batOffset) }
        guard fsync(fd) == 0 else { throw RufusFailure(RufusError.rufus(RufusError.writeFault), "fsync") }
    }

    // MARK: ISO (UDF 1.02 of the mounted volume)

    func saveISO(_ path: String) throws {
        // The first mounted volume of the drive (Rufus: first drive letter)
        let mounts = (try? Shell.plist("/usr/sbin/diskutil", ["list", "-plist", disk])) ?? [:]
        let parts = ((mounts["AllDisksAndPartitions"] as? [[String: Any]])?.first?["Partitions"] as? [[String: Any]]) ?? []
        guard let p = parts.first(where: { $0["MountPoint"] != nil }), let mp = p["MountPoint"] as? String else {
            throw RufusFailure(RufusError.rufus(RufusError.notReady), "no mounted volume")
        }
        // GetDriveLabel() (iso.c:2285), which the GUI put in the job. UDF labels cannot be more than 32 characters:
        // Rufus cuts its UTF-8 at 32 bytes (iso.c:2304).
        var label = job.label.isEmpty ? ((p["VolumeName"] as? String) ?? RufusConst.noLabel) : job.label
        label = RufusParser.truncated(label, size: 33)
        let fd = try createOutput(path)
        defer { close(fd) }
        // hdiutil (run as root) writes into the helper's private directory, which must have room for the volume's
        // content; the file then replaces the user's (same volume) or is copied into it
        let tmp: String
        do { tmp = try HelperTemp.makeDirectory("iso") + "/image.iso" } catch {
            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
        }
        defer { unlink(tmp) }
        var vs = statfs()
        if statfs(mp, &vs) == 0 {
            let used = (UInt64(vs.f_blocks) - UInt64(vs.f_bfree)) * UInt64(vs.f_bsize)
            try HelperTemp.requireFreeSpace(used, at: (tmp as NSString).deletingLastPathComponent,
                                            for: "create the ISO image", log: { e.log($0) })
        }
        e.info("MSG_261", ["0.0%"])
        try Shell.stream("/usr/bin/hdiutil", ["makehybrid", "-udf", "-udf-version", "1.02", "-udf-volume-name", label,
                                             "-o", tmp, mp], onLine: { line in
            if let r = line.range(of: #"(\d+(\.\d+)?)%"#, options: .regularExpression),
               let pct = Double(line[r].dropLast()) {
                self.e.progressInfo(.format, "MSG_261", UInt64(pct * 10), 1000)
            }
        }, shouldCancel: { self.e.cancelled })
        let src = open(tmp, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard src >= 0 else { throw RufusFailure(RufusError.rufus(RufusError.readFault), "hdiutil output") }
        defer { close(src) }
        if replace(output: fd, at: path, with: tmp, src) { return }
        guard fcopyfile(src, fd, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, fsync(fd) == 0 else {
            throw Self.writeError()
        }
    }

    /// The finished image takes the place of the file createOutput() made, when both are on one volume (no second
    /// copy). The rename happens in the directory opened with the user's permissions, and only while the name
    /// still is that file; a rename never follows a symbolic link.
    private func replace(output fd: Int32, at path: String, with tmp: String, _ src: Int32) -> Bool {
        let o = Invoker.owner(job)
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard let dfd = try? UserFiles.asUser(uid: o.uid, gid: o.gid, { open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }),
              dfd >= 0 else { return false }
        defer { close(dfd) }
        var made = stat(), now = stat(), built = stat()
        guard fstat(fd, &made) == 0, fstatat(dfd, name, &now, AT_SYMLINK_NOFOLLOW) == 0, fstat(src, &built) == 0,
              made.st_dev == now.st_dev, made.st_ino == now.st_ino, built.st_dev == made.st_dev else { return false }
        guard fchown(src, o.uid, o.gid) == 0, fchmod(src, 0o644) == 0, fsync(src) == 0 else { return false }
        return renameat(AT_FDCWD, tmp, dfd, name) == 0
    }
}

// MARK: - VHD footer

enum VHD {
    /// Fixed-size VHD footer (Microsoft Virtual Hard Disk Image Format Specification).
    static func footer(size: UInt64, uuid: UUID = UUID(), now: Date = Date()) -> Data {
        var f = [UInt8](repeating: 0, count: 512)
        func put<T: FixedWidthInteger>(_ v: T, _ at: Int) {
            withUnsafeBytes(of: v.bigEndian) { f.replaceSubrange(at..<(at + MemoryLayout<T>.size), with: $0) }
        }
        f.replaceSubrange(0..<8, with: Array("conectix".utf8))
        put(UInt32(2), 8)                                   // features: reserved bit
        put(UInt32(0x0001_0000), 12)                        // file format version
        put(UInt64.max, 16)                                 // data offset: none for fixed disks
        put(UInt32(max(0, now.timeIntervalSince1970 - 946_684_800)), 24)
        f.replaceSubrange(28..<32, with: Array("mrfs".utf8))
        put(UInt32(0x0004_0010), 32)                        // creator version 4.16
        f.replaceSubrange(36..<40, with: Array("Mac ".utf8))
        put(size, 40); put(size, 48)
        let (c, h, s) = chs(size)
        put(c, 56); f[58] = h; f[59] = s
        put(UInt32(2), 60)                                  // disk type: fixed
        withUnsafeBytes(of: uuid.uuid) { f.replaceSubrange(68..<84, with: $0) }
        let sum = ~f.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        put(sum, 64)
        return Data(f)
    }

    /// CHS geometry algorithm from the VHD specification (appendix).
    static func chs(_ size: UInt64) -> (UInt16, UInt8, UInt8) {
        let total = min(size / 512, 65535 * 16 * 255)
        var spt: UInt64, heads: UInt64, cth: UInt64
        if total >= 65535 * 16 * 63 {
            spt = 255; heads = 16; cth = total / spt
        } else {
            spt = 17; cth = total / spt
            heads = (cth + 1023) / 1024
            if heads < 4 { heads = 4 }
            if cth >= heads * 1024 || heads > 16 { spt = 31; heads = 16; cth = total / spt }
            if cth >= heads * 1024 { spt = 63; heads = 16; cth = total / spt }
        }
        return (UInt16(cth / heads), UInt8(heads), UInt8(spt))
    }
}

// MARK: - VHDX

enum VHDX {
    static let blockSize: UInt64 = 32 * MB                 // CREATE_VIRTUAL_DISK_PARAMETERS_DEFAULT_BLOCK_SIZE
    static let logOffset: UInt64 = 1 * MB, logLength: UInt64 = 1 * MB
    static let metadataOffset: UInt64 = 2 * MB, metadataLength: UInt64 = 1 * MB
    static let batOffset: UInt64 = 3 * MB

    static let batGUID = UUID(uuidString: "2DC27766-F623-4200-9D64-115E9BFD4A08")!
    static let metadataGUID = UUID(uuidString: "8B7CA206-4790-4B9A-B8FE-575F050F886E")!
    static let fileParametersGUID = UUID(uuidString: "CAA16737-FA36-4D43-B3B6-33F0AA44E76B")!
    static let virtualDiskSizeGUID = UUID(uuidString: "2FA54224-CD1B-4876-B211-5DBED83BF4B8")!
    static let virtualDiskIDGUID = UUID(uuidString: "BECA12AB-B2E6-4523-93EF-C309E000C746")!
    static let logicalSectorSizeGUID = UUID(uuidString: "8141BF1D-A96F-4709-BA47-F233A8FAAB5F")!
    static let physicalSectorSizeGUID = UUID(uuidString: "CDA348C7-445D-4471-9CC9-E9885251C556")!

    final class Writer {
        let diskSize: UInt64
        let logicalSectorSize: UInt32
        let physicalSectorSize: UInt32
        let chunkRatio: Int
        let dataBlocks: Int
        let batEntries: Int
        let batLength: UInt64
        private var nextFree: UInt64
        private var payload: [UInt64]

        init(diskSize: UInt64, logicalSectorSize: UInt32, physicalSectorSize: UInt32) {
            self.diskSize = diskSize
            self.logicalSectorSize = logicalSectorSize
            self.physicalSectorSize = physicalSectorSize
            chunkRatio = Int((UInt64(1) << 23) * UInt64(logicalSectorSize) / VHDX.blockSize)
            dataBlocks = Int((diskSize + VHDX.blockSize - 1) / VHDX.blockSize)
            // Dynamic disk: a sector bitmap entry after every chunkRatio payload entries
            batEntries = dataBlocks + (dataBlocks - 1) / chunkRatio
            batLength = (UInt64(batEntries * 8) + MB - 1) / MB * MB
            nextFree = VHDX.batOffset + batLength
            payload = Array(repeating: 0, count: dataBlocks)
        }

        /// File offset for a payload block (allocated sequentially, 1 MB aligned).
        func allocate(blockIndex: Int) -> UInt64 {
            let off = nextFree
            payload[blockIndex] = off
            nextFree += VHDX.blockSize
            return off
        }

        func bat() -> Data {
            var d = Data(count: Int(batLength))
            d.withUnsafeMutableBytes { p in
                for (i, off) in payload.enumerated() where off != 0 {
                    let entryIndex = i + i / chunkRatio
                    // state PAYLOAD_BLOCK_FULLY_PRESENT (6), FileOffsetMB in bits 20…63
                    let v = UInt64(6) | ((off / MB) << 20)
                    p.storeBytes(of: v.littleEndian, toByteOffset: entryIndex * 8, as: UInt64.self)
                }
            }
            return d
        }

        /// File identifier, both headers, both region tables, metadata region.
        func writeMetadata(_ write: (Data, UInt64) throws -> Void) throws {
            // File type identifier
            var ident = Data("vhdxfile".utf8)
            ident.append(Data("MacRufus".data(using: .utf16LittleEndian)!))
            ident.append(Data(count: 64 * 1024 - ident.count))
            try write(ident, 0)
            // Headers (sequence 0 and 1; the higher one is current)
            let fileWrite = UUID(), dataWrite = UUID()
            for (i, off) in ([64 * 1024, 128 * 1024] as [UInt64]).enumerated() {
                var h = [UInt8](repeating: 0, count: 4096)
                h.replaceSubrange(0..<4, with: Array("head".utf8))
                h.put(UInt64(i), at: 8)
                h.replaceSubrange(16..<32, with: PartitionTable.guidBytes(fileWrite))
                h.replaceSubrange(32..<48, with: PartitionTable.guidBytes(dataWrite))
                // LogGuid zero: no log to replay
                h.put(UInt16(0), at: 64)                    // LogVersion
                h.put(UInt16(1), at: 66)                    // Version
                h.put(UInt32(VHDX.logLength), at: 68)
                h.put(VHDX.logOffset, at: 72)
                h.put(CRC32C.checksum(h), at: 4)
                var d = Data(h); d.append(Data(count: 64 * 1024 - 4096))
                try write(d, off)
            }
            // Region tables
            var r = [UInt8](repeating: 0, count: 64 * 1024)
            r.replaceSubrange(0..<4, with: Array("regi".utf8))
            r.put(UInt32(2), at: 8)
            let regions: [(UUID, UInt64, UInt64)] = [(VHDX.batGUID, VHDX.batOffset, batLength),
                                                     (VHDX.metadataGUID, VHDX.metadataOffset, VHDX.metadataLength)]
            for (i, (g, off, len)) in regions.enumerated() {
                let b = 16 + i * 32
                r.replaceSubrange(b..<(b + 16), with: PartitionTable.guidBytes(g))
                r.put(off, at: b + 16)
                r.put(UInt32(len), at: b + 24)
                r.put(UInt32(1), at: b + 28)                // Required
            }
            r.put(CRC32C.checksum(r), at: 4)
            try write(Data(r), 192 * 1024)
            try write(Data(r), 256 * 1024)
            // Empty log area
            try write(Data(count: Int(VHDX.logLength)), VHDX.logOffset)
            // Metadata region
            var m = [UInt8](repeating: 0, count: Int(VHDX.metadataLength))
            m.replaceSubrange(0..<8, with: Array("metadata".utf8))
            var items: [(UUID, [UInt8], UInt32)] = []
            var fp = [UInt8](repeating: 0, count: 8); fp.put(UInt32(VHDX.blockSize), at: 0)
            items.append((VHDX.fileParametersGUID, fp, 0b100))                 // IsRequired
            var vs = [UInt8](repeating: 0, count: 8); vs.put(diskSize, at: 0)
            items.append((VHDX.virtualDiskSizeGUID, vs, 0b110))                // IsVirtualDisk | IsRequired
            items.append((VHDX.virtualDiskIDGUID, PartitionTable.guidBytes(UUID()), 0b110))
            var ls = [UInt8](repeating: 0, count: 4); ls.put(logicalSectorSize, at: 0)
            items.append((VHDX.logicalSectorSizeGUID, ls, 0b110))
            var ps = [UInt8](repeating: 0, count: 4); ps.put(physicalSectorSize, at: 0)
            items.append((VHDX.physicalSectorSizeGUID, ps, 0b110))
            m.put(UInt16(items.count), at: 10)
            var dataOff = 64 * 1024
            for (i, (g, bytes, flags)) in items.enumerated() {
                let b = 32 + i * 32
                m.replaceSubrange(b..<(b + 16), with: PartitionTable.guidBytes(g))
                m.put(UInt32(dataOff), at: b + 16)
                m.put(UInt32(bytes.count), at: b + 20)
                m.put(flags, at: b + 24)
                m.replaceSubrange(dataOff..<(dataOff + bytes.count), with: bytes)
                dataOff += 4096
            }
            try write(Data(m), VHDX.metadataOffset)
        }
    }
}

/// CRC-32C (Castagnoli), as required by VHDX headers and region tables.
enum CRC32C {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0x82F6_3B78 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Array where Element == UInt8 {
    mutating func put<T: FixedWidthInteger>(_ v: T, at: Int) {
        Swift.withUnsafeBytes(of: v.littleEndian) { replaceSubrange(at..<(at + MemoryLayout<T>.size), with: $0) }
    }
}
