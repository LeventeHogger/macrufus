import Foundation
import RufusCore

// MacRufus deviation (no Windows counterpart): the helper runs as root on behalf of a user whose other processes may
// race it. It never reads, follows or creates anything in user-writable places as root:
// - the job arrives on stdin (the AuthorizationExecuteWithPrivileges pipe), messages leave on stdout, and the GUI's
//   cancel/answer commands come back on stdin (RufusCore HelperControl);
// - files for the user (saved images, the bad blocks log) are created with the user's own credentials (UserFiles);
// - mount points and temporary files live in a private directory under the sticky /private/tmp (HelperTemp).

/// The user the helper works for: the real ids AuthorizationExecuteWithPrivileges leaves (it only sets the effective
/// uid), captured before setuid(0).
enum Invoker {
    nonisolated(unsafe) static var uid: uid_t = getuid()
    nonisolated(unsafe) static var gid: gid_t = getgid()

    static func capture() { uid = getuid(); gid = getgid() }

    /// Owner of the files the helper creates for the user; the job's ids only when root started us directly.
    static func owner(_ job: FormatJob) -> (uid: uid_t, gid: gid_t) {
        uid != 0 ? (uid, gid) : (job.ownerUID, job.ownerGID)
    }
}

/// Files and directories that belong to the user, accessed with the user's credentials.
enum UserFiles {
    private typealias SetUGID = @convention(c) (uid_t, gid_t) -> Int32
    /// pthread_setugid_np(): per-thread credentials (deprecated in the headers, hence the lookup); KAUTH_UID_NONE /
    /// KAUTH_GID_NONE revert to the process credentials.
    private static let setugid: SetUGID? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "pthread_setugid_np")
        .map { unsafeBitCast($0, to: SetUGID.self) }
    private static let none: UInt32 = ~UInt32(0) - 100

    /// Runs `body` on this thread with the user's uid/gid when the helper is root, so the kernel applies the user's
    /// permissions to every path lookup (symbolic links included).
    static func asUser<T>(uid: uid_t, gid: gid_t, _ body: () throws -> T) throws -> T {
        guard geteuid() == 0, uid != 0 else { return try body() }
        guard let set = setugid, set(uid, gid) == 0 else { throw IOErr.errno("Cannot assume the user's identity") }
        defer { _ = set(none, none) }
        return try body()
    }

    /// Creates a new file for the user (O_CREAT | O_EXCL | O_NOFOLLOW, as the user, then fchown/fchmod), replacing a
    /// file of that name the user could delete (the save dialog asked about overwriting).
    static func create(_ path: String, uid: uid_t, gid: gid_t, replace: Bool = true) throws -> Int32 {
        let fd = try asUser(uid: uid, gid: gid) { () throws -> Int32 in
            if replace { _ = unlink(path) }
            let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else {
                PrivacyDenial.report(path, error: errno, uid: uid)
                throw IOErr.errno("Could not create '\(path)'")
            }
            return fd
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
            close(fd)
            throw IOErr("'\(path)' is not a new regular file")
        }
        _ = fchown(fd, uid, gid)
        _ = fchmod(fd, 0o644)
        return fd
    }

    /// Opens a user file for reading with the user's permissions (an image, an archive): a regular file only, so
    /// that a FIFO or a device cannot block or feed the helper (RegularFile.open()).
    static func openForReading(_ path: String, uid: uid_t, gid: gid_t, followLinks: Bool = true) throws -> Int32 {
        try asUser(uid: uid, gid: gid) { () throws -> Int32 in
            let fd = RegularFile.open(path, followLinks: followLinks)
            guard fd >= 0 else {
                PrivacyDenial.report(path, error: errno, uid: uid)
                throw IOErr.errno("Could not open '\(path)'")
            }
            return fd
        }
    }

    /// A whole file the GUI left for the helper (the boot files it downloaded), read with the user's permissions,
    /// not through a symbolic link, at most `maxSize` bytes.
    static func read(_ path: String, maxSize: Int, uid: uid_t, gid: gid_t) -> Data? {
        (try? asUser(uid: uid, gid: gid) { RegularFile.read(path, maxSize: maxSize) }) ?? nil
    }

    /// lstat(2) with the user's permissions: whether `path` exists for the user.
    static func exists(_ path: String, uid: uid_t, gid: gid_t) -> Bool {
        var st = stat()
        return (try? asUser(uid: uid, gid: gid) { lstat(path, &st) == 0 }) ?? false
    }
}

