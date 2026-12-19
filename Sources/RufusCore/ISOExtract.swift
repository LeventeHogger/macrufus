import Foundation
import CCdio

// Port of Rufus 4.16 src/iso.c: ExtractISO() (scan and extraction), check_iso_props(), fix_config(),
// udf_extract_files(), iso_extract_files(), GetGrubVersion(), GetGrubFs(), GetEfiBootInfo(), DumpFatDir().
// The traversal runs on Rufus' own libcdio (CCdio), so directory order, name translation (Joliet/Rock Ridge/UDF)
// and the El-Torito "[BOOT]" entries are the same as on Windows.

/// Where extracted files go. Paths are relative to the volume root, '/' separated.
public protocol ISOFileSink: AnyObject {
    func write(_ data: UnsafeRawBufferPointer) throws
    func close() throws
}

public protocol ISOExtractTarget: AnyObject {
    /// Prefix used to show target paths in the log and status bar (Rufus shows "D:\path"): e.g. "/Volumes/X".
    var displayRoot: String { get }
    /// _mkdirU(): create one directory (the parent exists). Errors are ignored by the caller, like Rufus does.
    func makeDirectory(_ rel: String) throws
    /// CreatePreallocatedFile(…, size): the file's size is set to `size` up front. A file that exists is overwritten
    /// in place (CREATE_ALWAYS); where Rufus uses CREATE_NEW, the caller checks exists() first.
    func createFile(_ rel: String, size: UInt64) throws -> ISOFileSink
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws
    func exists(_ rel: String) -> Bool
    func remove(_ rel: String) throws
    func rename(_ from: String, _ to: String) throws
    /// Whole file, or nil if it does not exist.
    func readFile(_ rel: String) throws -> Data?
    /// CreateSymbolicLinkU() (NTFS only in Rufus). `target` is relative to the link's directory, '/' separated.
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws
    /// The files in a directory with their hidden/system attribute, or nil if it does not exist (compact.exe).
    func listDirectory(_ rel: String) -> [(name: String, hidden: Bool)]?
    /// compact.exe /u on one file: true if it was NTFS-compressed and now is not.
    func uncompress(_ rel: String) throws -> Bool
    /// The dwFlagsAndAttributes of CreatePreallocatedFile(): read-only, hidden, system (iso.c:2075).
    func setAttributes(_ rel: String, _ attributes: UInt8)
}

/// An error that keeps the errno of the call that failed, so that it can be told apart as Rufus tells
/// GetLastError() codes apart.
public protocol ErrnoCarrying: Error {
    var errnoCode: Int32? { get }
}

public struct ISOTargetError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// The last line of defence of every volume writer: a path relative to the volume root never starts with '/',
/// never contains a ".." component or a NUL, and names the root itself (empty) only where `root` allows it.
/// The names taken from an image are normalised first (RufusISO.windowsPath()); this only refuses.
/// `win32`: also refuse what CreateFile() refuses with ERROR_INVALID_NAME on a Windows volume (FAT, exFAT, NTFS,
/// UDF): control characters and `"*:<>?|` in a name. The checks work on UTF-16 units, not Characters: a combining
/// mark after a '/' must not hide the separator.
public enum VolumePath {
    public static func checked(_ rel: String, root: Bool = false, win32: Bool = true) throws -> String {
        let comps = components(rel)
        guard rel.utf16.first != 0x2F, !rel.utf16.contains(0), !comps.contains(where: { $0 == [0x2E, 0x2E] }) else {
            throw ISOTargetError("Unsafe path '\(rel)'")
        }
        if !root && !comps.contains(where: { !$0.isEmpty }) { throw ISOTargetError("No file name") }
        if win32 && comps.contains(where: { $0.contains(where: isInvalidWin32) }) { throw InvalidWin32Name(path: rel) }
        return rel
    }

    /// The '/' separated components, as UTF-16 (empty ones included).
    static func components(_ rel: String) -> [ArraySlice<UInt16>] {
        Array(rel.utf16).split(separator: 0x2F, omittingEmptySubsequences: false)
    }

    /// The non-empty components of a checked path, split on '/' as UTF-16 (not as Characters).
    public static func split(_ rel: String) -> [String] {
        components(rel).filter { !$0.isEmpty }.map { String(decoding: $0, as: UTF16.self) }
    }

    /// Characters a Win32 file name cannot have (ERROR_INVALID_NAME): control characters and `"*:<>?|`.
    static func isInvalidWin32(_ c: UInt16) -> Bool {
        c < 0x20 || c == 0x22 || c == 0x2A || c == 0x3A || c == 0x3C || c == 0x3E || c == 0x3F || c == 0x7C
    }
}

/// CreateFile() on a name with characters Windows refuses: ERROR_INVALID_NAME.
public struct InvalidWin32Name: Error, CustomStringConvertible {
    public let path: String
    public var description: String { "The filename, directory name, or volume label syntax is incorrect." }
}

extension ISOExtractTarget {
    public func listDirectory(_ rel: String) -> [(name: String, hidden: Bool)]? { nil }
    public func uncompress(_ rel: String) throws -> Bool { false }

    public func setAttributes(_ rel: String, _ attributes: UInt8) {}

    /// fopen(path, "wb") + fwrite + fclose: an existing file is overwritten in place (CREATE_ALWAYS), which keeps
    /// its directory entry where it is. Every writer's createFile() does that for a file that exists.
    public func writeFile(_ rel: String, _ data: Data) throws {
        let s = try createFile(rel, size: UInt64(data.count))
        try data.withUnsafeBytes { try s.write($0) }
        try s.close()
    }

    /// CopyFileA(src, dst, bFailIfExists)
    @discardableResult
    public func copyFile(_ src: String, _ dst: String, failIfExists: Bool) throws -> Bool {
        if failIfExists && exists(dst) { return false }
        guard let d = try readFile(src) else { return false }
        try writeFile(dst, d)
        return true
    }

    /// _mkdirExU(): create all missing components
    public func makeDirectories(_ rel: String) {
        var cur = ""
        for c in rel.split(separator: "/") {
            cur += (cur.isEmpty ? "" : "/") + c
            if !exists(cur) { try? makeDirectory(cur) }
        }
    }
}

/// What FormatThread passes to ExtractISO(…, FALSE) through Rufus' globals.
public struct ISOExtractOptions {
    public var fileSystem: FileSystemType = .fat32
    public var bootType: BootType = .image
    public var persistenceSize: UInt64 = 0
    public var preserveTimestamps = false
    public var validateMD5sum = false
    public var enableNTFSCompression = false
    /// use_own_c32[i]: local replacement for old_c32_name[i] (menu.c32, vesamenu.c32), from BootCheck's download.
    /// MacRufus: the content, read with read_signed_file() when the extraction starts (copy_signed_file() reads it
    /// again for every copy); nil when it is missing or its signature does not validate.
    public var ownC32: [Data?] = [nil, nil]
    /// WimSplitFile(image|/sources/install.wim, dst .swm): splits into the target. `progress(completedBytes)`.
    public var splitWim: ((_ isoPath: String, _ dstRel: String, _ md5Line: ((String, Data) -> Void)?,
                           _ progress: @escaping (UInt64) -> Void) throws -> Void)?
    public init() {}
}

public struct ISOCancelled: Error { public init() {} }

public final class RufusISO {
    // Rufus names (iso.c)
    static let bootmgrName = "bootmgr", bootmgrEFIName = "bootmgr.efi", grldrName = "grldr"
    static let ldlinuxName = "ldlinux.sys", ldlinuxC32 = "ldlinux.c32"
    public static let md5sumName = ["md5sum.txt", "MD5SUMS"]
    static let casperDirname = "/casper", proxmoxDirname = "/proxmox"
    public static let efiDirname = "/efi/boot"
    static let efiBootname = ["boot", "grub", "mm"]
    public static let efiArchname = ["", "ia32", "x64", "arm", "aa64", "ia64", "riscv64", "loongarch64", "ebc"]
    static let sourcesStr = "/sources"
    static let wininstName = ["install.wim", "install.esd", "install.swm"]
    static let grubDirname = ["/boot/grub/i386-pc", "/boot/grub2/i386-pc"]
    static let grubCfg = ["grub.cfg", "loopback.cfg"]
    static let menuCfg = "menu.cfg"
    static let syslinuxCfg = ["isolinux.cfg", "syslinux.cfg", "extlinux.conf", "txt.cfg", "live.cfg"]
    static let isolinuxBin = ["isolinux.bin", "boot.bin"]
    static let peDirname = ["/i386", "/amd64", "/minint"]
    static let peFile = ["ntdetect.com", "setupldr.bin", "txtsetup.sif"]
    static let reactosName = ["setupldr.sys", "freeldr.sys"]
    static let kolibriName = "kolibri.img", autorunName = "autorun.inf", manjaroMarker = ".miso", popOSName = "pop-os"
    public static let oldC32Name = ["menu.c32", "vesamenu.c32"]
    static let oldC32Threshold: [Int64] = [53500, 148000]
    /// embedded_sl_version[] of Rufus 4.16 (res/syslinux/ldlinux_v4.sys = 4.07, ldlinux_v6.sys = 6.04)
    public static let embeddedSLVersion: [UInt16] = [0x0407, 0x0604]
    static let progressThreshold: UInt64 = UInt64((256 * 1024) / isoBlockSize)
    static let SYMLINKS_RR: UInt8 = 0x01, SYMLINKS_UDF: UInt8 = 0x02
    static let GB: Int64 = 1 << 30

