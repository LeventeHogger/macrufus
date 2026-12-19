import Foundation
import RufusCore

/// wue.c ApplyWindowsCustomization(): unattend.xml for Windows To Go (Windows\Panther) or for an installer
/// (boot.wim / $OEM$), the setup.exe wrapper, the LabConfig bypass keys in boot.wim's offline SYSTEM hive and the
/// 'Windows UEFI CA 2023' boot files. boot.wim is opened, updated and rewritten with the in-process wimlib, as in
/// Rufus. MacRufus deviation: there is no RegLoadKey() on macOS, so the extracted SYSTEM hive is edited with
/// RegistryHive (an offline regf editor) instead of being mounted.
struct WindowsCustomization {
    static let secureBootTPMMinRAM = 0x0001, useMS2023Bootloaders = 0x0200, silentInstall = 0x0800
    static let windowsToGo = 0x10000
    static let winPESetupMask = secureBootTPMMinRAM | silentInstall
    static let patchProgressTotal: UInt64 = 207

    let ctx: FormatContext
    let volume: VolumeWriter
    let iso: RufusISO?
    let unattendXML: String

    var root: String { RufusImage.displayRoot }
    func log(_ s: String) { ctx.e.log(s) }
    func patchProgress(_ n: UInt64) { ctx.e.progressInfo(.patch, "MSG_325", n, Self.patchProgressTotal, force: true) }
    var validate: Bool { ctx.job.uefiMediaValidation }

    /// false: ApplyWindowsCustomization() returned FALSE (the reason is in the log). Rufus logs every failure it
    /// meets; anything else that fails here is logged the same way instead of leaving FormatThread with an
    /// ERROR_CANT_PATCH and no reason.
    func apply(flags: Int) throws -> Bool {
        do { return try applyCustomization(flags: flags) } catch {
            log("Error: \(error)")
            return false
        }
    }

