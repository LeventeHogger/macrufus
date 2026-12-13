import Foundation

/// Where macOS' privacy protection (TCC, System Settings > Privacy & Security) lets the user allow what it refused.
public enum PrivacyArea: String, Codable, Sendable, CaseIterable {
    case desktop, documents, downloads, removableVolumes, networkVolumes, fullDiskAccess
}

/// MacRufus (no Windows counterpart): telling a file or a drive that macOS' privacy protection refused apart from an
/// ordinary failure, and saying what to allow. TCC refuses with EPERM ("Operation not permitted") where file
/// permissions refuse with EACCES, so only EPERM counts. The setting that grants access follows from where the path
/// is: the Desktop, Documents and Downloads folders and removable or network volumes each have a switch under
/// Files & Folders; anything else (other people's folders, app data) needs Full Disk Access.
public enum PrivacyAccess {
    public enum VolumeKind: Equatable, Sendable { case system, removable, network, other }

    /// The area that refused `path` with `error` (an errno), nil when the error is not a privacy refusal. `home` is
    /// the user's home folder (the helper runs as root: not its own).
    public static func area(forDenied path: String, error: Int32, home: String) -> PrivacyArea? {
        guard error == EPERM else { return nil }
        if path.hasPrefix("/dev/") { return .removableVolumes }
        return area(for: path, home: home, volume: volumeKind(path))
    }

    /// The area for a path on a volume of `volume` kind
    public static func area(for path: String, home: String, volume: VolumeKind) -> PrivacyArea {
        let p = (path as NSString).standardizingPath
        let h = (home as NSString).standardizingPath
        for (folder, area) in [("Desktop", PrivacyArea.desktop), ("Documents", .documents), ("Downloads", .downloads)] {
            let f = h + "/" + folder
            if p == f || p.hasPrefix(f + "/") { return area }
        }
        switch volume {
        case .removable: return .removableVolumes
        case .network: return .networkVolumes
        case .system, .other: return .fullDiskAccess
        }
    }

    /// The kind of volume holding `path` (or its nearest existing parent, for a file to create)
    public static func volumeKind(_ path: String) -> VolumeKind {
        var p = path
        var fs = statfs()
        while statfs(p, &fs) != 0 {
            let parent = (p as NSString).deletingLastPathComponent
            guard parent != p, !parent.isEmpty else { return .other }
            p = parent
        }
        if fs.f_flags & UInt32(MNT_LOCAL) == 0 { return .network }
        let mount = withUnsafePointer(to: &fs.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
        if mount == "/" || mount == "/System/Volumes/Data" { return .system }
        let v = try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey])
        if v?.volumeIsInternal == false || v?.volumeIsRemovable == true || v?.volumeIsEjectable == true { return .removable }
        return .other
    }

    /// The user's home folder for `uid` (the helper's own HOME is root's)
    public static func home(uid: uid_t) -> String {
        if let pw = getpwuid(uid), let d = pw.pointee.pw_dir { return String(cString: d) }
        return NSHomeDirectory()
    }

    /// The explanation for the error dialog, in the selected language (MacRufusStrings, English fallback)
    public static func message(_ area: PrivacyArea, path: String, loc: Localization) -> String {
        area == .fullDiskAccess ? loc.extra("privacy_full", .s(path))
            : loc.extra("privacy_denied", .s(path), .s(loc.extra("privacy_" + area.rawValue)))
    }
}