    struct Props {
        var isCfg = false, isConf = false, isSyslinuxCfg = false, isGrubCfg = false, isMenuCfg = false
        var isOldC32 = [false, false]
    }

    public let imagePath: String
    /// MacRufus: the path libcdio opens, when it is not `imagePath` (the helper's "/dev/fd/N" for the image it
    /// opened as the user). `imagePath` stays the one logged and matched (the "netinst" check).
    public var openPath: String?
    var imageSource: String { openPath ?? imagePath }
    public var report: ImgReport
    public var enableJoliet = true, enableRockRidge = true, enableISO = true

    // iso.c globals
    public private(set) var totalBlocks: UInt64 = 0, extraBlocks: UInt64 = 0
    public var nbBlocks: UInt64 = 0, lastNbBlocks: UInt64 = 0
    private(set) var hasLdlinuxC32 = false
    private var scanOnly = false
    private var jolietLevel: UInt8 = 0
    private var configPath: [String] = [], isolinuxPath: [String] = [], grubFilesystems: [String] = []
    public private(set) var extensionMask: UInt8 = ISOExtension.all
    private var symlinkedSyslinux = ""
    /// Directory nesting of the traversal. MacRufus deviation: Rufus recurses without a limit, so a directory that
    /// leads back to one of its ancestors (a UDF ICB, or a '/' in a Rock Ridge name that libcdio resolves as a path)
    /// overflows the stack; the traversal stops with an error instead.
    private var dirDepth = 0
    static let maxDirDepth = 256
    // md5sum handling (fd_md5sum, md5sum_data, md5sum_pos, md5sum_totalbytes, modified_files)
    public var md5sumOut: Data?
    /// usb_debug: libcdio's messages during a scan, and the uuprintf() lines
    public var usbDebug = false
    private var md5sumData: [UInt8]?
    private var md5sumPos = 0
    public var md5sumTotalBytes: UInt64 = 0
    /// modified_files: "/path" of every file whose content we changed (UpdateMD5Sum recomputes their sums)
    public var modifiedFiles: [String] = []

    // Extraction state
    var target: ISOExtractTarget?
    var opts = ISOExtractOptions()

    // Sinks
    public var log: (String) -> Void = { _ in }
    /// PrintStatus(0, MSG_000, "<path> (<size>)")
    public var status: (String) -> Void = { _ in }
    /// UpdateProgressWithInfo(OP_FILE_COPY, MSG_231, processed, total)
    public var progress: (UInt64, UInt64) -> Void = { _, _ in }
    /// UpdateProgressWithInfoInit(NULL, TRUE)
    public var progressInit: () -> Void = {}
    public var isCancelled: () -> Bool = { false }
    /// The selected language's units, for SizeToHumanReadable(…, FALSE, FALSE)
    public var sizeUnits = SizeUnits.english

    public init(imagePath: String, report: ImgReport = ImgReport()) {
        self.imagePath = imagePath
        self.report = report
    }

    /// For extraction in another process: restore the scan results ExtractISO(scan_only=TRUE) left in globals.
    public func restoreScanState(totalBlocks: UInt64, extraBlocks: UInt64) {
        self.totalBlocks = totalBlocks
        self.extraBlocks = extraBlocks
    }

    // MARK: helpers

    /// compact.exe /u <specs> in the target's root: uncompresses the matching files that are compressed and returns
    /// what compact prints (a block per file spec, a line per uncompressed file, then the totals). Like compact
    /// without /a, hidden and system files are processed and counted but not listed (seen in WinPE: 3 lines, "4 files").
    /// MacRufus deviation: the paths use '/' and the target's display root instead of "D:\".
    public static func compactUncompress(_ t: ISOExtractTarget, _ specs: [String], display: (String) -> String) -> String {
        var out = "", files = 0
        for spec in specs {
            let slash = spec.lastIndex(of: "/")
            let dir = slash.map { String(spec[..<$0]) } ?? ""
            let pattern = slash.map { String(spec[spec.index(after: $0)...]) } ?? spec
            out += "\n Uncompressing files in \(display(dir.isEmpty ? "" : dir + "/"))\n\n"
            for (name, hidden) in (t.listDirectory(dir) ?? []).sorted(by: { $0.name.uppercased() < $1.name.uppercased() })
            where wildcardMatch(pattern, name) {
                let rel = dir.isEmpty ? name : dir + "/" + name
                do {
                    if try t.uncompress(rel) {
                        files += 1
                        if !hidden { out += "\(name) [OK]\n" }
                    }
                } catch {
                    if !hidden { out += "\(name) [ERR]\n" }
                }
            }
        }
        out += "\n\(files) files within \(specs.count) directories were uncompressed.\n"
        return out
    }

    /// FindFirstFile()-style match: '*' and '?', case-insensitive.
    static func wildcardMatch(_ pattern: String, _ name: String) -> Bool {
        let p = Array(pattern.lowercased().utf8), n = Array(name.lowercased().utf8)
        func m(_ i: Int, _ j: Int) -> Bool {
            if i == p.count { return j == n.count }
            if p[i] == UInt8(ascii: "*") { return (j...n.count).contains { m(i + 1, $0) } }
            return j < n.count && (p[i] == UInt8(ascii: "?") || p[i] == n[j]) && m(i + 1, j + 1)
        }
        return m(0, 0)
    }

