import Foundation

// Entry point of the image scanner: port of rufus.c ImageScanThread() (minus its UI calls), with
// iso.c ExtractISO(scan_only=TRUE) (RufusISO), vhd.c IsBootableImage()/IsCompressedBootableImage() and
// wue.c PopulateWindowsVersion().

public struct ScanOptions: Codable, Sendable {
    public var enableJoliet = true          // Alt-J
    public var enableRockRidge = true       // Alt-K
    public var enableISO = true             // Alt-I (off ⇒ ISOHybrids are DD only)
    public var ignoreBootMarker = false     // Alt-M
    public var sizeUnits = SizeUnits.english  // the selected language's, for SizeToHumanReadable(…, FALSE, …) lines
    public var expertMode = false           // Ctrl-Alt-E: IsRevokedByCert()
    public var usbDebug = false             // Alt-.: uuprintf()
    public init() {}
}

/// Thrown by `RufusImageScan.scan` when it was cancelled by the time ImageScanThread checks ErrorStatus
/// (rufus.c:1347). `report` is what the scan had found by then; its `isBootableImg` picks the notification.
public struct ImageScanCancelled: Error {
    public let report: ImgReport
}

public enum RufusImageScan {
    /// uprintf() sink for the scan (the Rufus log). Set by the GUI; nil = silent.
    nonisolated(unsafe) public static var log: ((String) -> Void)?

    static let wimMagic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    static let archName = ["unknown", "x86_32", "x86_64", "ARM", "ARM64", "IA64", "RISC-V 64", "LoongArch 64", "EBC"]

    /// Scans an image file the way Rufus does and returns its RUFUS_IMG_REPORT.
    /// `progress` is 0…1 (Rufus shows MSG_202 "Scanning image..." while scanning, with a marquee bar).
    ///
    /// The caller (GUI) still applies the UI parts of ImageScanThread: the "failed to scan" notification when
    /// `imageSize == 0 || (!isISO && !isDDBootable && !isWindowsImg)`, the truncated-ISO warning, and the
    /// "ISOHybrid in DD mode" notification that clears `isISO`.
    ///
    /// `isCancelled` is ErrorStatus == RUFUS_ERROR(ERROR_CANCELLED), set by CLOSE during the scan
    /// (rufus.c:2363-2368): the ISO walk polls it (iso.c:677, 846), and the scan throws ImageScanCancelled where
    /// ImageScanThread checks it (rufus.c:1347). A cancellation after that point is ignored, as in Rufus.
    public static func scan(path: String, options: ScanOptions = ScanOptions(),
                            progress: @escaping (Double) -> Void = { _ in },
                            isCancelled: @escaping () -> Bool = { false }) throws -> ImgReport {
        let uprintf: (String) -> Void = { s in log?(s) }
        let size = options.sizeUnits
        progress(0)
        // ExtractISO(image_path, "", TRUE)
        let iso = RufusISO(imagePath: path)
        iso.usbDebug = options.usbDebug
        iso.enableJoliet = options.enableJoliet
        iso.enableRockRidge = options.enableRockRidge
        iso.enableISO = options.enableISO
        iso.log = uprintf
        iso.isCancelled = isCancelled
        let isISO = iso.scan()
        var r = iso.report
        r.isISO = isISO
        progress(0.5)
        // IsBootableImage()
        r.isBootableImg = isBootableImage(path, &r, ignoreBootMarker: options.ignoreBootMarker, log: uprintf)
        if r.wininstIndex > 0 || r.isWindowsImg {
            populateWindowsVersion(path, &r, mask: iso.extensionMask, log: uprintf)
        }
        if isCancelled() {
            progress(1)
            throw ImageScanCancelled(report: r)
        }
        if r.imageSize == 0 || (!r.isISO && r.isBootableImg <= 0 && !r.isWindowsImg) {
            progress(1)
            return r
        }

        if r.isWindowsImg {
            // The line about a missing boot manager is for a file that was extracted (rufus.c:1379-1390)
            if let arch = windowsImageBootmgrArch(path) {
                if arch != 0 {
                    uprintf("  Image contains a\(arch == 6 ? "" : "n") \(archName[Int(arch)]) EFI boot manager")
                    r.hasEFI = 1 | UInt16(1) << UInt16(arch)
                    r.hasBootmgrEFI = true
                    r.wininstIndex = 1
                } else {
                    uprintf("  Image does not contain an EFI boot manager")
                }
            }
            var v = ""
            if r.winVersion.major != 0 {
                v = r.winVersion.minor == 0
                    ? " \(r.winVersion.major) (Build \(r.winVersion.build).\(r.winVersion.revision))"
                    : " \(r.winVersion.major).\(r.winVersion.minor) (Build \(r.winVersion.build).\(r.winVersion.revision))"
            }
            uprintf("  Image is a \(r.hasEFI != 0 ? "" : "NON-")UEFI bootable Windows\(v) installation image")
        } else if r.isDDBootable {
            if r.isBootableImg == 2 {
                uprintf("  Image is a FORCED non-bootable image")
            } else {
                let compressed = r.compressionType != Bled.none && r.compressionType < Bled.max
                uprintf("  Image is a \(compressed ? "compressed " : "")bootable \(r.isVHD ? "VHD" : "disk") image")
            }
            // rufus.c:1404
            if r.projectedSize > 0 { uprintf("  Size: \(size.format(r.projectedSize)) (Projected)") }
        }

        if r.isISO {
            SecureBootInfo.getBootloaderInfo(path, &r, mask: iso.extensionMask, size: size, expertMode: options.expertMode,
                                             usbDebug: options.usbDebug, log: uprintf)
            displayISOProps(r, size: size, log: uprintf)
            let redhat8 = ["^AlmaLinux-[8-9].*", "^Fedora.*-3[3-9].*", "^CentOS.*-[8-9].*", "^Circle.*-[8-9].*",
                           "^OL-[8-9].*", "^RHEL-[8-9].*", "^Rocky-[8-9].*", "^MIRACLE-LINUX-[8-9].*"]
            for p in redhat8 where !r.rh8Derivative {
                if r.label.range(of: p, options: .regularExpression) != nil { r.rh8Derivative = true }
            }
            for s in ["Install-SUSE", "Install-LEAP", "openSUSE-Tumbleweed"] where r.label.hasPrefix(s) {
                r.disableISO = true
                break
            }
            if r.hasGrub2 & 0x80 != 0 {
                if (r.hasGrub2FS & 0x7) == 0 || (r.has4GBFile != 0 && (r.hasGrub2FS & 0x6) == 0) { r.disableISO = true }
            }
        }
        progress(1)
        return r
    }