    private func applyCustomization(flags inFlags: Int) throws -> Bool {
        var flags = inFlags
        let t = VolumeTarget(volume, displayRoot: root)
        let bootWim = "sources/boot.wim"
        let regPath = "Windows/System32/config/SYSTEM"
        var wimIndex = 2
        var adds: [(source: String, target: String)] = []
        var wim: WimFile?                  // non-nil: update_boot_wim
        var bootWimLocal: String?          // the boot.wim file wimlib works on
        var copyBack = false
        var xml = unattendXML
        let tmp = try ISOSource.tempDir("wue")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let unattendPath = tmp.appendingPathComponent("unattend.xml").path

        log("Applying Windows customization:")
        ctx.e.status("MSG_326")
        if flags & Self.windowsToGo != 0 {
            // CreateDirectoryA("?:\Windows\Panther") + CopyFileA(unattend_xml_path, ..., bFailIfExists = TRUE)
            let dir = "Windows/Panther", dst = dir + "/unattend.xml"
            if !t.exists(dir) {
                do { try volume.makeDirectory(dir) } catch {
                    log("Could not create '\(root)/\(dir)' : \(error)")
                    return false
                }
            }
            guard !t.exists(dst) else {
                log("Could not create '\(root)/\(dst)' : File exists")
                return false
            }
            do { try t.writeFile(dst, Self.textFile(xml)) } catch {
                log("Could not create '\(root)/\(dst)' : \(error)")
                return false
            }
            log("Added '\(root)/\(dst)'")
            return true
        }

        if flags & Self.winPESetupMask != 0 {
            // Back up sources\appraiserres.dll and leave an empty one (in-place upgrades without TPM/SB)
            let src = "sources/appraiserres.dll", dst = "sources/appraiserres.bak"
            var renamed = false
            if t.exists(src) {
                do {
                    if t.exists(dst) { try t.remove(dst) }
                    try t.rename(src, dst)
                    renamed = true
                } catch {
                    log("Could not rename '\(root)/\(src)': \(error)")
                }
            }
            if renamed || !t.exists(src) {
                if renamed { log("Renamed '\(root)/\(src)' → '\(root)/\(dst)'") }
                // CloseHandle(CreateFileU(…)): a failure is not checked
                try? t.writeFile(src, Data())
                log("Created '\(root)/\(src)' placeholder")
                if validate {
                    iso?.md5sumTotalBytes &-= t.size(dst)
                    iso?.modifiedFiles.append("/" + src)
                }
            }
            // The 'setup.exe' wrapper for Windows 11 24H2 in-place upgrades
            if ctx.report.winVersion.build >= 26000, let exe = (try? t.readFile("setup.exe")) ?? nil, !exe.isEmpty {
                let machine = RufusImageScan.peMachine(exe)          // GetPeArch()
                if machine != 0x8664 && machine != 0xAA64 {         // IMAGE_FILE_MACHINE_AMD64 / _ARM64
                    log(String(format: "WARNING: Unsupported arch 0x%x -- in-place upgrade wrapper will not be added", machine))
                } else if t.exists("setup.dll") {
                    log("Could not rename '\(root)/setup.exe': File exists")
                } else if let err = { () -> Error? in
                    do { try t.rename("setup.exe", "setup.dll"); return nil } catch { return error }
                }() {
                    log("Could not rename '\(root)/setup.exe': \(err)")
                } else {
                    log("Renamed '\(root)/setup.exe' → '\(root)/setup.dll'")
                    if let w = FileManager.default.contents(atPath: Paths.resource(machine == 0x8664 ? "setup_x64.exe" : "setup_arm64.exe").path) {
                        if (try? t.writeFile("setup.exe", w)) != nil {
                            log("Created '\(root)/setup.exe' bypass wrapper (from embedded)")
                            if validate {
                                // fopenU(md5sum_path, "ab"): nothing is appended when it cannot be opened
                                if let m = (try? t.readFile("md5sum.txt")) ?? nil {
                                    try? t.writeFile("md5sum.txt", m + Data("00000000000000000000000000000000  ./setup.dll\n".utf8))
                                }
                                iso?.modifiedFiles.append("/setup.exe")
                                iso?.modifiedFiles.append("/setup.dll")
                                iso?.md5sumTotalBytes &+= UInt64(w.count)
                            }
                        } else {
                            log("Could not create '\(root)/setup.exe' bypass wrapper")
                        }
                    } else {
                        log("Could not access embedded 'setup.exe'")
                    }
                }
            }
        }

        patchProgress(0)
        // We only need to alter boot.wim if we have windowsPE data to deal with
        if flags & Self.winPESetupMask != 0 || flags & Self.useMS2023Bootloaders != 0 {
            if validate { iso?.md5sumTotalBytes &-= t.size(bootWim) }
            // wimlib_open_wim(boot.wim, WRITE_ACCESS): in place when macOS has the volume mounted, otherwise on a
            // local copy that is written back afterwards (only the UDF fallback is mounted)
            if let mp = ctx.mountPoint, FileManager.default.fileExists(atPath: mp + "/" + bootWim) {
                bootWimLocal = mp + "/" + bootWim
            } else if t.exists(bootWim) {
                let l = tmp.appendingPathComponent("boot.wim").path
                // FileHandle.write(_:) raises an Objective-C exception on a write error (ENOSPC): the throwing form
                do {
                    guard FileManager.default.createFile(atPath: l, contents: nil) else { throw ISOTargetError("Cannot create \(l)") }
                    let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: l))
                    defer { try? fh.close() }
                    _ = try volume.read(bootWim) { try fh.write(contentsOf: Data($0)) }
                    try fh.close()
                    bootWimLocal = l
                    copyBack = true
                } catch {
                    log("  \(error)")
                }
            }
            wim = bootWimLocal.flatMap { try? WimFile($0, write: true) }
            guard let wim else {
                log("Could not open '\(root)/\(bootWim)'")
                return false
            }
            // Setup image should be index 2 (some "unofficial" ISOs don't have it)
            if wim.resolveImage("2") != 2 {
                log("WARNING: This image appears to be an UNOFFICIAL Windows ISO!")
                log("Rufus recommends that you only use OFFICIAL retail Microsoft Windows images, such as")
                log("the ones that can be downloaded through the download facility of this application.")
                wimIndex = 1
            }
        }

        var hiveMounted = false
        let hiveDir = tmp.appendingPathComponent("hive")
        if flags & Self.secureBootTPMMinRAM != 0, let wim {
            // Try to create the registry keys directly, and fall back to unattend.xml if that fails
            if let hive = openSystemHive(wim, index: wimIndex, path: regPath, dir: hiveDir) {
                hiveMounted = true
                if try createLabConfig(hive.hive, file: hive.file) {
                    adds.append((hive.file, "/" + regPath))
                    // We were successful in creating the keys so remove this part from unattend.xml
                    if flags & Self.winPESetupMask == Self.secureBootTPMMinRAM {
                        // If this is all we used the windowsPE pass for, replace '<settings pass="windowsPE">' with
                        // '<settings pass="disabled">'
                        if let r = Unattend.replaceInTokenData(xml, token: "<settings", src: "windowsPE", rep: "disabled") {
                            xml = r
                        } else {
                            log("WARNING: Could not disable 'WindowsPE' pass from unattend.xml")
                        }
                    } else if let r = Unattend.removingBypassSection(xml) {
                        xml = r
                    } else {
                        log("Failed to remove 'WindowsPE' section from unattend.xml")
                    }
                    // Remove the flag, since the keys were created outside of unattend.xml
                    flags &= ~Self.secureBootTPMMinRAM
                    patchProgress(102)
                }
            } else {
                log("Falling back to creating the registry keys through unattend.xml")
            }
        }
        return try finish(flags: flags, xml: xml, unattendPath: unattendPath, t: t, wim: wim, wimIndex: wimIndex,
                          adds: adds, bootWimLocal: bootWimLocal, copyBack: copyBack, hiveMounted: hiveMounted, tmp: tmp)
    }

    static let offlineHiveName = "RUFUS_OFFLINE_HIVE"

    /// wimlib_extract_paths(wim, wim_index, tmp, "Windows\System32\config\SYSTEM", NO_PRESERVE_DIR_STRUCTURE) and
    /// MountRegistryHive(): nil if either fails. The extracted name may be a symbolic link (a reparse point in the
    /// WIM): WimExtractedFile reads only a regular file, and createLabConfig() replaces it.
    private func openSystemHive(_ wim: WimFile, index: Int, path: String, dir: URL) -> (hive: RegistryHive, file: String)? {
        let file = dir.appendingPathComponent("SYSTEM").path
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try wim.extractPaths(image: index, target: dir.path, paths: ["/" + path], flags: WimFlags.extractNoPreserveDirStructure)
        } catch {
            return nil
        }
        // MountRegistryHive(HKEY_LOCAL_MACHINE, offline_hive_name, tmp_path[1])
        // MacRufus deviation: Rufus extracts SYSTEM alone; a dirty one (its last changes only in SYSTEM.LOG1/LOG2)
        // gets its logs replayed, so that it holds what WinPE would load from the unmodified boot.wim
        do {
            let primary = try WimExtractedFile.read(file)
            let h = try RegistryHiveLog.load(primary, name: file, readLog: { ext in
                (try? wim.extractPaths(image: index, target: dir.path, paths: ["/" + path + ext],
                                       flags: WimFlags.extractNoPreserveDirStructure))
                    .flatMap { try? WimExtractedFile.read(file + ext) }
            }, log: log)
            log("Mounted offline registry hive '\(file)' to 'HKLM\\\(Self.offlineHiveName)'")
            patchProgress(101)
            return (h, file)
        } catch {
            log("Could not mount offline registry hive '\(file)': \(error)")
            return nil
        }
    }

    /// RegOpenKeyEx(HKLM\SYSTEM\Setup) + RegCreateKeyEx(LabConfig) + RegSetValueEx(bypass_name[i], 1), then
    /// RegUnLoadKey() (the hive file written back). false = "goto copy_unattend".
    private func createLabConfig(_ hive: RegistryHive, file: String) throws -> Bool {
        guard let setup = hive.key("Setup") else {
            log("Could not open 'HKLM\\SYSTEM\\Setup' registry key: The system cannot find the file specified.")
            return false
        }
        let lab: RegistryHive.Key
        do { lab = try hive.createKey(setup, "LabConfig") } catch {
            log("Could not create 'HKLM\\SYSTEM\\Setup\\LabConfig' registry key: \(error)")
            return false
        }
        for n in Unattend.bypassNames {
            do { try hive.setDWORD(lab, n, 1) } catch {
                log("Could not set 'HKLM\\SYSTEM\\Setup\\LabConfig\\\(n)' registry key: \(error)")
                return false
            }
            log("Created 'HKLM\\SYSTEM\\Setup\\LabConfig\\\(n)' registry key")
        }
        do { try WimExtractedFile.replace(file, with: hive.data()) } catch {
            log("Could not write the offline registry hive: \(error)")
            return false
        }
        return true
    }

    /// The answer file as CreateUnattendXml() writes it: fopen(path, "w") is a text-mode stream, so every "\n"
    /// reaches the file as CRLF (later edits by replace_in_token_data() and write_file() keep the CRLFs).
    static func textFile(_ xml: String) -> Data {
        Data(xml.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8)
    }

    /// copy_unattend: … out: of ApplyWindowsCustomization()
    private func finish(flags: Int, xml: String, unattendPath: String, t: VolumeTarget, wim: WimFile?, wimIndex: Int,
                        adds inAdds: [(source: String, target: String)], bootWimLocal: String?, copyBack: Bool,
                        hiveMounted: Bool, tmp: URL) throws -> Bool {
        let bootWim = "sources/boot.wim"
        var adds = inAdds
        // Every `return false` is a `goto out`: boot.wim is still updated with what was added so far
        func copyUnattend() throws -> Bool {
            try Self.textFile(xml).write(to: URL(fileURLWithPath: unattendPath))
            if flags & Self.winPESetupMask != 0 {
                // Copy the answer file to the root of boot.wim as Autounattend.xml (Setup carries it to
                // %WINDIR%\Panther\unattend.xml for the later passes)
                guard wim != nil else { return false }
                adds.append((unattendPath, "/Autounattend.xml"))
                log("Added 'Autounattend.xml' to '\(root)/\(bootWim)'")
            } else {
                // No windowsPE section: \sources\$OEM$\$$\Panther\unattend.xml gets copied to %WINDIR%\Panther
                let dir = "sources/$OEM$/$$/Panther"
                // SHCreateDirectoryExA() returns ERROR_ALREADY_EXISTS for a directory that is there, and Rufus
                // then gives up (wue.c:1345-1350)
                guard !t.exists(dir) else {
                    log("Error: Could not create directory '\(root)/\(dir)': \(Localization.windowsErrorString(183))")
                    return false
                }
                volume.makeDirectories(dir)
                guard t.exists(dir) else {
                    log("Error: Could not create directory '\(root)/\(dir)'")
                    return false
                }
                let dst = dir + "/unattend.xml"
                guard !t.exists(dst) else {
                    log("Could not create '\(root)/\(dst)': File exists")
                    return false
                }
                do { try t.writeFile(dst, Self.textFile(xml)) } catch {
                    log("Could not create '\(root)/\(dst)': \(error)")
                    return false
                }
                log("Created '\(root)/\(dst)'")
            }
            patchProgress(103)

            if flags & Self.useMS2023Bootloaders != 0 && flags & Self.windowsToGo == 0 {
                guard let wim else { return false }
                replaceMS2023Bootloaders(wim, index: wimIndex, t: t, tmp: tmp)
            }
            return true
        }
        var result: Bool
        do { result = try copyUnattend() } catch {
            log("Error: \(error)")
            result = false
        }

        // out:
        if hiveMounted {
            // UnmountRegistryHive(): the hive file was written by createLabConfig()
            log("Unmounted offline registry hive 'HKLM\\\(Self.offlineHiveName)'")
            patchProgress(104)
        }
        if let wim, let b = bootWimLocal {
            log("Updating '\(root)/\(bootWim)[\(wimIndex)]'...")
            do {
                // WIMLIB_WRITE_FLAG_UNSAFE_COMPACT: keep boot.wim in its original clusters (AMI NTFS bug)
                try wim.addFiles(image: wimIndex, adds)
                try wim.overwrite(flags: WimFlags.writeUnsafeCompact)
                if copyBack { try RufusImageCopy.copy(volume, local: b, rel: bootWim) }
            } catch {
                log("Error: Failed to update \(root)/\(bootWim)")
                if let w = error as? WimError { log("  \(w.message)") } else { log("  \(error)") }
                result = false
            }
            if validate {
                iso?.md5sumTotalBytes &+= t.size(bootWim)
                iso?.modifiedFiles.append("/" + bootWim)
            }
            ctx.e.progressInfo(.patch, "MSG_325", Self.patchProgressTotal, Self.patchProgressTotal)
        }
        return result
    }

    /// The 'Windows UEFI CA 2023' signed boot files from boot.wim's Windows\Boot\EFI_EX and Fonts_EX
    private func replaceMS2023Bootloaders(_ wim: WimFile, index: Int, t: VolumeTarget, tmp: URL) {
        let ex = tmp.appendingPathComponent("ms2023")
        try? FileManager.default.createDirectory(at: ex, withIntermediateDirectories: true)
        let flags = WimFlags.extractNoACLs | WimFlags.extractNoPreserveDirStructure
        do {
            try wim.extractPaths(image: index, target: ex.path, paths: ["/Windows/Boot/EFI_EX"], flags: flags)
            try wim.extractPaths(image: index, target: ex.path, paths: ["/Windows/Boot/Fonts_EX"], flags: flags)
        } catch {
            log("Could not extract 2023 signed UEFI bootloaders - Ignoring option")
            return
        }
        var replaced = 0
        let fm = FileManager.default
        let fontsDir = (try? fm.contentsOfDirectory(atPath: ex.path))?.first { $0.caseInsensitiveCompare("fonts_EX") == .orderedSame }
        for f in (fontsDir.flatMap { try? fm.contentsOfDirectory(atPath: ex.appendingPathComponent($0).path) } ?? []).sorted() {
            let local = ex.appendingPathComponent(fontsDir!).appendingPathComponent(f).path
            // "?:\efi\microsoft\boot\fonts_EX\xyz_EX.ttf" with every "_EX" removed
            let rep = "efi/microsoft/boot/fonts_EX/\(f)".replacingOccurrences(of: "_EX", with: "")
            if validate { iso?.md5sumTotalBytes &-= t.size(rep) }
            do {
                try RufusImageCopy.copy(volume, local: local, rel: rep, within: ex.path)
                replaced += 1
                if validate {
                    iso?.md5sumTotalBytes &+= fileSize(local)
                    iso?.modifiedFiles.append("/" + rep)
                }
            } catch {
                log("WARNING: Could not copy '\(root)/efi/microsoft/boot/fonts_EX/\(f)': \(error)")
            }
        }
        let efiEx = (try? fm.contentsOfDirectory(atPath: ex.path))?.first { $0.caseInsensitiveCompare("EFI_EX") == .orderedSame } ?? "EFI_EX"
        let bootmgfw = ex.appendingPathComponent(efiEx).appendingPathComponent("bootmgfw_EX.efi").path
        for a in RufusISO.efiArchname.dropFirst() {
            let p = "efi/boot/boot\(a).efi"
            guard t.exists(p) else { continue }
            if validate { iso?.md5sumTotalBytes &-= t.size(p) }
            do {
                try RufusImageCopy.copy(volume, local: bootmgfw, rel: p, within: ex.path)
                replaced += 1
                if validate {
                    iso?.md5sumTotalBytes &+= fileSize(bootmgfw)
                    iso?.modifiedFiles.append("/" + p)
                }
            } catch {
                log("WARNING: Could not replace 'boot\(a).efi': \(error)")
            }
            break
        }
        let bootmgr = ex.appendingPathComponent(efiEx).appendingPathComponent("bootmgr_EX.efi").path
        if FileManager.default.fileExists(atPath: bootmgr) {      // 26H2 doesn't have a bootmgr.efi in EFI_EX
            if validate { iso?.md5sumTotalBytes &-= t.size("bootmgr.efi") }
            do {
                try RufusImageCopy.copy(volume, local: bootmgr, rel: "bootmgr.efi", within: ex.path)
                replaced += 1
                if validate {
                    iso?.md5sumTotalBytes &+= t.size("bootmgr.efi")
                    iso?.modifiedFiles.append("/bootmgr.efi")
                }
            } catch {
                log("WARNING: Could not replace 'bootmgr.efi': \(error)")
            }
        }
        if replaced != 0 {
            log("Replaced \(replaced) EFI bootloader files with 'Windows UEFI CA 2023' compatible versions.")
            log("Note that to boot this media, you must have a system where the 'Windows UEFI CA 2023'")
            log("Secure Boot certificate has been installed.")
            log("If needed, this can be accomplished using Mosby [https://github.com/pbatard/Mosby],")
            log("which can be found, ready to use, in the UEFI Shell ISO images downloaded by Rufus.")
        }
    }

    func fileSize(_ p: String) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: p)[.size] as? NSNumber)?.uint64Value ?? 0
    }

}

/// CopyFileU(local, target, FALSE): replace the volume file with a local file
enum RufusImageCopy {
    /// MacRufus deviation: the helper runs as root, and what wimlib extracts from a WIM may be a symbolic link (to a
    /// file only root can read): only a regular file is copied, and with `within`, no directory between `within`
    /// and the file may be a link either.
    static func copy(_ v: VolumeWriter, local: String, rel: String, within: String? = nil) throws {
        if let base = within {
            guard local.hasPrefix(base + "/") else { throw ISOTargetError("'\(local)' is not in '\(base)'") }
            var p = base
            for c in local.dropFirst(base.count + 1).split(separator: "/").dropLast() {
                p += "/" + c
                var st = stat()
                guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw ISOTargetError("'\(p)' is not a directory") }
            }
        }
        let fd = open(local, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw ISOTargetError("Cannot read \(local): \(String(cString: strerror(errno)))") }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? fh.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw ISOTargetError("'\(local)' is not a file") }
        if v.exists(rel) { try v.remove(rel) }
        let sink = try v.createFile(rel, size: UInt64(st.st_size))
        while let d = try fh.read(upToCount: 1 << 20), !d.isEmpty { try d.withUnsafeBytes { try sink.write($0) } }
        try sink.close()
    }
}
