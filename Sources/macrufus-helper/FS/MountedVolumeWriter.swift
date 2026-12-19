import Foundation
import RufusCore

/// A volume macOS mounts (`diskutil mount readOnly? nobrowse -mountPoint …`), its files reached through POSIX paths:
/// the UDF layouts UDFVolumeWriter does not take, and read-only checks. On close, the macOS metadata the drivers leave (.fseventsd, Spotlight, AppleDouble
/// "._name" companions, which FileManager hides) is removed so that the drive looks like Rufus made it.
final class MountedVolumeWriter: VolumeWriter {
    let device: String          // /dev/rdiskNsM or /dev/diskNsM
    let mountPoint: String
    let readOnly: Bool
    /// UDF in a partition: DiskArbitration only probes UDF on optical or partitionless media, so `diskutil mount`
    /// cannot mount it; mount_udf can.
    let udf: Bool
    private var mounted = false
    /// The Primary Volume Descriptors to put back after a read-write UDF mount (UDFVolume.claimForWriting()).
    private var savedPVDs: [UDFVolume.Descriptor] = []
    /// Files and directories created through this writer (lower-cased relative paths); "._x" entries outside
    /// this set are macOS metadata.
    private var created = Set<String>()

    static let junk = [".Spotlight-V100", ".Trashes", ".TemporaryItems", ".DS_Store", ".fseventsd",
                       ".metadata_never_index", ".metadata_never_index_unless_rootfs"]

    var bsdName: String {
        let n = (device as NSString).lastPathComponent
        return n.hasPrefix("r") ? String(n.dropFirst()) : n
    }

    init(device: String, readOnly: Bool = false, udf: Bool = false, mountPoint: String? = nil, e: RufusEmitter? = nil) throws {
        self.device = device
        self.readOnly = readOnly
        self.udf = udf
        self.e = e
        // In the helper's private directory (HelperTemp): macrufus-<pid>.XXXXXX, which VolumeCleanup.recover() knows
        self.mountPoint = try mountPoint ?? HelperTemp.makeDirectory("macrufus-\(getpid())")
        try mount()
    }

    deinit {
        if mounted {
            do { try unmount() } catch { e?.log("Could not unmount \(bsdName): \(error)") }
        }
    }

    private let e: RufusEmitter?

    private func mount() throws {
        try VolumeCleanup.locked {
            try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            do { try mountLocked() } catch {
                // Nothing of ours stays behind: no mount point, no claimed descriptors
                rmdir(mountPoint)
                throw error
            }
            VolumeCleanup.register(self, log: e.map { e in { e.log($0) } }) { [weak self] in self?.abort() }
        }
    }

