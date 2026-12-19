import Foundation
import CMsSys

/// drive.c AnalyzeMBR(): names the boot record at the start of a drive or image, with Rufus' ms-sys tests.
public enum RufusMBRAnalysis {
    /// known_mbr[] (drive.c:1426-1441)
    static let knownMBR: [((UnsafeMutablePointer<FILE>) -> Int32, String)] = [
        ({ is_dos_mbr($0) }, "DOS/NT/95A"),
        ({ is_dos_f2_mbr($0) }, "DOS/NT/95A (F2)"),
        ({ is_95b_mbr($0) }, "Windows 95B/98/98SE/ME"),
        ({ is_2000_mbr($0) }, "Windows 2000/XP/2003"),
        ({ is_vista_mbr($0) }, "Windows Vista"),
        ({ is_win7_mbr($0) }, "Windows 7"),
        ({ is_rufus_mbr($0) }, "Rufus"),
        ({ is_syslinux_mbr($0) }, "Syslinux"),
        ({ is_isolinux_mbr($0) }, "Isolinux"),
        ({ is_reactos_mbr($0) }, "ReactOS"),
        ({ is_kolibrios_mbr($0) }, "KolibriOS"),
        ({ is_grub4dos_mbr($0) }, "Grub4DOS"),
        ({ is_grub2_mbr($0) }, "Grub 2.0"),
        ({ is_zero_mbr_not_including_disk_signature_or_copy_protect($0) }, "Zeroed"),
    ]

    /// Returns true if the target seems bootable. `fd` is read with pread() from offset 0.
    public static func analyze(fd: Int32, sectorSize: UInt64, targetName: String, log: (String) -> Void) -> Bool {
        // MacRufus deviation: a file shorter than a sector has no boot marker. ms-sys goes on after a short read,
        // and Rufus then tests whatever its buffer held before.
        var st = stat()
        if fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, UInt64(st.st_size) < sectorSize {
            log("\(targetName) does not have a Boot Marker")
            return false
        }
        set_bytes_per_sector(UInt(sectorSize))
        var f = ms_sys_fd(fd, 0)
        return withUnsafeMutablePointer(to: &f) { p -> Bool in
            let fp = ms_sys_fp(p)!
            if is_br(fp) == 0 {
                log("\(targetName) does not have a Boot Marker")
                return false
            }
            for (fn, name) in knownMBR where fn(fp) != 0 {
                log("\(targetName) has a \(name) Master Boot Record")
                return true
            }
            log("\(targetName) has an unknown Master Boot Record")
            return true
        }
    }
}
