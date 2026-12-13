import Foundation
import RufusCore

/// The boot files: embedded ones (Rufus' res/, bundled under Resources/) and the ones the GUI downloaded before START
/// (BootCheckThread, see RufusCore BootDownloads) into FormatJob.downloadDir, checked with read_signed_file().
///
/// The download directory belongs to the user: its files are read with the user's permissions, never through a
/// symbolic link, and only regular files (UserFiles.read()).
struct BootFiles {
    let resources: URL
    let downloadDir: String?
    var owner: (uid: uid_t, gid: gid_t) = (0, 0)
    let log: (String) -> Void

    func embedded(_ rel: String) throws -> Data {
        let u = resources.appendingPathComponent(rel)
        guard let d = FileManager.default.contents(atPath: u.path) else {
            log("Could not access '\(rel)'")
            throw IOErr("Missing resource '\(rel)'")
        }
        return d
    }

    /// read_signed_file() on <downloadDir>/<rel>
    func downloaded(_ rel: String) -> Data? {
        guard let d = downloadDir else { return nil }
        let o = owner
        return RufusSignature.readSignedFile(d + "/" + rel, log: log) { p, max in UserFiles.read(p, maxSize: max, uid: o.uid, gid: o.gid) }
    }

    /// An unsigned download (diskcopy.dll, checked against its hash by the caller)
    func downloadedUnsigned(_ rel: String, maxSize: Int) -> Data? {
        guard let d = downloadDir else { return nil }
        return UserFiles.read(d + "/" + rel, maxSize: maxSize, uid: owner.uid, gid: owner.gid)
    }

    /// _accessU(<downloadDir>/<rel>, 0)
    func downloadedExists(_ rel: String) -> Bool {
        guard let d = downloadDir else { return false }
        return UserFiles.exists(d + "/" + rel, uid: owner.uid, gid: owner.gid)
    }

    func downloadedPath(_ rel: String) -> String { (downloadDir ?? "") + "/" + rel }

    /// grub2_buf: the core.img BootCheckThread loaded for the ISO's GRUB version (MBR + BIOS target only), or nil.
    func grub2Core(_ job: FormatJob, _ r: ImgReport) -> Data? {
        guard job.bootType == .image, job.partitionStyle == .mbr, job.targetType == .bios, r.hasGrub2 != 0,
              !r.grub2Version.isEmpty, r.grub2Version != EmbeddedBootVersions.grub2 else { return nil }
        return downloaded(BootDownloads.grub2CorePath(r.grub2Version))
    }

    /// syslinux_ldlinux_buf[] from BootCheckThread: the downloaded ldlinux.sys/.bss for a v5+ ISO whose Syslinux
    /// differs from the embedded one, or nil (then InstallSyslinux() uses the embedded resources).
    func downloadedLdlinux(_ job: FormatJob, _ r: ImgReport) -> (sys: Data, bss: Data)? {
        guard job.bootType == .image, job.partitionStyle == .mbr, job.targetType == .bios, r.hasSyslinux, r.slVersion >> 8 >= 5,
              r.slVersion != EmbeddedBootVersions.syslinux[1] || r.slVersionExt != EmbeddedBootVersions.syslinuxExt[1],
              let s = downloaded(BootDownloads.ldlinuxPath(r, ext: "sys")),
              let b = downloaded(BootDownloads.ldlinuxPath(r, ext: "bss")) else { return nil }
        return (s, b)
    }
}