    static func stricmp(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a.compare(b, options: [.caseInsensitive, .literal]) == .orderedSame && a.utf8.count == b.utf8.count
    }
    static func strnicmp(_ a: String?, _ b: String, _ n: Int) -> Bool {
        guard let a else { return false }
        let x = Array(a.utf8.prefix(n)), y = Array(b.utf8.prefix(n))
        guard x.count == y.count || (x.count >= n && y.count >= n) else { return false }
        return zip(x, y).allSatisfy { lower($0) == lower($1) } && x.count == y.count
    }
    static func lower(_ c: UInt8) -> UInt8 { (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c }
    static func hasSuffixNoCase(_ s: String, _ suf: String) -> Bool {
        let a = Array(s.utf8), b = Array(suf.utf8)
        guard a.count >= b.count else { return false }
        return zip(a[(a.count - b.count)...], b).allSatisfy { lower($0) == lower($1) }
    }
    /// dirname ends with "/sources" (safe_stricmp(&dirname[max(0, len - 8)], "/sources"))
    static func endsWithSources(_ dir: String) -> Bool {
        let a = Array(dir.utf8)
        let tail = a.count >= sourcesStr.utf8.count ? Array(a[(a.count - sourcesStr.utf8.count)...]) : a
        return stricmp(String(decoding: tail, as: UTF8.self), sourcesStr)
    }

    /// sanitize_filename(): no '*', '?', '<', '>', ':', '|' in FAT/NTFS names
    /// Byte by byte as in C (UTF-16 units here): a combining mark after '*' must not hide it, as it would in a
    /// Character.
    static func sanitizeFilename(_ rel: String) -> (String, Bool) {
        let bad: Set<UInt16> = Set("*?<>:|".utf16)
        var identical = true
        let u = rel.utf16.map { c -> UInt16 in
            if bad.contains(c) { identical = false; return 0x5F }
            return c
        }
        return (identical ? rel : String(decoding: u, as: UTF16.self), identical)
    }

    /// The target path Windows makes of "D:\" + a path built from names in the image: CreateFileU() and
    /// CreateDirectoryU() normalise it (GetFullPathName()), so '/' and '\' both separate components, "." components
    /// vanish and ".." removes the previous component but never goes above the drive root. A NUL ends the name
    /// (C string) before it gets here. Rufus does not check the names it reads from an image (Rock Ridge, Joliet,
    /// UDF, the efi.img FAT, zip entries); on Windows this normalisation keeps them on the target drive.
    /// MacRufus deviation: done explicitly, since a POSIX path would follow ".." out of the mount point.
    /// Split on UTF-16 units, not Characters: "/" followed by a combining mark is still a separator.
    public static func windowsPath(_ rel: String) -> String {
        var out: [ArraySlice<UInt16>] = []
        for c in Array(rel.utf16).split(whereSeparator: { $0 == 0x2F || $0 == 0x5C }) {
            if c.elementsEqual([0x2E]) { continue }
            if c.elementsEqual([0x2E, 0x2E]) { _ = out.popLast(); continue }
            out.append(c)
        }
        return String(decoding: Array(out.joined(separator: [0x2F])), as: UTF16.self)
    }

    func display(_ rel: String) -> String {
        let root = target?.displayRoot ?? ""
        return root + "/" + rel
    }

    func english(_ size: UInt64) -> String { SizeUnits.english.format(size) }
    func localized(_ size: UInt64) -> String { sizeUnits.format(size) }

    /// iso.c is_in_md5sum()
    func isInMD5sum(_ rel: String) -> Bool {
        if md5sumOut != nil { return true }
        guard let data = md5sumData, !data.isEmpty else { return false }
        let needle = Array((" ./" + rel).utf8)
        func strstr(_ from: Int, _ limit: Int) -> Int? {
            guard needle.count <= limit - from else { return nil }
            var i = from
            while i + needle.count <= limit {
                if data[i] == needle[0] && Array(data[i..<(i + needle.count)]) == needle { return i }
                i += 1
            }
            return nil
        }
        // `limit` stands for the NUL Rufus writes at nul_pos for the second search (the data is not modified)
        func endsOK(_ p: Int, _ limit: Int) -> Bool {
            let e = p + needle.count
            return e >= limit || data[e] == 0x0A || data[e] == 0x0D || data[e] == 0
        }
        var pos = md5sumPos
        var p = strstr(pos, data.count)
        while let q = p, !endsOK(q, data.count) { pos = q + needle.count; p = strstr(pos, data.count) }
        var found = p != nil
        if !found && pos != 0 {
            let nulPos = min(pos, data.count)
            p = strstr(0, nulPos)
            while let q = p, !endsOK(q, nulPos) { pos = q + needle.count; p = strstr(pos, nulPos) }
            found = p != nil
        }
        if found, let q = p { md5sumPos = q + needle.count }
        return found
    }

    /// _print_extracted_file()
    func printExtractedFile(_ rel: String, _ length: UInt64, split: Bool = false) {
        log("\(split ? "Splitting" : "Extracting"): \(display(rel)) (\(english(length)))")   // iso.c:235
        status("\(display(rel)) (\(localized(length)))")   // iso.c:237
        if isInMD5sum(rel) { md5sumTotalBytes += length }
    }

    // MARK: check_iso_props()

    /// Returns true if the current file does not need to be processed further.
    /// `fullpath` is "/dir/name" (scan) or the target relative path "dir/name" (extraction).
    func checkISOProps(_ dirname: String, _ fileLength: Int64, _ basename: String, _ fullpath: String,
                       _ props: inout Props) throws -> Bool {
        props = Props()
        for (i, n) in Self.syslinuxCfg.enumerated() where Self.stricmp(basename, n) {
            props.isCfg = true
            props.isSyslinuxCfg = true
            if scanOnly && i < 3 { configPath.append(fullpath) }
            if scanOnly && i == 1 && Self.stricmp(dirname, Self.efiDirname) { report.hasEFISyslinux = true }
        }
        if Self.stricmp(dirname, "/loader/entries") {
            let len = basename.utf8.count
            props.isConf = len > 4 && Self.hasSuffixNoCase(basename, ".conf")
        }
        for i in 0..<Self.oldC32Name.count where Self.stricmp(basename, Self.oldC32Name[i]) && fileLength <= Self.oldC32Threshold[i] {
            props.isOldC32[i] = true
        }

        if !scanOnly {
            let len = basename.utf8.count
            if len >= 4 && Self.hasSuffixNoCase(basename, ".cfg") {
                props.isCfg = true
                for n in Self.grubCfg where Self.stricmp(basename, n) { props.isGrubCfg = true }
                if Self.stricmp(basename, Self.menuCfg) { props.isMenuCfg = true }
            }
            if dirname.isEmpty && Self.stricmp(basename, Self.ldlinuxName) {
                log("Skipping '\(basename)' file from ISO image")
                return true
            }
            if fileLength >= 4 * Self.GB && opts.fileSystem.isFAT && report.has4GBFile == 0x11 && Self.endsWithSources(dirname) {
                for i in 0..<(Self.wininstName.count - 1) where Self.stricmp(basename, Self.wininstName[i]) {
                    printExtractedFile(fullpath, UInt64(fileLength), split: true)
                    let dst = String(fullpath.dropLast(3)) + "swm"
                    if let split = opts.splitWim {
                        let base = nbBlocks
                        let total = totalBlocks + extraBlocks
                        do {
                            // WimProgressFunc() adds the parts to the md5sum.txt Rufus creates (vhd.c:254-267)
                            let md5Line: ((String, Data) -> Void)? = self.md5sumOut == nil ? nil : { name, sum in
                                self.md5sumOut?.append(Data((sum.map { String(format: "%02x", $0) }.joined() + "  ./" + name + "\n").utf8))
                            }
                            try split(dirname + "/" + basename, dst, md5Line, { completed in
                                self.nbBlocks = base + completed / UInt64(isoBlockSize)
                                self.progress(self.nbBlocks, total)
                            })
                        } catch is ISOCancelled {
                            throw ISOCancelled()
                        } catch {
                            // MacRufus deviation: check_iso_props() ignores WimSplitFile()'s result, which leaves a
                            // drive without its install image that looks complete; the extraction fails instead
                            log("  \(error)")
                            throw error
                        }
                    }
                    return true
                }
            }
        } else {
            for (i, d) in Self.grubDirname.enumerated() where Self.stricmp(dirname, d) { report.hasGrub2 = UInt8(i + 1) }
            if Self.stricmp(basename, Self.ldlinuxC32) { hasLdlinuxC32 = true }
            if Self.strnicmp(dirname, Self.casperDirname, Self.casperDirname.utf8.count) {
                report.usesCasper = true
                if dirname.contains(Self.popOSName) { report.disableISO = true }
            }
            if Self.stricmp(dirname, Self.proxmoxDirname) { report.disableISO = true }
            if dirname.isEmpty {
                if Self.stricmp(basename, Self.bootmgrName) { report.hasBootmgr = true }
                if Self.stricmp(basename, Self.bootmgrEFIName) {
                    if report.efiBootEntry.count < 64 {
                        report.efiBootEntry.append(EFIBootEntry(type: 3, path: RufusParser.truncated(fullpath, size: 64)))
                    }
                    report.hasEFI |= 1
                    report.hasBootmgrEFI = true
                }
                if Self.stricmp(basename, Self.grldrName) { report.hasGrub4dos = true }
                if Self.stricmp(basename, Self.kolibriName) { report.hasKolibrios = true }
                if Self.stricmp(basename, Self.manjaroMarker) { report.disableISO = true }
                for (i, n) in Self.md5sumName.enumerated() where Self.stricmp(basename, n) { report.hasMD5sum = UInt8(i + 1) }
            }
            if report.reactosPath.isEmpty {
                for n in Self.reactosName where Self.stricmp(basename, n) { report.reactosPath = RufusParser.truncated(fullpath, size: 128) }
            }
            if !report.hasEFIImg && basename.utf8.count >= 7 && Self.strnicmp(basename, "efi", 3) && Self.hasSuffixNoCase(basename, ".img") {
                report.efiImgPath = RufusParser.truncated(fullpath, size: 128)
            }
            if !report.hasEFIImg && Self.stricmp(fullpath, "/[BOOT]/0-Boot-HardDisk.img") {
                report.efiImgPath = fullpath
            }
            if Self.strnicmp(dirname, "/efi/", 5) {
                for (k, bn) in Self.efiBootname.enumerated() {
                    for (i, an) in Self.efiArchname.enumerated() where Self.stricmp(basename, "\(bn)\(an).efi") {
                        if k == 0 { report.hasEFI |= UInt16(2 << i) }
                        if report.efiBootEntry.count < 64 {
                            report.efiBootEntry.append(EFIBootEntry(type: k, path: RufusParser.truncated(fullpath, size: 64)))
                        }
                    }
                }
                if Self.stricmp(basename, "bootx64.efi") && fileLength < 256 {
                    report.hasEFI |= 0x4000
                    report.efiImgPath = "[BOOT]/1-Boot-NoEmul.img"
                }
            }
            if Self.endsWithSources(dirname) {
                for (i, n) in Self.wininstName.enumerated() where Self.stricmp(basename, n) {
                    if report.wininstPath.count < 4 {
                        report.wininstPath.append(RufusParser.truncated("?:" + fullpath, size: 64))
                        report.wininstIndex += 1
                        if fileLength >= 4 * Self.GB { report.has4GBFile |= UInt8(0x10 << i) }
                    }
                }
            }
            if Self.stricmp(dirname, "/sources/$OEM$/$$/Panther") && Self.stricmp(basename, "unattend.xml") {
                report.hasPantherUnattend = true
            }
            for (i, d) in Self.peDirname.enumerated() where Self.stricmp(dirname, d) {
                for (j, f) in Self.peFile.enumerated() where Self.stricmp(basename, f) {
                    report.winpe |= UInt16((1 << j) << (Self.peDirname.count * i))
                }
            }
            for n in Self.isolinuxBin where Self.stricmp(basename, n) { isolinuxPath.append(fullpath) }
            for i in 0..<props.isOldC32.count where props.isOldC32[i] { report.hasOldC32[i] = true }
            if fileLength >= 4 * Self.GB && (report.has4GBFile & 0x0F) != 0x0F { report.has4GBFile += 1 }
            if fileLength > 0 { totalBlocks &+= (UInt64(fileLength) + UInt64(isoBlockSize) - 1) / UInt64(isoBlockSize) }
            return true
        }
        return false
    }

    // MARK: fix_config()

    /// Applies Rufus' Linux config workarounds to an extracted file. `rel` is the (sanitized) target path,
    /// `dirname`/`basename` are nil for files coming from an efi.img (DumpFatDir).
    func fixConfig(_ rel: String, _ dirname: String?, _ basename: String?, _ props: Props) throws {
        guard let t = target, t.exists(rel) else { return }
        var modified = false
        let src = display(rel)
        func apply(_ token: String, _ s: String, _ r: String) -> Bool {
            replaceInTokenData(rel, token: token, src: s, rep: r)
        }
        if opts.bootType == .image && report.hasPersistence && opts.persistenceSize != 0 {
            if props.isGrubCfg || props.isMenuCfg || props.isSyslinuxCfg {
                if apply(props.isGrubCfg ? "linux" : "append", "file=/cdrom/preseed", "persistent file=/cdrom/preseed") {
                    log("  Added 'persistent' kernel option")
                    modified = true
                    if props.isGrubCfg && apply("linux", "maybe-ubiquity", "") {
                        log("  Removed 'maybe-ubiquity' kernel option")
                    }
                } else if apply(props.isGrubCfg ? "linux" : "append", "boot=casper", "boot=casper persistent") {
                    log("  Added 'persistent' kernel option")
                    modified = true
                } else if apply("linux", "/casper/vmlinuz", "/casper/vmlinuz persistent") {
                    log("  Added 'persistent' kernel option")
                    modified = true
                } else if apply("kernel", "/casper/vmlinuz", "/casper/vmlinuz persistent") {
                    log("  Added 'persistent' kernel option")
                    modified = true
                } else if apply(props.isGrubCfg ? "linux" : "append", "boot=live", "boot=live persistence") {
                    log("  Added 'persistence' kernel option")
                    modified = true
                }
            }
        }

        if props.isCfg || props.isConf {
            let cfgToken = ["options", "append", "linux", "linuxefi", "$linux", "search", "for"]
            let isoLabel = RufusParser.replaceChar(report.label, " ", "\\x20")
            let usbLabel = RufusParser.replaceChar(report.usbLabel, " ", "\\x20")
            var patched = false
            for tok in cfgToken where apply(tok, isoLabel, usbLabel) { modified = true; patched = true }
            if patched { log("  Patched \(src): '\(isoLabel)' ➔ '\(usbLabel)'") }
            patched = false
            if report.rh8Derivative && !imagePath.contains("netinst") {
                for tok in cfgToken where apply(tok, "inst.stage2", "inst.repo") { modified = true; patched = true }
                if patched { log("  Patched \(src): 'inst.stage2' ➔ 'inst.repo'") }
            }
        }

        // Fix dual BIOS + EFI support for tails and other ISOs
        if props.isSyslinuxCfg, let dirname, let basename, Self.stricmp(dirname, Self.efiDirname),
           Self.stricmp(basename, Self.syslinuxCfg[0]), !report.hasEFISyslinux {
            let dst = String(rel.dropLast(12)) + "sys" + String(rel.suffix(9))
            _ = try? t.copyFile(rel, dst, failIfExists: true)
            log("Duplicated \(src) to \(display(dst))")
        }

        // Workaround for FreeNAS
        if props.isGrubCfg {
            let iso = "cd9660:/dev/iso9660/\(report.label)", usb = "msdosfs:/dev/msdosfs/\(report.usbLabel)"
            if apply("set", iso, usb) {
                log("  Patched \(src): '\(iso)' ➔ '\(usb)'")
                modified = true
            }
        }
        if modified { modifiedFiles.append("/" + rel) }
    }

    /// replace_in_token_data(file, …, dos2unix = TRUE) with the file operations parser.c makes on the drive, so that it
    /// is left as Windows leaves it (deleted "<file>~" entries, freed clusters, a longer directory, tunnelled short
    /// names): the file is read, "<file>~" is created (_wfopen(…, "w")) and written through the CRT's 4 KB buffer, and
    /// closed; when something was replaced the file is overwritten in place (_wfopen(…, "wb"), CREATE_ALWAYS) with
    /// the copy back; then "<file>~" is deleted (_wunlink()). This happens on every call that gets as far as opening
    /// the output, whether a line matched or not.
    func replaceInTokenData(_ rel: String, token: String, src: String, rep: String) -> Bool {
        guard let t = target else { return false }
        guard let data = try? t.readFile(rel) else {
            log("Could not open file '\(display(rel))'")
            return false
        }
        guard let r = RufusParser.replaceInTokenDataFiles(data, token: token, src: src, rep: rep, dos2unix: true) else {
            return false
        }
        func stream(_ path: String, _ d: Data) throws {
            let s = try t.createFile(path, size: 0)
            do {
                try d.withUnsafeBytes { p in
                    var o = 0
                    while o < p.count {
                        let n = min(4096, p.count - o)
                        try s.write(UnsafeRawBufferPointer(rebasing: p[o..<o + n]))
                        o += n
                    }
                }
            } catch {
                try? s.close()
                throw error
            }
            try s.close()
        }
        let tmp = rel + "~"
        do { try stream(tmp, r.temp) } catch {
            log("Could not open temporary output file '\(display(rel))~'")
            if t.exists(tmp) { try? t.remove(tmp) }
            return false
        }
        var replaced = false
        if let result = r.result {
            do {
                try stream(rel, result)
                replaced = true
            } catch {
                log("Could not write '\(display(rel))' - original file has been left unmodified.")
            }
        }
        try? t.remove(tmp)
        return replaced
    }

    // MARK: traversal

    private func checkCancel() throws { if isCancelled() { throw ISOCancelled() } }

    private func setTimes(_ rel: String, _ c: time_t, _ a: time_t, _ m: time_t) {
        do {
            try target?.setTimes(rel, created: Date(timeIntervalSince1970: TimeInterval(c)),
                                 modified: Date(timeIntervalSince1970: TimeInterval(m)),
                                 accessed: Date(timeIntervalSince1970: TimeInterval(a)))
        } catch {
            log("  Could not set timestamp: \(error)")
        }
    }

    /// The old .c32 replacement (use_own_c32). Returns true if the file was replaced.
    private func replaceOldC32(_ rel: String, _ props: Props) -> Bool {
        for i in 0..<Self.oldC32Name.count where props.isOldC32[i] {
            guard let d = opts.ownC32[i] else { continue }
            if (try? target?.writeFile(rel, d)) != nil {
                // iso.c:718/929: IsFileInDB() of the local copy
                log("  Replaced with local version \(RufusHashDB.mark(d))")
                return true
            }
            log("  Could not replace file: \(rel)")
        }
        return false
    }

    private func writeData(_ sink: ISOFileSink, _ buf: UnsafeMutableRawBufferPointer, _ n: Int, _ hasher: inout MD5Context?) throws {
        if hasher != nil { hasher!.update(UnsafeRawBufferPointer(rebasing: buf[0..<n])) }
        try sink.write(UnsafeRawBufferPointer(rebasing: buf[0..<n]))
    }

    private func appendMD5(_ ctx: MD5Context, _ rel: String) {
        md5sumOut?.append(Data((ctx.finalHex() + "  ./" + rel + "\n").utf8))
    }

    /// udf_extract_files(): returns 0 on success
    private func udfExtractFiles(_ udf: OpaquePointer, _ dirent: UnsafeMutablePointer<udf_dirent_t>, _ path: String) throws -> Int {
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: isoBufferSize, alignment: 16)
        defer { buf.deallocate() }
        if path.isEmpty { progressInit() }
        var cur: UnsafeMutablePointer<udf_dirent_t>? = dirent
        while let d = udf_readdir(cur) {
            cur = d
            if isCancelled() { udf_dirent_free(d); throw ISOCancelled() }
            let basename = String(cString: udf_get_filename(d))
            if basename.isEmpty { continue }
            let fullpath = path + "/" + basename          // "/dir/name" (scan) – the target path is fullpath minus "/"
            let rel = Self.windowsPath(String(fullpath.dropFirst()))
            if (udf_get_posix_filemode(d) & 0xF000) == 0xA000 { report.hasSymlinks = Self.SYMLINKS_UDF }
            if udf_is_dir(d) {
                if !scanOnly, let t = target {
                    let san = Self.sanitizeFilename(rel).0
                    try? t.makeDirectory(san)
                    if opts.preserveTimestamps {
                        setTimes(san, udf_get_attribute_time(d), udf_get_access_time(d), udf_get_modification_time(d))
                    }
                }
                if let sub = udf_opendir(d) {
                    guard dirDepth < Self.maxDirDepth else {
                        log("Directories are nested too deep in '\(fullpath)'")
                        udf_dirent_free(sub); udf_dirent_free(d); return 1
                    }
                    dirDepth += 1
                    defer { dirDepth -= 1 }
                    if try udfExtractFiles(udf, sub, fullpath) != 0 { udf_dirent_free(d); return 1 }
                }
            } else {
                // file_length is an int64_t in Rufus: a crafted length above INT64_MAX wraps (rejected below)
                let fileLength = Int64(bitPattern: udf_get_file_length(d))
                var props = Props()
                if try checkISOProps(path, fileLength, basename, scanOnly ? fullpath : rel, &props) { continue }
                printExtractedFile(rel, UInt64(max(fileLength, 0)))
                if replaceOldC32(rel, props) { continue }
                let (san, identical) = Self.sanitizeFilename(rel)
                if !identical { log("  File name sanitized to '\(display(san))'") }
                guard let t = target else { continue }
                // MacRufus deviation: CreatePreallocatedFile() fails on a negative size; fail the same way, up front
                guard fileLength >= 0 else {
                    log("  Unable to create file: invalid UDF file length")
                    udf_dirent_free(d)
                    throw ISOTargetError("Invalid UDF file length for \(fullpath)")
                }
                var created: ISOFileSink?
                do {
                    if t.exists(san) {
                        // Special cases where we allow overwrite (iso.c:732-739)
                        guard Self.allowsOverwrite(fullpath) else { throw ISOTargetError("File exists") }
                        try overwriteFile(t, san, fileLength)
                    } else {
                        created = try t.createFile(san, size: UInt64(fileLength))
                    }
                } catch {
                    log("  Unable to create file: \(error)")
                    if san == Self.autorunName && Self.skipsAutorun(error) { log(Self.stupidAntivirus); continue }
                    udf_dirent_free(d)
                    throw error
                }
                if let sink = created {
                    var hasher: MD5Context? = md5sumOut != nil ? MD5Context() : nil
                    var remaining = fileLength
                    while remaining > 0 {
                        if isCancelled() { try? sink.close(); udf_dirent_free(d); throw ISOCancelled() }
                        let nb = min(isoBufferSize / isoBlockSize, Int((remaining + Int64(isoBlockSize) - 1) / Int64(isoBlockSize)))
                        let r = udf_read_block(d, buf.baseAddress, nb)
                        // MacRufus deviation: Rufus loops forever when a (crafted) allocation descriptor yields no data
                        if r < 0 || r == 0 {
                            log("  Error reading UDF file \(fullpath)")
                            try? sink.close(); udf_dirent_free(d)
                            throw ISOTargetError("Error reading UDF file \(fullpath)")
                        }
                        let n = Int(min(remaining, Int64(r)))
                        do { try writeData(sink, buf, n, &hasher) } catch {
                            log("  Error writing file: \(error)"); try? sink.close(); udf_dirent_free(d); throw error
                        }
                        remaining -= Int64(n)
                        nbBlocks += UInt64(nb)
                        if nbBlocks - lastNbBlocks >= Self.progressThreshold {
                            progress(nbBlocks, totalBlocks)
                            lastNbBlocks = nbBlocks
                        }
                    }
                    if let h = hasher { appendMD5(h, rel) }
                    try sink.close()
                }
                if opts.preserveTimestamps {
                    setTimes(san, udf_get_attribute_time(d), udf_get_access_time(d), udf_get_modification_time(d))
                }
                if props.isCfg || props.isConf { try fixConfig(san, path, basename, props) }
            }
        }
        return 0
    }

