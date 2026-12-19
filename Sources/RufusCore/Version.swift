import Foundation

/// MacRufus' version: the Rufus release it ports, then MacRufus' own release of that port, as Linux packages
/// number theirs. People read "4.16-1" (`display`); Info.plist and the update files carry the same three numbers as
/// "4.16.1" (`string`), because macOS and Rufus' version parsing (parse_update) want dot-separated integers. Only
/// `revision` is set here: the rest comes from RufusBaseVersion, so that the two cannot disagree.
/// scripts/build-app.sh reads both values from this file.
public enum MacRufusVersion {
    /// The MacRufus release of this port of RufusBaseVersion. Starts again at 1 when a new Rufus release is ported.
    static let revision = 2
    /// "4.16.1": CFBundleShortVersionString and the `version` of the update files
    public static let string: String = {
        #if DEBUG
        // Test bundles of `scripts/build-app.sh --test <version>` (update tests): the version of their Info.plist
        if let v = Bundle.main.object(forInfoDictionaryKey: "MacRufusTestVersion") as? String { return v }
        #endif
        return "\(RufusBaseVersion.release).\(revision)"
    }()
    /// Rufus major, Rufus minor, revision: compared as Rufus compares its rufus_version[] (RufusUpdateCheck.toUInt64)
    public static var parts: [Int] { string.split(separator: ".").map { Int($0) ?? 0 } }
    /// "4.16-1": the window title, About box, log, update dialog, release and DMG names
    public static var display: String { display(parts) }
    /// [4, 16, 1] → "4.16-1"
    public static func display<T: BinaryInteger>(_ parts: [T]) -> String {
        let p = parts.map(String.init)
        return p.count == 3 ? "\(p[0]).\(p[1])-\(p[2])" : p.joined(separator: ".")
    }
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
