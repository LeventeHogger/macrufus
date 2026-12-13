import Foundation

/// MacRufus (no Windows counterpart: Rufus is one executable with its resources inside): where the running app's
/// files are now. The app may be moved while it runs (dragged to /Applications, renamed), replaced (the self-update,
/// a new copy dropped over it) or deleted, and Bundle.main and argv[0] keep the path of the launch. `pin()` opens the
/// executable's directory (Contents/MacOS) at launch; its descriptor follows the directory wherever it is moved on its
/// volume (F_GETPATH), and the files named at launch are identified by device and inode, so that a file of another
/// copy of the app at the old place is never taken for ours.
public final class AppLocation: @unchecked Sendable {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// Deleted, moved to another volume or its volume ejected: nothing of ours is reachable
        case gone(String)
        /// Something else (another version) is where our file was
        case replaced(String)

        public var description: String {
            switch self {
            case .gone(let p): return "'\(p)' is no longer there: the app was moved to another disk, deleted or ejected while it ran"
            case .replaced(let p): return "'\(p)' is not the file this app was started with: the app was replaced while it ran"
            }
        }
    }

    private let dirFD: Int32
    private let launchDir: String
    private let pinned: [String: (dev: dev_t, ino: ino_t)]

    /// Opens `directory` (O_EVTONLY, so that the app's volume, a disk image, can still be ejected) and records the
    /// identity of the files `names` in it.
    init(directory: String, names: [String]) {
        launchDir = directory
        dirFD = open(directory, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        var p: [String: (dev_t, ino_t)] = [:]
        for n in names {
            var st = stat()
            if dirFD >= 0 && fstatat(dirFD, n, &st, AT_SYMLINK_NOFOLLOW) == 0 { p[n] = (st.st_dev, st.st_ino) }
        }
        pinned = p
    }

    deinit { if dirFD >= 0 { close(dirFD) } }

    /// The current path of the directory, nil when it was deleted (F_GETPATH then still returns its old path)
    var currentDirectory: String? {
        guard dirFD >= 0 else { return nil }
        var st = stat()
        guard fstat(dirFD, &st) == 0, st.st_nlink > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(dirFD, F_GETPATH, &buf) != -1 else { return nil }
        return String(cString: buf)
    }

    var directory: String { currentDirectory ?? launchDir }

    /// The current path of the file `name`, or why it cannot be used.
    func resolve(_ name: String) -> Result<String, Problem> {
        let dir = currentDirectory
        let path = ((dir ?? launchDir) as NSString).appendingPathComponent(name)
        var st = stat()
        let exists = lstat(path, &st) == 0
        if let id = pinned[name] {
            guard exists else { return .failure(.gone(path)) }
            guard id.dev == st.st_dev && id.ino == st.st_ino else { return .failure(.replaced(path)) }
            return .success(path)
        }
        // Not pinned (the file was missing at launch): whatever is there now
        guard dir != nil, exists else { return .failure(.gone(path)) }
        return .success(path)
    }

    /// The bundle around the directory (Contents/MacOS/../..), nil outside a bundle or when it is gone
    var bundle: URL? {
        guard let dir = currentDirectory else { return nil }
        let u = URL(fileURLWithPath: dir)
        guard u.lastPathComponent == "MacOS", u.deletingLastPathComponent().lastPathComponent == "Contents" else { return nil }
        return u.deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: The process' own location

    private static let lock = NSLock()
    nonisolated(unsafe) private static var shared: AppLocation?

    /// Called first thing in main(): pins the directory of this process' executable and the files `names` in it.
    public static func pin(names: [String] = []) {
        let l = AppLocation(directory: argv0Dir, names: names)
        lock.lock(); defer { lock.unlock() }
        shared = l
    }

    private static var current: AppLocation? {
        lock.lock(); defer { lock.unlock() }
        return shared
    }

    static var argv0Dir: String {
        URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().path
    }

    /// The executable's directory now; argv[0]'s when nothing was pinned (tests), the launch path when it is gone.
    public static var executableDir: String { current?.directory ?? argv0Dir }

    /// The current path of the file `name` next to the executable, or why it cannot be used.
    public static func resolve(_ name: String) -> Result<String, Problem> {
        guard let c = current else {
            let p = (argv0Dir as NSString).appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: p) ? .success(p) : .failure(.gone(p))
        }
        return c.resolve(name)
    }

    /// The app bundle now, nil outside a bundle, when nothing was pinned or when the app is gone
    public static var bundleURL: URL? { current?.bundle }
}