    /// The failures iso.c lets autorun.inf skip (ERROR_ACCESS_DENIED, ERROR_INVALID_HANDLE: what an antivirus
    /// that blocks the file leaves), as errno: EACCES and EPERM, EBADF. Any other error ends the extraction, for
    /// autorun.inf as for every other file.
    static func skipsAutorun(_ error: Error) -> Bool {
        let code: Int32?
        if let e = error as? ErrnoCarrying { code = e.errnoCode }
        else if let e = error as? POSIXError { code = e.code.rawValue }
        else if (error as NSError).domain == NSPOSIXErrorDomain { code = Int32((error as NSError).code) }
        else { code = nil }
        guard let code else { return false }
        return code == EACCES || code == EPERM || code == EBADF
    }

    /// allow_overwrite_path[] (iso.c:127): the files a later entry of the same name may replace. An image that has
    /// a real "[BOOT]" directory next to libcdio's virtual one lists its El-Torito boot image twice.
    static let allowOverwritePath = ["/[boot]/0-boot-noemul.img"]
    /// safe_stricmp(&psz_fullpath[2], allow_overwrite_path[j]) == 0
    static func allowsOverwrite(_ fullpath: String) -> Bool { allowOverwritePath.contains { stricmp(fullpath, $0) } }

    /// CreatePreallocatedFile(…, CREATE_ALWAYS, …, file_length) of an allowed overwrite: the existing file is
    /// replaced by one of `size` bytes. NB: Rufus (0e4ef1b) then copies no data into it, as its copy loop is the
    /// branch of a successful CREATE_NEW, so the file stays as preallocated: zeros. Reproduced as is.
    private func overwriteFile(_ t: ISOExtractTarget, _ san: String, _ size: Int64) throws {
        try t.remove(san)
        let sink = try t.createFile(san, size: UInt64(size))
        let zeros = [UInt8](repeating: 0, count: Int(min(size, 1 << 20)))
        var remaining = size
        do {
            while remaining > 0 {
                let n = Int(min(remaining, Int64(zeros.count)))
                try zeros.withUnsafeBytes { try sink.write(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                remaining -= Int64(n)
            }
        } catch { try? sink.close(); throw error }
        try sink.close()
    }

    static let stupidAntivirus = "  NOTE: This is usually caused by a poorly designed security solution. " +
        "See https://bit.ly/40qDtyF.\r\n  This file will be skipped for now, but you should really " +
        "look into using a *SMARTER* antivirus solution."

    /// iso_extract_files(): 0 on success, > 0 on error, < 0 to ignore the current directory.
    /// MacRufus deviation: a file that cannot be created or read always fails the extraction. Rufus returns its
    /// `r`, which is still 0 when the failure comes right after a subdirectory, and then reports success with
    /// the rest of that directory missing (iso.c:1105-1113).
    private func isoExtractFiles(_ iso: OpaquePointer, _ path: String) throws -> Int {
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: isoBufferSize, alignment: 16)
        defer { buf.deallocate() }
        guard let list = iso9660_ifs_readdir(iso, path) else {
            log("Could not access directory \(path)")
            return 1
        }
        defer { iso9660_filelist_free(list) }
        if path.isEmpty { progressInit() }
        var node = _cdio_list_begin(list)
        while let n = node {
            node = _cdio_list_node_next(n)
            try checkCancel()
            guard var st = _cdio_list_node_data(n)?.assumingMemoryBound(to: iso9660_stat_t.self) else { continue }
            var freeStat = false
            defer { if freeStat { iso9660_stat_free(st) } }
            let hasRock = rufus_stat_has_rock(st)
            if scanOnly && hasRock && enableRockRidge {
                if st.pointee.rr.u_su_fields & UInt32(ISO_ROCK_SUF_PL) != 0 {
                    if !report.hasDeepDirectories {
                        log("  Note: The selected ISO uses Rock Ridge 'deep directories'.\r\n" +
                            "  Because of this, it may take a very long time to scan or extract...")
                    }
                    report.hasDeepDirectories = true
                    totalBlocks += 1
                    return -1
                }
            }
            let rawName = String(cString: rufus_stat_filename(st))
            if rawName == "." || rawName == ".." { continue }
            var isSymlink = false
            var basename: String
            if hasRock && enableRockRidge {
                basename = rawName
                if rawName.utf8.count > 64 { report.hasLongFilename = true }
                isSymlink = st.pointee.rr.psz_symlink != nil
                if isSymlink { report.hasSymlinks = Self.SYMLINKS_RR }
            } else {
                guard rawName.utf8.count < 384 else { continue }
                var out = [CChar](repeating: 0, count: 384)
                iso9660_name_translate_ext(rufus_stat_filename(st), &out, jolietLevel)
                basename = String(cString: out)
            }
            let fullpath = path + "/" + basename
            let rel = Self.windowsPath(String(fullpath.dropFirst()))
            if rufus_stat_is_dir(st) {
                if !scanOnly, let t = target {
                    let san = Self.sanitizeFilename(rel).0
                    try? t.makeDirectory(san)
                    if opts.preserveTimestamps {
                        let tt = rufus_stat_mktime(st)
                        setTimes(san, tt, tt, tt)
                    }
                }
                guard dirDepth < Self.maxDirDepth else {
                    log("Directories are nested too deep in '\(fullpath)'")
                    return 1
                }
                dirDepth += 1
                let r = try isoExtractFiles(iso, fullpath)
                dirDepth -= 1
                if r > 0 { return r }
                if r < 0 { break }
            } else {
                var fileLength = Int64(st.pointee.total_size)
                var props = Props()
                if try checkISOProps(path, fileLength, basename, scanOnly ? fullpath : rel, &props) {
                    if isSymlink && fileLength == 0 {
                        let link = String(cString: st.pointee.rr.psz_symlink)
                        if path == "/firmware" {
                            if let st2 = iso9660_ifs_stat_translate(iso, path + "/" + link) {
                                extraBlocks += (st2.pointee.total_size + UInt64(isoBlockSize) - 1) / UInt64(isoBlockSize)
                                iso9660_stat_free(st2)
                            }
                        } else if rawName == "live" && link == "casper" {
                            report.needsNTFS = true
                        }
                    }
                    continue
                }
                if !isSymlink { printExtractedFile(rel, UInt64(fileLength)) }
                if replaceOldC32(rel, props) { continue }
                let (san, identical) = Self.sanitizeFilename(rel)
                if !identical { log("  File name sanitized to '\(display(san))'") }
                guard let t = target else { continue }
                var createFile = true
                var symlinkText: String?
                if isSymlink {
                    let link = String(cString: st.pointee.rr.psz_symlink)
                    symlinkText = link
                    if opts.fileSystem == .ntfs {
                        if let st2 = iso9660_ifs_stat_translate(iso, path + "/" + link) {
                            createFile = false
                            let isDir = rufus_stat_is_dir(st2)
                            iso9660_stat_free(st2)
                            // Sanitization to prevent symlink creation outside the target drive
                            guard !link.hasPrefix("/") && !link.hasPrefix("\\") && !link.contains("?") && !link.contains(":") else {
                                log("Assertion failed: malicious symbolic link '\(link)'")
                                throw ISOTargetError("Invalid symbolic link \(link)")
                            }
                            log("Symlinking: \(display(rel))\(isDir ? "/" : "") ➔ \(link)")
                            do { try t.createSymlink(san, target: link, isDirectory: isDir) } catch {
                                log("  Could not create symlink: \(error)")
                            }
                        }
                    } else if fileLength == 0 {
                        if Self.stricmp(rawName, "syslinux") && Self.stricmp(link, "isolinux") {
                            symlinkedSyslinux = san
                            printExtractedFile(rel, 0)
                            log("  Found Rock Ridge symbolic link to '\(link)'")
                        } else if path == "/firmware" {
                            guard let st2 = iso9660_ifs_stat_translate(iso, path + "/" + link) else {
                                log("Could not resolve Rock Ridge Symlink - ABORTING!")
                                throw ISOTargetError("Could not resolve Rock Ridge Symlink")
                            }
                            st = st2
                            freeStat = true
                            fileLength = Int64(st2.pointee.total_size)
                            printExtractedFile(rel, UInt64(fileLength))
                            log("  Duplicated from '\(path)/\(link)'")
                            // NB: Rufus 4.16 then writes the *target's* psz_symlink (NULL) into the preallocated file,
                            // i.e. the duplicate is file_length zero bytes. Reproduced as is.
                            symlinkText = st2.pointee.rr.psz_symlink.map { String(cString: $0) } ?? ""
                        } else {
                            printExtractedFile(rel, UInt64(link.utf8.count))
                            log("  Ignoring Rock Ridge symbolic link to '\(link)'")
                        }
                    } else {
                        if usbDebug { log("Unexpected symlink length: \(fileLength)") }      // uuprintf()
                        createFile = false
                    }
                }
                if createFile {
                    var sink: ISOFileSink?
                    var overwritten = false
                    do {
                        if t.exists(san) {
                            // Special cases where we allow overwrite (iso.c:1027-1034)
                            guard Self.allowsOverwrite(fullpath) else { throw ISOTargetError("File exists") }
                            try overwriteFile(t, san, fileLength)
                            overwritten = true
                        } else {
                            sink = try t.createFile(san, size: UInt64(fileLength))
                        }
                    } catch {
                        let parent = (san as NSString).deletingLastPathComponent
                        // Only ERROR_PATH_NOT_FOUND is retried (iso.c:1002): a name Windows refuses is
                        // ERROR_INVALID_NAME, in whichever component it is
                        if !(error is InvalidWin32Name) && !parent.isEmpty && !t.exists(parent) {
                            log("WARNING: Directory '/\(parent)/' was improperly mastered on the source image!")
                            t.makeDirectories(parent)
                            sink = try? t.createFile(san, size: UInt64(fileLength))
                        }
                        if sink == nil {
                            log("  Unable to create file: \(error)")
                            if san == Self.autorunName && Self.skipsAutorun(error) { log(Self.stupidAntivirus) } else { throw error }
                        }
                    }
                    if let sink {
                        if let text = symlinkText {
                            // Create a text file that contains the target link (padded to the preallocated size)
                            var d = Data(text.utf8)
                            if Int64(d.count) < fileLength { d.append(Data(count: Int(fileLength) - d.count)) }
                            do { try d.withUnsafeBytes { try sink.write($0) } } catch {
                                log("  Error writing file: \(error)"); try? sink.close(); throw error
                            }
                        } else {
                            var hasher: MD5Context? = md5sumOut != nil ? MD5Context() : nil
                            var i = 0
                            var remaining = fileLength
                            while remaining > 0 {
                                if isCancelled() { try? sink.close(); throw ISOCancelled() }
                                let lsn = lsn_t(Int64(st.pointee.lsn) + Int64(i))
                                let nb = min(isoBufferSize / isoBlockSize, Int((remaining + Int64(isoBlockSize) - 1) / Int64(isoBlockSize)))
                                if iso9660_iso_seek_read(iso, buf.baseAddress, lsn, nb) != nb * isoBlockSize {
                                    log("  Error reading ISO9660 file \(fullpath) at LSN \(lsn)")
                                    try? sink.close()
                                    throw ISOTargetError("Error reading ISO9660 file \(fullpath) at LSN \(lsn)")
                                }
                                let n = Int(min(remaining, Int64(isoBufferSize)))
                                do { try writeData(sink, buf, n, &hasher) } catch {
                                    log("  Error writing file: \(error)"); try? sink.close(); throw error
                                }
                                remaining -= Int64(n)
                                i += nb
                                nbBlocks += UInt64(nb)
                                if nbBlocks - lastNbBlocks >= Self.progressThreshold {
                                    progress(nbBlocks, totalBlocks + (opts.fileSystem != .ntfs ? extraBlocks : 0))
                                    lastNbBlocks = nbBlocks
                                }
                            }
                            if let h = hasher { appendMD5(h, rel) }
                        }
                        try sink.close()
                        if opts.preserveTimestamps {
                            let tt = rufus_stat_mktime(st)
                            setTimes(san, tt, tt, tt)
                        }
                    } else if overwritten && opts.preserveTimestamps {
                        let tt = rufus_stat_mktime(st)
                        setTimes(san, tt, tt, tt)
                    }
                }
                if props.isCfg || props.isConf { try fixConfig(san, path, basename, props) }
            }
        }
        return 0
    }

    /// set_iso_extension_mask()
    private func setISOExtensionMask(scanning: Bool? = nil) {
        var m = ISOExtension.all
        if !enableRockRidge {
            m &= ~ISOExtension.rockRidge
        } else if scanning ?? scanOnly {
            m &= ~ISOExtension.joliet
        } else if report.hasLongFilename || report.hasSymlinks == Self.SYMLINKS_RR {
            m &= ~ISOExtension.joliet
        }
        if !enableJoliet { m &= ~ISOExtension.joliet }
        extensionMask = m
    }

    /// ReadISOFileToBuffer() with the current extension mask
    public func readFile(_ path: String) -> Data? {
        ISOImage.readFile(image: imageSource, path: path, mask: extensionMask, log: log)
    }

    // MARK: ExtractISO()

    /// ExtractISO(src_iso, "", TRUE)
    public func scan() -> Bool {
        do { return try Self.onLargeStack { try self.run(scan: true) } } catch { return false }
    }

    /// ExtractISO(src_iso, dest_dir, FALSE). Throws ISOCancelled on cancellation, or the target's write errors.
    public func extract(to target: ISOExtractTarget, options: ISOExtractOptions) throws -> Bool {
        self.target = target
        self.opts = options
        defer { self.target = nil }
        return try Self.onLargeStack { try self.run(scan: false) }
    }

    /// MacRufus deviation: ExtractISO() recurses once per directory level (up to `maxDirDepth`), and libcdio's
    /// iso9660_ifs_stat() once more per path component below it. Rufus runs this on a thread with a 1 MB stack;
    /// the app scans on a Swift task (512 KB), where a deeply nested image ran the stack out. The walk gets a
    /// thread of its own with room for the deepest tree, while the caller waits.
    static let walkStackSize = 64 << 20
    static func onLargeStack<T>(_ body: @escaping () throws -> T) throws -> T {
        let box = LargeStackResult<T>(), done = DispatchSemaphore(value: 0)
        let t = Thread {
            box.result = Result { try body() }
            done.signal()
        }
        t.stackSize = walkStackSize
        t.start()
        done.wait()
        return try box.result!.get()
    }

    private func run(scan: Bool) throws -> Bool {
        guard enableISO else { return false }
        scanOnly = scan
        dirDepth = 0
        // rufus.c:3713 cdio_log_set_handler(libcdio_log_handler): libcdio's messages go to the log (iso.c:167:
        // when not scanning), never to libcdio's default handler, which exit()s on an error such as an oversized read
        rufus_cdio_set_log({ ctx, line in
            guard let ctx, let line else { return }
            let me = Unmanaged<RufusISO>.fromOpaque(ctx).takeUnretainedValue()
            if me.usbDebug || !me.scanOnly { me.log(String(cString: line)) }
        }, logContext, Int32(CDIO_LOG_WARN.rawValue))
        defer {
            scanOnly = false
            rufus_cdio_set_log(nil, nil, Int32(CDIO_LOG_WARN.rawValue))
        }
        let spacing = scan ? "  " : ""
        var r = 1
        if scan {
            log("ISO analysis:")
            totalBlocks = 0
            extraBlocks = 0
            hasLdlinuxC32 = false
            configPath = []; isolinuxPath = []; grubFilesystems = []
        } else {
            log("Extracting files...")
            if totalBlocks == 0 {
                log("Error: ISO has not been properly scanned.")
                throw ISOTargetError("ISO has not been properly scanned")
            }
            nbBlocks = 0
            lastNbBlocks = 0
            symlinkedSyslinux = ""
            modifiedFiles = []
            md5sumOut = nil
            md5sumData = nil
            md5sumPos = 0
            if opts.validateMD5sum {
                md5sumTotalBytes = 0
                if report.hasMD5sum != 1 {
                    // fopenU(path, "wb") before anything is extracted: md5sum.txt is the first file of the root,
                    // and without it the extraction goes on (iso.c:1337-1341). Its content is written at the end,
                    // into the same directory entry.
                    do {
                        try target!.writeFile(Self.md5sumName[0], Data())
                        md5sumOut = Data()
                    } catch {
                        log("WARNING: Could not create '\(Self.md5sumName[0])'")
                    }
                } else {
                    // iso.c:1343 comes before set_iso_extension_mask(): the mask is still the one of the scan
                    setISOExtensionMask(scanning: true)
                    md5sumData = readFile("/" + Self.md5sumName[0]).map { [UInt8]($0) }
                    md5sumPos = 0
                }
            }
        }

        var udf: OpaquePointer?
        var iso: OpaquePointer?
        defer {
            if let i = iso { iso9660_close(i) }
            if let u = udf { udf_close(u) }
        }
        var tryISO = true
        if let u = udf_open(imageSource) {
            udf = u
            log("\(spacing)Image is a UDF image")
            if let root = udf_get_root(u, true, 0) {
                tryISO = false
                if scan {
                    // udf_get_logical_volume_id(p_udf, img_report.label, sizeof(img_report.label)): read whole (a
                    // dstring of 127 bytes is at most 189 bytes of UTF-8), then cut as strncpy() into the buffer does
                    var lbl = [CChar](repeating: 0, count: 192)
                    if udf_get_logical_volume_id(u, &lbl, 192) <= 0 { lbl[0] = 0 }
                    report.label = RufusParser.truncated(String(cString: lbl), size: RufusConst.labelBufferSize)
                    iso = iso9660_open(imageSource)
                }
                r = try udfExtractFiles(u, root, "")
            } else {
                log("\(spacing)Could not locate UDF root directory")
            }
        }
        if tryISO {
            setISOExtensionMask()
            guard let i = iso9660_open_ext(imageSource, iso_extension_mask_t(extensionMask)) else {
                log("\(spacing)'\(imagePath)' doesn't look like an ISO image")
                return false
            }
            iso = i
            log("\(spacing)Image is an ISO9660 image")
            jolietLevel = iso9660_ifs_get_joliet_level(i)
            if scan {
                var tmp: UnsafeMutablePointer<CChar>?
                if iso9660_ifs_get_volume_id(i, &tmp), let t = tmp {
                    report.label = RufusParser.truncated(String(cString: t), size: RufusConst.labelBufferSize)
                    free(t)
                } else {
                    report.label = ""
                }
            } else {
                if extensionMask & (ISOExtension.joliet | ISOExtension.rockRidge) != 0 {
                    log("\(spacing)This image will be extracted using \((extensionMask & ISOExtension.joliet) != 0 ? "Joliet" : "Rock Ridge") extensions (if present)")
                } else {
                    log("\(spacing)This image will not be extracted using any ISO extensions")
                }
            }
            r = try isoExtractFiles(i, "")
        }

        if scan {
            postScan(iso: iso)
        } else {
            try postExtract(iso: iso, r: &r)
        }
        return r == 0
    }

    private func postScan(iso: OpaquePointer?) {
        var pvd = iso9660_pvd_t()
        // _stat64U() follows symbolic links; FileManager.attributesOfItem would report the link's own size
        var st = stat()
        if iso9660_ifs_read_pvd(iso, &pvd), stat(imageSource, &st) == 0 {
            report.mismatchSize = Int64(iso9660_get_pvd_space_size(&pvd)) * Int64(isoBlockSize) - Int64(st.st_size)
        }
        // Remove trailing spaces from the label (isspaceU on bytes, k > 0)
        var lb = Array(report.label.utf8)
        var k = lb.count - 1
        while k > 0 && (lb[k] == 0x20 || (lb[k] >= 0x09 && lb[k] <= 0x0D)) { lb.removeLast(); k -= 1 }
        report.label = String(decoding: lb, as: UTF8.self)
        report.projectedSize = UInt64(Double(totalBlocks) * Double(isoBlockSize) * Double(Float(1.01)))

        if !configPath.isEmpty {
            var cfg = String(repeating: "_", count: 127)
            for c in configPath {
                if Self.stricmp(c, "/boot/i386/loader/isolinux.cfg") || Self.stricmp(c, "/boot/x86_64/loader/isolinux.cfg") {
                    cfg = c
                    report.needsSyslinuxOverwrite = true
                    break
                }
                if cfg.utf8.count >= c.utf8.count { cfg = c }
            }
            report.cfgPath = RufusParser.truncated(cfg, size: 128)
            log("  Will use '\(report.cfgPath)' for Syslinux")
            var slIndex = 0
            for (i, p) in isolinuxPath.enumerated() {
                guard let buf = readFile(p) else { log("  Could not access \(p)"); continue }
                let (v, ext) = RufusParser.syslinuxVersion(buf)
                if report.slVersion == 0 {
                    report.slVersionExt = RufusParser.truncated(ext, size: 32)
                    report.slVersion = v
                    slIndex = i
                } else if report.slVersion != v || report.slVersionExt != RufusParser.truncated(ext, size: 32) {
                    log(String(format: "  Found conflicting Isolinux versions:\r\n  '%@' (%d.%02d%@) vs '%@' (%d.%02d%@)",
                               isolinuxPath[slIndex], report.slVersion >> 8, report.slVersion & 0xFF, report.slVersionExt,
                               p, v >> 8, v & 0xFF, ext))
                    let cb = Array(report.cfgPath.utf8)
                    var j = cb.count
                    while j > 0 && (j >= cb.count || cb[j] != 0x2F) { j -= 1 }
                    if Self.strnicmp(report.cfgPath, p, j) || j == 0 {
                        report.slVersionExt = RufusParser.truncated(ext, size: 32)
                        report.slVersion = v
                        slIndex = i
                    }
                }
            }
            if report.slVersion != 0 {
                report.slVersionStr = String(format: "%d.%02d", report.slVersion >> 8, report.slVersion & 0xFF)
                log("  Detected Syslinux version: \(report.slVersionStr)\(report.slVersionExt) (from '\(isolinuxPath[slIndex])')")
                if (hasLdlinuxC32 && (report.slVersion >> 8) < 5) || (!hasLdlinuxC32 && (report.slVersion >> 8) >= 5) {
                    log("  Warning: Conflict between Isolinux version and the presence of ldlinux.c32...")
                }
            } else {
                report.slVersion = Self.embeddedSLVersion[hasLdlinuxC32 ? 1 : 0]
                report.slVersionStr = String(format: "%d.%02d", report.slVersion >> 8, report.slVersion & 0xFF)
                log("  Warning: Could not detect Isolinux version - Forcing to \(report.slVersionStr) (embedded)")
            }
        }
        if !report.isEFIBootable && report.hasEFIImg && rufus_has_efi_img_bootloaders(iso, report.efiImgPath, cLog, logContext) {
            report.hasEFI = 0x8000
        }
        if report.hasWinPE {
            let basedir = ["i386", "amd64", "minint"]
            let idx = (report.winpe & 0x0007) == 0x0007 ? 0 : ((report.winpe & 0x0023) == 0x0023 ? 1 : 2)
            let buf = readFile("/\(basedir[idx])/txtsetup.sif") ?? Data()
            // get_token_data_buffer(…, buf, size): Rufus passes the file size, so the "last byte must be NUL" check
            // is made on the last byte of the file
            if let tmp = RufusParser.getTokenDataBuffer("OsLoadOptions", 1, buf) {
                let low = String(tmp.map { $0.isASCII ? Character($0.lowercased()) : $0 })
                log("  Checking txtsetup.sif:\r\n  OsLoadOptions = \(low)")
                report.usesMinint = low.contains("/minint")
            }
        }
        if report.hasWininst {
            let p = String(report.wininstPath[0].dropFirst(2))
            switch WimReader.info(image: imageSource, path: p, mask: extensionMask) {
            case .success(let w): report.wininstVersion = w.version
            case .failure(let e):
                log("WARNING: Could not get WIM version: Error \(e.code)")
                report.wininstVersion = 0
            }
        }
        if report.hasGrub2 != 0 {
            let grubPath = "/" + String(Self.grubDirname[Int(report.hasGrub2) - 1].dropFirst()) + "/normal.mod"
            report.grub2Version = ""
            if let buf = readFile(grubPath) {
                getGrubVersion(buf, grubPath)
            } else {
                log("  Could not read Grub version from '\(grubPath)'")
            }
            if report.grub2Version.isEmpty {
                log("  Could not detect Grub version")
                report.hasGrub2 &= 0x80
            }
        }
        for e in report.efiBootEntry {
            // MacRufus: a cancelled scan is discarded (rufus.c:1347), so the bootloader analysis stops early
            if isCancelled() { break }
            if e.type == 1 {
                if let buf = readFile(e.path) {
                    report.hasGrub2 |= 0x80
                    getGrubVersion(buf, e.path)
                    getGrubFs(buf)
                } else {
                    log("  Could not read Grub version from '\(e.path)'")
                }
            } else if e.type == 0 {
                if let buf = readFile(e.path) { getEfiBootInfo(buf, e.path) } else { log("  Could not parse '\(e.path)'") }
            }
        }
        let fsName = ["fat", "exfat", "ntfs"]
        for f in grubFilesystems {
            for (j, n) in fsName.enumerated() where Self.stricmp(f, n) { report.hasGrub2FS |= UInt8(1 << j) }
        }
        if !grubFilesystems.isEmpty { log("  Supported GRUB filesystems: \(grubFilesystems.joined(separator: ", "))") }
        report.totalBlocks = totalBlocks
        report.extraBlocks = extraBlocks
    }

    private func postExtract(iso: OpaquePointer?, r: inout Int) throws {
        guard let t = target else { return }
        if report.hasEFI & 0xC000 != 0 {
            if report.hasEFI & 0x4000 != 0 {
                log("Broken UEFI bootloader detected - Applying workaround:")
                try? t.remove("EFI/boot/bootx64.efi")
            }
            dumpFatDir(iso)
        }
        if report.hasSyslinux {
            let path = "syslinux.cfg"
            var exists = t.exists(path)
            if exists && report.needsSyslinuxOverwrite {
                log("Renaming: \(display(path)) ➔ \(display("syslinux.org"))")
                try? t.rename(path, "syslinux.org")
                exists = false
            }
            if !exists {
                // fopen(path, "w"): text mode, every '\n' is written as "\r\n"
                var s = "DEFAULT loadconfig\n\nLABEL loadconfig\n  CONFIG \(report.cfgPath)\n"
                if let slash = report.cfgPath.lastIndex(of: "/"), slash != report.cfgPath.startIndex {
                    s += "  APPEND \(report.cfgPath[..<slash])/\n"
                }
                do {
                    try t.writeFile(path, Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8))
                    log("Created: \(display(path)) → \(report.cfgPath)")
                } catch {
                    log("Unable to create \(display(path)) - booting from USB will not work")
                    r = 1
                }
            }
            // Knoppix: /boot/syslinux → /boot/isolinux symbolic link
            if !symlinkedSyslinux.isEmpty {
                let len = symlinkedSyslinux.utf8.count
                var iso = Array(symlinkedSyslinux.utf8)
                iso[len - 8] = 0x69; iso[len - 7] = 0x73; iso[len - 6] = 0x6F   // ".../syslinux" -> ".../isolinux"
                let isolinuxDir = String(decoding: iso, as: UTF8.self)
                try? t.remove(symlinkedSyslinux)
                try? t.makeDirectory(symlinkedSyslinux)
                for n in ["syslnx32.cfg", "syslnx64.cfg"] {
                    guard t.exists(isolinuxDir + "/" + n) else { continue }
                    let s = "DEFAULT loadconfig\n\nLABEL loadconfig\n  CONFIG /\(isolinuxDir)/\(n)\n  APPEND /\(isolinuxDir)\n"
                    do {
                        try t.writeFile(symlinkedSyslinux + "/" + n, Data(s.replacingOccurrences(of: "\n", with: "\r\n").utf8))
                        log("Created: \(display(symlinkedSyslinux + "/" + n)) → /\(isolinuxDir)/\(n)")
                    } catch {
                        log("Unable to create \(display(symlinkedSyslinux + "/" + n)) - booting from USB may not work")
                        r = 1
                    }
                }
            }
        } else if report.hasAnyBootmgr && opts.enableNTFSCompression {
            // bootmgr might need to be uncompressed: https://github.com/pbatard/rufus/issues/1381
            // RunCommand("compact.exe /u bootmgr* efi/boot/*.efi", dest_dir, TRUE) logs the command's output
            log(RufusISO.compactUncompress(t, ["bootmgr*", "efi/boot/*.efi"], display: display))
        }
        // Exception for Slax Syslinux UEFI bootloaders
        if t.exists("slax/boot/EFI") && !t.exists("EFI") {
            do { try t.rename("slax/boot/EFI", "EFI"); log("Moved: \(display("slax/boot/EFI")) → \(display("EFI"))") } catch {
                log("Could not move \(display("slax/boot/EFI")) → \(display("EFI")): \(error)")
            }
        }
        if let out = md5sumOut {
            try t.writeFile(Self.md5sumName[0], out)
            log("Created: \(display(Self.md5sumName[0])) (\(localized(UInt64(out.count))))")   // iso.c:1660
            // Reset, so that a later extraction doesn't reuse the stale handle (iso.c:1662-1663)
            md5sumOut = nil
        } else if md5sumData != nil {
            md5sumData = nil
        }
    }

