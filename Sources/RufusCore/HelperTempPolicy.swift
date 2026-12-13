import Foundation

/// The helper's private directories under /private/tmp (macrufus-helper HelperTemp): mkdtemp() names them
/// macrufus-helper.<pid>.XXXXXX. A helper killed with SIGKILL, or one that crashed, leaves its directory behind; the
/// next helper removes the directories whose helper is no longer running.
public enum HelperTempPolicy {
    public static let parent = "/private/tmp"
    static let prefix = "macrufus-helper."

    /// The mkdtemp() template of the helper with this pid
    public static func template(pid: pid_t) -> String { "\(parent)/\(prefix)\(pid).XXXXXX" }

    /// The pid in a name `macrufus-helper.<pid>.XXXXXX` (six mkdtemp() characters), nil for any other name
    public static func pid(inName name: String) -> pid_t? {
        guard name.hasPrefix(prefix) else { return nil }
        let parts = name.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...10).contains(parts[0].count), parts[0].allSatisfy({ $0 >= "0" && $0 <= "9" }),
              parts[1].count == 6, parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let p = pid_t(parts[0]), p > 0 else { return nil }
        return p
    }

    /// True for the directory of a helper that is gone, which this helper (pid `me`, effective uid `owner`) may
    /// remove: the name matches, it is a real directory (lstat(), not a link) owned by `owner` (root in production)
    /// with mode 0700, as mkdtemp() made it, and it is not ours.
    public static func isStale(name: String, mode: mode_t, uid: uid_t, me: pid_t, owner: uid_t,
                               isRunning: (pid_t) -> Bool) -> Bool {
        guard let p = pid(inName: name), p != me, (mode & S_IFMT) == S_IFDIR, mode & 0o7777 == 0o700, uid == owner
        else { return false }
        return !isRunning(p)
    }

    /// kill(pid, 0): the process exists (EPERM: it exists, under another user)
    public static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