    // MARK: vhd.c

    /// IsBootableImage(): 0 non-bootable, 1 bootable, 2 forced bootable, < 0 error
    static func isBootableImage(_ path: String, _ r: inout ImgReport, ignoreBootMarker: Bool, log: (String) -> Void) -> Int8 {
        log("Disk image analysis:")
        guard let fh = FileHandle(forReadingAtPath: path) else {
            log("  Could not open image '\(path)'")
            return -1
        }
        defer { try? fh.close() }
        var bootable: Int8 = isCompressedBootableImage(path, &r, ignoreBootMarker: ignoreBootMarker, log: log) != 0 ? 1 : 0
        if r.compressionType == Bled.none {
            // AnalyzeMBR(handle, "  Image", FALSE) (vhd.c:184)
            bootable = RufusMBRAnalysis.analyze(fd: fh.fileDescriptor, sectorSize: 512, targetName: "  Image", log: log)
                ? 1 : (ignoreBootMarker ? 2 : 0)
        }
        guard let size = try? fh.seekToEnd() else {
            log("  Could not get image size")
            return -2
        }
        r.imageSize = size
        if r.projectedSize == 0 { r.projectedSize = size }
        try? fh.seek(toOffset: 0)
        let magic = (try? fh.read(upToCount: 8)) ?? Data()
        r.isWindowsImg = [UInt8](magic) == wimMagic
        return bootable
    }