    // MARK: DumpFatDir()

    private func dumpFatDir(_ iso: OpaquePointer?) {
        guard let iso, target != nil else { return }
        let box = Unmanaged.passUnretained(self).toOpaque()
        var cb = rufus_fat_dump_cb()
        cb.ctx = box
        cb.log = cLog
        cb.make_dir = { ctx, rel in
            let me = Unmanaged<RufusISO>.fromOpaque(ctx!).takeUnretainedValue()
            let r = RufusISO.windowsPath(String(cString: rel!))
            if me.target!.exists(r) { return 0 }
            do { try me.target!.makeDirectory(r); return 0 } catch { return -1 }
        }
        cb.exists = { ctx, rel in
            let me = Unmanaged<RufusISO>.fromOpaque(ctx!).takeUnretainedValue()
            return me.target!.exists(RufusISO.windowsPath(String(cString: rel!))) ? 1 : 0
        }
        cb.write_file = { ctx, rel, data, size, attributes in
            let me = Unmanaged<RufusISO>.fromOpaque(ctx!).takeUnretainedValue()
            let r = RufusISO.windowsPath(String(cString: rel!))
            me.log("Extracting: \(me.display(r)) (from '\(me.report.efiImgPath)', \(me.localized(UInt64(size))))")   // iso.c:2054
            // The volume root itself (a name that normalises away): CreatePreallocatedFile() fails on Windows
            if r.isEmpty { return -1 }
            do {
                try me.target!.writeFile(r, Data(bytes: data!, count: Int(size)))
            } catch { return -1 }
            // Need to figure out if it's a .conf file (Damn you Solus!!)
            let name = (r as NSString).lastPathComponent
            var props = Props()
            props.isConf = name.utf8.count > 4 && RufusISO.hasSuffixNoCase(name, ".conf")
            if props.isConf { try? me.fixConfig(r, nil, nil, props) }
            // CreatePreallocatedFile(…, diritem.attributes, …) (iso.c:2075). MacRufus deviation: set once the file
            // is complete, so a read-only .conf is still fixed up (Rufus cannot rewrite one).
            let attr = UInt8(truncatingIfNeeded: attributes) & 0x07
            if attr != 0 { me.target!.setAttributes(r, attr) }
            return 0
        }
        _ = rufus_dump_fat_dir(iso, report.efiImgPath, &cb)
    }

