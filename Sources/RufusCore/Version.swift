import Foundation

/// MacRufus' own version (major.minor.patch). This is the only place it is defined: scripts/build-app.sh reads it
/// for Info.plist and the disk image name, and the update check compares it with the version files in `update/`.
public enum MacRufusVersion {
    static let release = "1.0.0"
    public static let string: String = {
        #if DEBUG
        // Test bundles of `scripts/build-app.sh --test <version>` (update tests): the version of their Info.plist
        if let v = Bundle.main.object(forInfoDictionaryKey: "MacRufusTestVersion") as? String { return v }
        #endif
        return release
    }()
    /// major, minor, patch: compared as Rufus compares its rufus_version[] (RufusUpdateCheck.toUInt64)
    public static var parts: [Int] { string.split(separator: ".").map { Int($0) ?? 0 } }
}

/// The Rufus release MacRufus is a port of. UPSTREAM pins the same release by tag and commit (docs/UPSTREAM.md); a
/// test checks that the two agree. Where Rufus puts its own version (the About box, autorun.inf on the drive),
/// MacRufus shows this one, so that a drive is written exactly as this Rufus release writes it.
public enum RufusBaseVersion {
    public static let string = "4.16.2445"
    /// major, minor, build (rufus_version[] in rufus.c)
    public static var parts: [Int] { string.split(separator: ".").map { Int($0) ?? 0 } }
    /// "4.16": the release name, as the UPSTREAM tag and the documentation give it
    public static var release: String { parts.prefix(2).map(String.init).joined(separator: ".") }
}