    /// IsCompressedBootableImage(): sets compression_type, projected_size, is_vhd.
    static func isCompressedBootableImage(_ path: String, _ r: inout ImgReport, ignoreBootMarker: Bool,
                                          log: (String) -> Void) -> Int8 {
        r.compressionType = Bled.none
        guard path.utf8.count > 4 else { return 0 }
        let type = Bled.compressionType(forPath: path)
        guard type != Bled.none else { return 0 }
        r.compressionType = type
        var buf: Data?
        if type < Bled.max {
            let dc = Bled.uncompressedSize(path, type: type)
            if dc > 0 { r.projectedSize = UInt64(dc) }
            buf = Bled.uncompressPrefix(path, type: type, size: 512)
        } else if type == Bled.ffu {
            // has_ffu_support is always TRUE: MacRufus applies FFU images itself (FFU.swift). As in vhd.c, an FFU
            // is GPT based, so the "SignedImage " signature stands in for the boot marker; the projected size
            // stays at the file size.
            guard let fh = FileHandle(forReadingAtPath: path) else {
                log("Could not open \(path): \(errno)")
                return 0
            }
            defer { try? fh.close() }
            r.isVHD = true
            var b = (try? fh.read(upToCount: 512)) ?? Data()
            if b.count == 512 && [UInt8](b[4..<16]) == FFU.securitySignature {
                b[0x1FE] = 0x55
                b[0x1FF] = 0xAA
            }
            buf = b
        } else {
            // VhdMountImageAndGetSize(): an image the virtual disk service refuses is logged and is not bootable
            do {
                let v = try VirtualDiskReader(path: path)
                r.isVHD = true
                r.projectedSize = v.size
                var d = Data(count: 512)
                let ok: Bool = d.withUnsafeMutableBytes { p in (try? v.read(into: p, at: 0)) != nil }
                buf = ok ? d : nil
            } catch {
                log("Could not open image '\(path)': \(error)")
            }
        }
        guard let b = buf, b.count == 512 else { return 0 }
        if b[510] == 0x55 && b[511] == 0xAA { return 1 }
        return ignoreBootMarker ? 2 : 0
    }

    // MARK: wue.c PopulateWindowsVersion()

    static func populateWindowsVersion(_ path: String, _ r: inout ImgReport, mask: UInt8, log: (String) -> Void) {
        r.winVersion = WinVersion()
        let res: Result<WimFileInfo, WimError>
        if r.isWindowsImg {
            res = WimReader.info(path: path)
        } else {
            res = WimReader.info(image: path, path: "/" + String(r.wininstPath[0].dropFirst(3)), mask: mask)
        }
        switch res {
        case .failure(let e):
            log("Could not open WIM: Error \(e.code)")
        case .success(let w):
            guard let x = WimXML(w.xml) else { log("Could not read WIM XML index: Error 33"); return }
            r.winVersion = x.windowsVersion(index: 0)
            // MacRufus: the editions for the WUE/Windows To Go dialogs (GetEditions() reads the same XML)
            r.wimImages = x.images.map { i in
                WimImageInfo(index: i.index, name: i.name ?? "",
                             displayName: i.displayName ?? i.description ?? "",
                             arch: WimXML.archName(i.arch), build: Int(i.build ?? "") ?? 0, languages: i.languages)
            }
        }
    }