/// MacRufus: a refusal of macOS' privacy protection (TCC: EPERM, not EACCES) is reported to the GUI, which then says
/// what to allow in System Settings instead of a bare error (PrivacyAccess). errno is kept.
enum PrivacyDenial {
    static func report(_ path: String, error: Int32, uid: uid_t) {
        guard let area = PrivacyAccess.area(forDenied: path, error: error, home: PrivacyAccess.home(uid: uid)) else { return }
        RufusEmitter.current?.privacy(area, path)
        errno = error
    }
}

/// MacRufus: the image or the archive the user picked, opened with the user's permissions and handed to a library
/// that opens files by name (libcdio, wimlib, Bled, the VHD reader) as "/dev/fd/N", so that root never looks the
/// user's path up itself. Every instance is a new open file (its own offset); it must be the file the job started
/// with (same device and inode), so that a file swapped in during the job is refused.
final class UserInput {
    let fd: Int32
    let name: String
    /// The name a library opens
    var path: String { "/dev/fd/\(fd)" }

    nonisolated(unsafe) private static var identities: [String: (dev: dev_t, ino: ino_t)] = [:]
    private static let lock = NSLock()

    init(_ name: String, owner: (uid: uid_t, gid: gid_t)) throws {
        let fd = try UserFiles.openForReading(name, uid: owner.uid, gid: owner.gid)
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(fd); throw IOErr.errno("Could not open '\(name)'") }
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let id = Self.identities[name], id.dev != st.st_dev || id.ino != st.st_ino {
            close(fd)
            throw IOErr("'\(name)' was replaced during the operation")
        }
        Self.identities[name] = (st.st_dev, st.st_ino)
        self.fd = fd
        self.name = name
    }

    deinit { close(fd) }
}

/// The helper's private directory for mount points and temporary files. mkdtemp() creates it with mode 0700 under
/// /private/tmp, which is root-owned and sticky: nobody but its owner (root, or the user in test mode) can create,
/// rename or remove entries in it. TMPDIR points there too, for the C libraries (wimlib's extraction files).
enum HelperTemp {
    nonisolated(unsafe) private static var base: String?
    private static let lock = NSLock()

    static func directory() throws -> String {
        lock.lock(); defer { lock.unlock() }
        if let b = base { return b }
        var st = stat()
        guard lstat("/private/tmp", &st) == 0, st.st_uid == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & S_ISVTX != 0 else {
            throw IOErr("/private/tmp is not a root-owned sticky directory")
        }
        // The pid in the name tells the next helper whether this one is still running (removeStale())
        var template = Array(HelperTempPolicy.template(pid: getpid()).utf8CString)
        guard let p = mkdtemp(&template) else { throw IOErr.errno("Could not create the helper's directory") }
        let b = String(cString: p)
        base = b
        setenv("TMPDIR", b + "/", 1)
        return b
    }

    /// What staging leaves free on the volume of the temporary directory (the Mac's system volume)
    static let reserve: UInt64 = 512 << 20

    /// Fails with a clear message when the volume holding `path` would have less than `reserve` left after staging
    /// `bytes` there (statfs(2)).
    static func requireFreeSpace(_ bytes: UInt64, at path: String, for what: String, log: (String) -> Void) throws {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return }
        let free = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
        let (needed, o) = bytes.addingReportingOverflow(reserve)
        let bytes = o ? UInt64.max : needed
        guard free < bytes else { return }
        let u = SizeUnits.english
        log("Not enough free space on the volume of '\(path)' to \(what): \(u.format(bytes)) needed, \(u.format(free)) free")
        throw RufusFailure(RufusError.rufus(RufusError.diskFull), "staging")
    }

    /// A new private directory, e.g. a mount point.
    static func makeDirectory(_ tag: String) throws -> String {
        var template = Array((try directory() + "/\(tag).XXXXXX").utf8CString)
        guard let p = mkdtemp(&template) else { throw IOErr.errno("Could not create a directory for \(tag)") }
        return String(cString: p)
    }

    /// Removes the directory at exit. Never descends into another file system (a mount point that is still mounted).
    static func cleanup() {
        lock.lock(); defer { lock.unlock() }
        guard let b = base else { return }
        base = nil
        var st = stat()
        guard lstat(b, &st) == 0 else { return }
        removeTree(b, device: st.st_dev)
    }

    /// At start: removes the directories that helpers killed by SIGKILL, or crashed, left behind
    /// (HelperTempPolicy.isStale()). What is still mounted inside is unmounted first; a directory that still holds a
    /// mount is left alone, and the removal neither follows symbolic links nor crosses into another file system.
    static func removeStale(log: (String) -> Void) {
        let parent = HelperTempPolicy.parent
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []).sorted() {
            let path = parent + "/" + name
            var st = stat()
            guard lstat(path, &st) == 0,
                  HelperTempPolicy.isStale(name: name, mode: st.st_mode, uid: st.st_uid, me: getpid(), owner: geteuid(),
                                           isRunning: HelperTempPolicy.isRunning) else { continue }
            guard VolumeCleanup.unmountAll(under: path, log: log) else {
                log("Not removing \(path), left by an earlier run: a volume is still mounted in it")
                continue
            }
            log("Removing \(path), left by an earlier run")
            removeTree(path, device: st.st_dev)
        }
    }

    private static func removeTree(_ path: String, device: dev_t) {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_dev == device else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
                removeTree(path + "/" + name, device: device)
            }
            _ = rmdir(path)
        } else {
            _ = unlink(path)
        }
    }
}