    private func mountLocked() throws {
        if udf {
            if !readOnly { savedPVDs = try UDFVolume.claimForWriting(device: "/dev/r" + bsdName) }
            do {
                // nobrowse keeps fseventsd from creating a root-owned .fseventsd that the user cannot remove
                _ = try Shell.run("/sbin/mount_udf", ["-o", readOnly ? "nobrowse,rdonly" : "nobrowse", "/dev/" + bsdName, mountPoint])
            } catch {
                if let r = restorePVDs() { throw IOErr("\(error); \(r)") }
                throw error
            }
            mounted = true
            return
        }
        var args = ["mount"]
        if readOnly { args.append("readOnly") }
        // Keyword form: "-mountOptions nobrowse" together with readOnly is silently ignored by diskutil
        args += ["nobrowse", "-mountPoint", mountPoint, bsdName]
        let wasAllowed = MountGuard.allow
        MountGuard.allow = true
        defer { MountGuard.allow = wasAllowed }
        _ = try Shell.run("/usr/sbin/diskutil", args)
        var sfs = statfs()
        guard statfs(mountPoint, &sfs) == 0 else {
            let err = IOErr.errno("statfs \(mountPoint)")
            _ = try? Shell.run("/usr/sbin/diskutil", ["unmount", "force", bsdName], allowFailure: true)
            throw err
        }
        let from = withUnsafePointer(to: &sfs.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard from.hasSuffix("/" + bsdName) else {
            _ = try? Shell.run("/usr/sbin/diskutil", ["unmount", "force", bsdName], allowFailure: true)
            throw IOErr("\(bsdName) mounted at an unexpected place (\(from))")
        }
        if readOnly && (Int32(sfs.f_flags) & MNT_RDONLY) == 0 {
            _ = try? Shell.run("/usr/sbin/diskutil", ["unmount", "force", bsdName], allowFailure: true)
            throw IOErr("\(bsdName) is not mounted read-only")
        }
        mounted = true
        if !readOnly {
            // Keep Spotlight and fseventsd off the drive while we write
            FileManager.default.createFile(atPath: mountPoint + "/.metadata_never_index", contents: nil)
            try? FileManager.default.createDirectory(atPath: mountPoint + "/.fseventsd", withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: mountPoint + "/.fseventsd/no_log", contents: nil)
        }
    }

    /// Puts the claimed UDF descriptors back; the error text if that failed (logged too).
    private func restorePVDs() -> String? {
        guard !savedPVDs.isEmpty else { return nil }
        do {
            try UDFVolume.restore(device: "/dev/r" + bsdName, savedPVDs)
            savedPVDs = []
            return nil
        } catch {
            let s = "Could not restore the UDF volume descriptors of \(bsdName): \(error)"
            e?.log(s)
            return s
        }
    }

    /// Unmounts, then restores the UDF descriptors even when the unmount failed; throws the first failure.
    private func unmount(force: Bool = false) throws {
        try VolumeCleanup.locked { try unmountLocked(force: force) }
    }

    private func unmountLocked(force: Bool) throws {
        guard mounted else { return }
        var failure: Error?
        if udf {
            sync()
            if force || (try? Shell.run("/sbin/umount", [mountPoint])) == nil {
                do { _ = try Shell.run("/sbin/umount", ["-f", mountPoint]) } catch { failure = error }
            }
        } else {
            do {
                if force { throw IOErr("force") }
                _ = try Shell.run("/usr/sbin/diskutil", ["unmount", mountPoint])
            } catch {
                do { _ = try Shell.run("/usr/sbin/diskutil", ["unmount", "force", mountPoint]) } catch { failure = error }
            }
        }
        if failure == nil {
            mounted = false
            VolumeCleanup.unregister(self)
            try? FileManager.default.removeItem(atPath: mountPoint)
        }
        if let r = restorePVDs() { failure = failure.map { IOErr("\($0); \(r)") } ?? IOErr(r) }
        if let failure { throw failure }
    }

    /// The signal path (VolumeCleanup): the same unmount and restore, forced, with the lock already held.
    private func abort() {
        do { try unmountLocked(force: true) } catch { e?.log("Could not unmount \(bsdName): \(error)") }
    }

    /// The host path of a volume path. Everything written comes from the image, so nothing may lead out of the
    /// mount point: absolute paths and ".." are refused (VolumePath) and so is a symbolic link in any existing
    /// component below the mount point (the files themselves are opened with O_NOFOLLOW).
    func path(_ rel: String, root: Bool = false) throws -> String {
        let rel = try VolumePath.checked(rel, root: root)
        var p = mountPoint
        for c in rel.split(separator: "/") {
            p += "/" + c
            var st = stat()
            if lstat(p, &st) != 0 { break }     // created below
            if (st.st_mode & S_IFMT) == S_IFLNK { throw IOErr("\(rel): symbolic link in the path") }
        }
        return p
    }

    /// stdio.c ValidateVolumeGUID(): the file resides on the target volume. Rufus compares the volume GUID of the
    /// handle's final path with the target's; here the file's file system must be the one mounted from the device
    /// (and not the mount point's own, should the volume have gone). Any issue is a failure.
    private func validateVolume(_ fd: Int32) -> Bool {
        var sfs = statfs()
        guard fstatfs(fd, &sfs) == 0 else { return false }
        let from = withUnsafePointer(to: &sfs.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return from.hasSuffix("/" + bsdName)
    }

    private func note(_ rel: String) {
        var r = rel.lowercased()
        while !r.isEmpty {
            created.insert(r)
            r = (r as NSString).deletingLastPathComponent
        }
    }

    func makeDirectory(_ rel: String) throws {
        // Locked: after a signal's unmount this would create the tree in the empty mount point
        try VolumeCleanup.locked {
            try FileManager.default.createDirectory(atPath: try path(rel, root: true), withIntermediateDirectories: true)
        }
        note(rel)
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        let parent = (rel as NSString).deletingLastPathComponent
        if !parent.isEmpty { try makeDirectory(parent) }
        let fd = try VolumeCleanup.locked { open(try path(rel), O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644) }
        guard fd >= 0 else { throw IOErr.errno("open \(rel)") }
        // Double check that the files we create are on our expected target volume (stdio.c:805-809)
        guard validateVolume(fd) else {
            Foundation.close(fd)
            throw IOErr("\(rel): not on the target volume")
        }
        note(rel)
        return PosixFileSink(fd: fd, name: rel, size: size)
    }

    func setTimes(_ rel: String, created c: Date?, modified: Date?, accessed: Date?) throws {
        var attrs: [FileAttributeKey: Any] = [:]
        if let c { attrs[.creationDate] = c }
        if let modified { attrs[.modificationDate] = modified }
        let p = try path(rel)
        if !attrs.isEmpty { try FileManager.default.setAttributes(attrs, ofItemAtPath: p) }
        if let a = accessed {
            // utimes() sets both; keep the modification time we just set
            var st = stat()
            guard stat(p, &st) == 0 else { throw IOErr.errno("stat \(rel)") }
            var tv = [timeval(tv_sec: Int(a.timeIntervalSince1970), tv_usec: 0),
                      timeval(tv_sec: st.st_mtimespec.tv_sec, tv_usec: Int32(st.st_mtimespec.tv_nsec / 1000))]
            guard utimes(p, &tv) == 0 else { throw IOErr.errno("utimes \(rel)") }
        }
    }

    func setHidden(_ rel: String, _ hidden: Bool) throws {
        // msdosfs/exfat map UF_HIDDEN to the DOS hidden attribute; macOS' UDF driver has no hidden flag
        if udf { return }
        let p = try path(rel)
        var st = stat()
        guard stat(p, &st) == 0 else { throw IOErr.errno("stat \(rel)") }
        let flags = hidden ? (st.st_flags | UInt32(UF_HIDDEN)) : (st.st_flags & ~UInt32(UF_HIDDEN))
        guard chflags(p, flags) == 0 else { throw IOErr.errno("chflags \(rel)") }
    }

    func exists(_ rel: String) -> Bool {
        guard let p = try? path(rel, root: true) else { return false }
        return FileManager.default.fileExists(atPath: p)
    }

    func remove(_ rel: String) throws { try FileManager.default.removeItem(atPath: try path(rel)) }

    func rename(_ from: String, _ to: String) throws {
        guard Foundation.rename(try path(from), try path(to)) == 0 else { throw IOErr.errno("rename \(from)") }
        note(to)
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let fd = open(try path(rel), O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return false }
            throw IOErr.errno("open \(rel)")
        }
        defer { close(fd) }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 4096)
        defer { buf.deallocate() }
        while true {
            let n = Foundation.read(fd, buf.baseAddress, buf.count)
            guard n >= 0 else { throw IOErr.errno("read \(rel)") }
            if n == 0 { break }
            try body(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
        }
        return true
    }

    /// Remove the macOS metadata, then unmount.
    func finish() throws {
        guard mounted else { return }
        if !readOnly { clean() }
        try unmount()
    }

    func clean() {
        sync()
        for j in MountedVolumeWriter.junk where !created.contains(j.lowercased()) {
            try? FileManager.default.removeItem(atPath: mountPoint + "/" + j)
        }
        for rel in MountedVolumeWriter.listTree(mountPoint)
        where (rel as NSString).lastPathComponent.hasPrefix("._") && !created.contains(rel.lowercased()) {
            unlink(mountPoint + "/" + rel)
        }
        sync()
    }

    /// All entries below `root` (relative paths), using readdir so nothing is hidden.
    static func listTree(_ root: String) -> [String] {
        var out: [String] = []
        func rec(_ dir: String, _ prefix: String) {
            guard let d = opendir(dir) else { return }
            defer { closedir(d) }
            while let ent = readdir(d) {
                let name = withUnsafePointer(to: &ent.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let rel = prefix.isEmpty ? name : prefix + "/" + name
                out.append(rel)
                if ent.pointee.d_type == UInt8(DT_DIR) { rec(dir + "/" + name, rel) }
            }
        }
        rec(root, "")
        return out
    }
}

final class PosixFileSink: FileSink {
    private var fd: Int32
    let name: String
    let size: UInt64
    private var written: UInt64 = 0

    init(fd: Int32, name: String, size: UInt64) {
        self.fd = fd; self.name = name; self.size = size
        if size > 0 {
            // Contiguous allocation where the file system supports it
            var fst = fstore_t(fst_flags: UInt32(F_ALLOCATECONTIG | F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                               fst_offset: 0, fst_length: off_t(size), fst_bytesalloc: 0)
            if fcntl(fd, F_PREALLOCATE, &fst) != 0 {
                fst.fst_flags = UInt32(F_ALLOCATEALL)
                _ = fcntl(fd, F_PREALLOCATE, &fst)
            }
        }
    }

    deinit { if fd >= 0 { Foundation.close(fd) } }

    /// WriteFileWithRetry(), as Rufus writes files
    func write(_ data: UnsafeRawBufferPointer) throws {
        let err = RawDevice.retry.writeFileWithRetry(fd: fd, data, at: written)
        if err != 0 { throw RawDevice.writeError(err) }
        written += UInt64(data.count)
    }

    func close() throws {
        guard fd >= 0 else { return }
        defer { fd = -1 }
        guard ftruncate(fd, off_t(written)) == 0 else { Foundation.close(fd); throw IOErr.errno("truncate \(name)") }
        guard Foundation.close(fd) == 0 else { throw IOErr.errno("close \(name)") }
    }
}