    /// WimExtractFile(image_path, 1, "Windows\Boot\EFI\bootmgr.efi") + FindArch()
    static func windowsImageBootmgrArch(_ wim: String) -> UInt8? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("macrufus-wim-\(getpid())-\(UInt32.random(in: 0...UInt32.max))")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let w = try? WimFile(wim),
              (try? w.extractPaths(image: 1, target: tmp.path, paths: ["/Windows/Boot/EFI/bootmgr.efi"],
                                   flags: WimFlags.extractNoPreserveDirStructure)) != nil,
              let d = try? WimExtractedFile.read(tmp.appendingPathComponent("bootmgr.efi").path) else { return nil }
        return peArch(d)
    }

    /// rufus.c FindArch()/MachineToArch() on a PE buffer
    public static func peArch(_ d: Data) -> UInt8 {
        switch peMachine(d) {
        case 0x014C: return 1
        case 0x8664: return 2
        case 0x01C0: return 3        // IMAGE_FILE_MACHINE_ARM alone (rufus.c:1181-1203)
        case 0xAA64: return 4
        case 0x0200: return 5
        case 0x5064: return 6
        case 0x6264: return 7
        case 0x0EBC: return 8
        default: return 0
        }
    }

    /// The PE header's FileHeader.Machine (IMAGE_FILE_MACHINE_*), 0 if there is no PE header (parser.c
    /// GetPeArch(); FindArch() reads the same field)
    public static func peMachine(_ d: Data) -> UInt16 {
        let b = [UInt8](d)
        guard b.count > 0x40, b[0] == 0x4D, b[1] == 0x5A else { return 0 }
        let lfanew = Int(b[0x3C]) | Int(b[0x3D]) << 8 | Int(b[0x3E]) << 16 | Int(b[0x3F]) << 24
        guard lfanew > 0, lfanew + 6 <= b.count, b[lfanew] == 0x50, b[lfanew + 1] == 0x45 else { return 0 }
        return UInt16(b[lfanew + 4]) | UInt16(b[lfanew + 5]) << 8
    }

    // MARK: rufus.c DisplayISOProps() (log part)

    static func displayISOProps(_ r: ImgReport, size: SizeUnits, log: (String) -> Void) {
        log("ISO label: '\(r.label)'")
        if r.winVersion.major != 0 {
            if r.winVersion.minor == 0 {
                log("  Detected: Windows \(r.winVersion.major) ISO (Build \(r.winVersion.build).\(r.winVersion.revision))")
            } else {
                log("  Detected: Windows \(r.winVersion.major).\(r.winVersion.minor) ISO (Build \(r.winVersion.build).\(r.winVersion.revision))")
            }
        }
        // rufus.c:1099-1108: SizeToHumanReadable(…, FALSE, FALSE), the selected language's units
        log("  Size: \(size.format(r.projectedSize)) (Projected)")
        if r.mismatchSize > 0 {
            log("  ERROR: Detected that file on disk has been truncated by \(size.format(UInt64(r.mismatchSize)))!")
        } else if r.mismatchSize < 0 {
            log("  Note: File on disk is larger than reported ISO size by \(size.format(UInt64(-r.mismatchSize)))...")
        }
        if r.has4GBFile != 0 { log("  Has a >4GB file") }
        if r.hasLongFilename { log("  Has a >64 chars filename") }
        if r.hasDeepDirectories { log("  Has a Rock Ridge deep directory") }
        if r.hasSyslinux { log("  Uses: Syslinux/Isolinux v\(r.slVersionStr)") }
        if r.hasSyslinux && (r.slVersion >> 8) < 5 {
            for i in 0..<RufusISO.oldC32Name.count where r.hasOldC32[i] { log("    With an old \(RufusISO.oldC32Name[i])") }
        }
        if r.hasKolibriOS { log("  Uses: KolibriOS") }
        if r.hasReactOS { log("  Uses: ReactOS") }
        if r.hasGrub4dos { log("  Uses: Grub4DOS") }
        if r.hasGrub2 != 0 { log("  Uses: GRUB2 (\(r.grub2Version))") }
        if r.hasEFI == 0x80 {
            log("  Uses: EFI (through '\(r.efiImgPath)')")
        } else if r.hasEFI != 0 {
            // rufus.c:1128-1130
            let secureBoot = r.hasSecurebootBootloader == 0 ? ""
                : (r.isCA2023Signed ? "with Secure Boot (CA 2023)" : "with Secure Boot (CA 2011)")
            log("  Uses: UEFI \(r.hasWin7EFI ? "(win7_x64)" : secureBoot)")
        }
        if r.hasAnyBootmgr {
            log("  Uses: Bootmgr (\(r.hasBootmgr ? (r.hasBootmgrEFI ? "BIOS and UEFI" : "BIOS only") : "UEFI only"))")
        }
        if r.hasWinPE { log("  Uses: WinPE \(r.usesMinint ? "(with /minint)" : "")") }
        if r.hasWininst {
            let p = r.wininstPath[0]
            let inst = r.wininstIndex > 1 ? " [\(r.wininstIndex)/#]" : ""
            let v = r.wininstVersion
            log("  Uses: Install.\(p.suffix(3))\(inst) (version \((v >> 24) & 0xFF).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF)\(v >= 0x000E0000 ? "+" : ""))")
        }
        if r.needsNTFS {
            log("  Note: This ISO uses symbolic links and was not designed to work without them.\r\n" +
                "  Because of this, only NTFS will be allowed as the target file system.")
        } else {
            if r.hasSymlinks != 0 { log("  Note: This ISO uses symbolic links, which may not be replicated due to file system") }
            if r.hasSymlinks == 1 { log("  limitations. Because of this, some features from this image may not work...") }
            if r.hasSymlinks == 2 {
                log("  limitations. Because of this, the size required for the target media may be much\r\n" +
                    "  larger than size of the ISO...")
            }
        }
    }
}