/// --pipe: the C libraries' stdout and stderr (wimlib, NTFS-3G, e2fsprogs, libcdio…) go into a pipe that a thread
/// reads line by line into log messages, so that nothing they print can land in the middle of a message line.
enum LibraryOutput {
    nonisolated(unsafe) private static var readFD: Int32 = -1
    private static let ended = DispatchSemaphore(value: 0)

    /// Points stdout and stderr at the pipe; returns a private descriptor of the old stdout, for the messages.
    static func redirect() -> Int32 {
        let messages = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard messages >= 0 else { return STDOUT_FILENO }
        var p: [Int32] = [-1, -1]
        guard pipe(&p) == 0 else { return messages }
        _ = fcntl(p[0], F_SETFD, FD_CLOEXEC)
        fflush(stdout)
        fflush(stderr)
        dup2(p[1], STDOUT_FILENO)
        dup2(p[1], STDERR_FILENO)
        close(p[1])
        readFD = p[0]
        return messages
    }

    /// Starts the reading thread.
    static func start(_ log: @escaping (String) -> Void) {
        let fd = readFD
        guard fd >= 0 else { return }
        Thread {
            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            func emit(_ d: Data) {
                var s = String(decoding: d, as: UTF8.self)
                while s.hasSuffix("\r") { s.removeLast() }
                if !s.isEmpty { log(s) }
            }
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
                while let nl = buf.firstIndex(of: 0x0A) {
                    emit(Data(buf[buf.startIndex..<nl]))
                    buf.removeSubrange(buf.startIndex...nl)
                }
            }
            emit(buf)
            ended.signal()
        }.start()
    }

    /// Before the `done` message: closes the pipe's write ends and lets the thread log what is left (at most 1 s: a
    /// tool started earlier may still hold the pipe).
    static func drain() {
        guard readFD >= 0 else { return }
        readFD = -1
        fflush(stdout)
        fflush(stderr)
        let null = open("/dev/null", O_WRONLY)
        if null >= 0 {
            dup2(null, STDOUT_FILENO)
            dup2(null, STDERR_FILENO)
            close(null)
        }
        _ = ended.wait(timeout: .now() + 1)
    }
}

/// Reading the job.
enum JobInput {
    static let maxSize = 64 * Int(MB)

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// The first line of `fd`: the FormatJob JSON. Returns it with the bytes read past the line.
    static func readLine(fd: Int32) throws -> (job: Data, rest: Data) {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            if let nl = buf.firstIndex(of: 0x0A) {
                return (Data(buf[buf.startIndex..<nl]), Data(buf[(nl + 1)...]))
            }
            guard buf.count <= maxSize else { throw Failure(description: "The job is too large") }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
        }
        guard !buf.isEmpty else { throw Failure(description: "No job on stdin") }
        return (buf, Data())
    }

    /// A job file (tests, scripts). Never through a symbolic link, and as root only a file root owns that nobody
    /// else can write: root must not act on a file another process can swap.
    static func readFile(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(description: "Cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(maxSize) else {
            throw Failure(description: "\(path) is not a regular job file")
        }
        if geteuid() == 0 && (st.st_uid != 0 || st.st_mode & (S_IWGRP | S_IWOTH) != 0) {
            throw Failure(description: "As root, the job must come on stdin (--pipe) or from a file only root can write")
        }
        var d = Data(count: Int(st.st_size))
        let n = d.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == d.count else { throw Failure(description: "Cannot read \(path)") }
        return d
    }
}