    private var logContext: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }
    private let cLog: rufus_iso_log_fn = { ctx, line in
        guard let ctx, let line else { return }
        Unmanaged<RufusISO>.fromOpaque(ctx).takeUnretainedValue().log(String(cString: line))
    }

    // MARK: GRUB / EFI version detection

    /// iso.c GetGrubVersion()
    func getGrubVersion(_ data: Data, _ source: String) {
        let buf = [UInt8](data) + [0]
        let size = data.count
        // grub_version_str[] is matched with memcmp(strlen()) bytes, i.e. including the literal "%s" of the
        // format string GRUB keeps in normal.mod; the version string follows that format string's NUL.
        let full = [Array("GRUB  version %s".utf8), Array("GRUB version %s".utf8)]
        let gdie = Array("grub_debug_is_enabled".utf8)
        var version: [UInt8] = []
        var hasGdie = false
        let maxStr = 32
        // memcmp() at `i`, without copying the bytes (the loop runs once per byte of the file)
        func matches(_ i: Int, _ s: [UInt8]) -> Bool {
            i + s.count <= buf.count && buf.withUnsafeBytes { b in s.withUnsafeBytes { memcmp(b.baseAddress! + i, $0.baseAddress!, s.count) == 0 } }
        }
        if size > maxStr {
            var i = 0
            while i < size - maxStr {
                for j in 0..<full.count {
                    let s = full[j]
                    if buf[i] == s[0] && matches(i, s) {
                        if buf[i + s.count + 1] == 0 { i += 1 }
                        var e = i + s.count + 1
                        var v: [UInt8] = []
                        while e < buf.count && buf[e] != 0 && v.count < 191 { v.append(buf[e]); e += 1 }
                        version = v
                    }
                }
                if buf[i] == gdie[0] && matches(i, gdie) { hasGdie = true }
                i += 1
            }
        }
        let gv = String(decoding: version, as: UTF8.self)
        log("  Detected GRUB version: \(gv) (from '\(source)')")
        if !report.grub2Version.isEmpty { return }
        report.grub2Version = gv
        if report.grub2Version.hasPrefix("0") { report.grub2Version = "" }
        if !report.grub2Version.isEmpty {
            let appendLabel = report.grub2Version == "2.06"
            var v = report.grub2Version
            if (report.hasGrub2 & 0x7F) > 1 { v += "-nonstandard" }
            if hasGdie { v += "-gdie" }
            if appendLabel { v += "-" + report.label }
            report.grub2Version = RufusParser.sanitizeLabel(RufusParser.truncated(v, size: 192))
        }
    }

    /// iso.c GetGrubFs()
    func getGrubFs(_ data: Data) {
        let buf = [UInt8](data) + [0]
        let size = data.count
        let fshelp = Array("fshelp".utf8) + [0]
        guard size > 32 else { return }
        for i in 0..<(size - 32) where buf[i] == 0x66 && Array(buf[i..<(i + fshelp.count)]) == fshelp {
            let s = i + fshelp.count
            guard buf[s] != 0 else { continue }
            var e = s
            while e < buf.count && buf[e] != 0 { e += 1 }
            if e - s < 12 {
                let name = String(decoding: buf[s..<e], as: UTF8.self)
                if !grubFilesystems.contains(name) { grubFilesystems.append(name) }
            }
        }
    }

    /// iso.c GetEfiBootInfo() (log only)
    func getEfiBootInfo(_ data: Data, _ source: String) {
        let buf = [UInt8](data)
        let info: [(String, [UInt8])] = [("Shim", Array("UEFI SHIM\n$Version: ".utf8)),
                                         ("systemd-boot", Array("#### LoaderInfo: systemd-boot ".utf8))]
        guard buf.count > 64 else { return }
        var i = 0
        while i < buf.count - 64 {
            for (label, s) in info where buf[i] == s[0] && i + s.count <= buf.count && Array(buf[i..<(i + s.count)]) == s {
                i += s.count
                var k = 0
                while k < 32 && i + k < buf.count - 1 && !(buf[i + k] == 0x20 || (buf[i + k] >= 0x09 && buf[i + k] <= 0x0D)) { k += 1 }
                log("  Detected \(label) version: \(String(decoding: buf[i..<(i + k)], as: UTF8.self)) (from '\(source)')")
                return
            }
            i += 1
        }
    }
}

/// The result of RufusISO.onLargeStack()'s thread, read after it has signalled
private final class LargeStackResult<T>: @unchecked Sendable { var result: Result<T, Error>? }
