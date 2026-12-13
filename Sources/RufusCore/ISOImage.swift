import Foundation
import CCdio

// Thin Swift layer over Rufus' bundled libcdio (CCdio): opening an image the way iso.c does (UDF first, then
// ISO9660 with an extension mask) and reading single files (ReadISOFileToBuffer, the wimlib "iso|path" reader).

/// iso.c ISO_EXTENSION_* masks
public enum ISOExtension {
    public static let all: UInt8 = 0xFF
    public static let none: UInt8 = 0x00
    public static let joliet: UInt8 = 0x07          // JOLIET_LEVEL1 | LEVEL2 | LEVEL3
    public static let rockRidge: UInt8 = 0x08
}

public let isoBlockSize = 2048                      // ISO_BLOCKSIZE == UDF_BLOCKSIZE
let isoBufferSize = 64 * 1024                       // ISO_BUFFER_SIZE

/// A file opened inside an image, for random access reads (wimlib file_io.c udf_pread/iso_pread).
final class ISOFileReader {
    private var udf: OpaquePointer?
    private var udfRoot: UnsafeMutablePointer<udf_dirent_t>?
    private var udfFile: UnsafeMutablePointer<udf_dirent_t>?
    private var iso: OpaquePointer?
    private var stat: UnsafeMutablePointer<iso9660_stat_t>?
    let size: UInt64

    /// Same open order as ReadISOFileToBuffer(): UDF if the image opens as UDF (no fallback when the file is
    /// missing there), ISO9660 with `mask` otherwise.
    init?(image: String, path: String, mask: UInt8) {
        ISOImage.installCdioLogHandler
        if let u = udf_open(image) {
            udf = u
            guard let root = udf_get_root(u, true, 0), let f = udf_fopen(root, path) else {
                if let r = udf_get_root(u, true, 0) { udf_dirent_free(r) }
                udf_close(u)
                return nil
            }
            udfRoot = root
            udfFile = f
            size = udf_get_file_length(f)
        } else {
            guard let i = iso9660_open_ext(image, iso_extension_mask_t(mask)) else { return nil }
            iso = i
            guard let s = iso9660_ifs_stat_translate(i, path) else { iso9660_close(i); return nil }
            stat = s
            size = s.pointee.total_size
        }
    }

    deinit {
        if let s = stat { iso9660_stat_free(s) }
        if let f = udfFile { udf_dirent_free(f) }
        if let r = udfRoot { udf_dirent_free(r) }
        if let i = iso { iso9660_close(i) }
        if let u = udf { udf_close(u) }
    }

    /// pread(): `count` bytes at `offset` (clamped to the file size). Returns nil on read errors.
    func read(offset: UInt64, count: Int) -> Data? {
        guard offset <= size else { return nil }
        let count = Int(min(UInt64(count), size - offset))
        if count == 0 { return Data() }
        let bs = UInt64(isoBlockSize)
        let first = offset / bs
        let last = (offset + UInt64(count) - 1) / bs
        let nblocks = Int(last - first + 1)
        var buf = Data(count: nblocks * isoBlockSize)
        let ok: Bool = buf.withUnsafeMutableBytes { p in
            if let f = udfFile {
                guard udf_setpos(f, off_t(first * bs)) else { return false }
                var done = 0
                while done < nblocks {
                    let r = udf_read_block(f, p.baseAddress! + done * isoBlockSize, nblocks - done)
                    if r <= 0 { return false }
                    done += (r + isoBlockSize - 1) / isoBlockSize
                }
                return true
            } else if let i = iso, let s = stat {
                let lsn = lsn_t(Int64(s.pointee.lsn) + Int64(first))
                return iso9660_iso_seek_read(i, p.baseAddress, lsn, nblocks) == nblocks * isoBlockSize
            }
            return false
        }
        guard ok else { return nil }
        let skip = Int(offset - first * bs)
        return buf.subdata(in: skip..<(skip + count))
    }
}

public enum ISOImage {
    /// The size of a file inside the image (UDF, or ISO9660 with all its extents), nil if it is not there
    public static func fileSize(image: String, path: String, mask: UInt8 = ISOExtension.all) -> UInt64? {
        ISOFileReader(image: image, path: path, mask: mask)?.size
    }

    /// rufus.c:3713 installs libcdio_log_handler() at startup; libcdio's default handler would exit() the process
    /// on an error. Until an extraction logs them (RufusISO.run()), libcdio's messages are dropped.
    static let installCdioLogHandler: Void = rufus_cdio_set_log(nil, nil, Int32(CDIO_LOG_WARN.rawValue))

    /// iso.c ReadISOFileToBuffer(): the whole file (≤ 1 GB) or nil. Rufus appends a NUL that is not part of the size.
    public static func readFile(image: String, path: String, mask: UInt8 = ISOExtension.all,
                                log: ((String) -> Void)? = nil) -> Data? {
        installCdioLogHandler
        if let u = udf_open(image) {
            defer { udf_close(u) }
            guard let root = udf_get_root(u, true, 0) else { log?("Could not locate UDF root directory"); return nil }
            defer { udf_dirent_free(root) }
            guard let f = udf_fopen(root, path) else { log?("Could not locate file \(path) in ISO image"); return nil }
            defer { udf_dirent_free(f) }
            let len = udf_get_file_length(f)
            if len > 1 << 30 { log?("Only files smaller than 1 GB are supported"); return nil }
            let nblocks = Int((len + UInt64(isoBlockSize) - 1) / UInt64(isoBlockSize))
            var d = Data(count: nblocks * isoBlockSize)
            let r = d.withUnsafeMutableBytes { udf_read_block(f, $0.baseAddress, nblocks) }
            if r < 0 || UInt64(r) != len { log?("Error reading UDF file \(path)"); return nil }
            if len == 0 { return nil }
            return d.prefix(Int(len))
        }
        guard let i = iso9660_open_ext(image, iso_extension_mask_t(mask)) else { log?("Unable to open image '\(image)'"); return nil }
        defer { iso9660_close(i) }
        guard let s = iso9660_ifs_stat_translate(i, path) else {
            log?("Could not get ISO-9660 file information for file \(path)"); return nil
        }
        defer { iso9660_stat_free(s) }
        let len = s.pointee.total_size
        if len > 1 << 30 { log?("Only files smaller than 1 GB are supported"); return nil }
        let nblocks = Int((len + UInt64(isoBlockSize) - 1) / UInt64(isoBlockSize))
        var d = Data(count: nblocks * isoBlockSize)
        let r = d.withUnsafeMutableBytes { iso9660_iso_seek_read(i, $0.baseAddress, s.pointee.lsn, nblocks) }
        if r != nblocks * isoBlockSize { log?("Error reading ISO file \(path)"); return nil }
        if len == 0 { return nil }
        return d.prefix(Int(len))
    }
}

// MARK: - WIM header / XML (what wimlib_get_wim_info() and wimlib_get_xml_data() return)

public struct WimFileInfo {
    public var version: UInt32
    public var imageCount: UInt32
    public var xml: Data            // UTF-16LE, as stored in the WIM
}

/// A wimlib error code (WIMLIB_ERR_*)
public struct WimError: Error, CustomStringConvertible {
    public let code: Int32
    public var description: String { "\(code)" }
}

public enum WimReader {
    static let magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    static let wimVersionDefault: UInt32 = 0x10D00, wimVersionSolid: UInt32 = 0xE00

    /// Reads the WIM header and XML data through `read(offset, count)`. Returns a wimlib error code on failure.
    public static func info(size: UInt64, read: (UInt64, Int) -> Data?) -> Result<WimFileInfo, WimError> {
        guard let h = read(0, 208), h.count == 208 else { return .failure(WimError(code: 11)) }       // WIMLIB_ERR_READ
        let b = [UInt8](h)
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) | UInt64(u32(o + 4)) << 32 }
        guard Array(b[0..<8]) == magic else { return .failure(WimError(code: 13)) }                      // WIMLIB_ERR_NOT_A_WIM_FILE
        guard u32(8) == 208 else { return .failure(WimError(code: 12)) }                                // WIMLIB_ERR_INVALID_HEADER
        let version = u32(12)
        guard version == wimVersionDefault || version == wimVersionSolid else { return .failure(WimError(code: 30)) } // ERR_UNKNOWN_VERSION
        let imageCount = u32(44)
        // xml_data_reshdr at 72: size_in_wim (7 bytes) | flags (1) | offset_in_wim (8) | uncompressed_size (8)
        let xmlSize = u64(72) & 0x00FF_FFFF_FFFF_FFFF
        let xmlOffset = u64(80)
        guard xmlSize > 0, xmlSize < 1 << 28, xmlOffset <= size, xmlSize <= size - xmlOffset,
              let xml = read(xmlOffset, Int(xmlSize)), xml.count == Int(xmlSize) else { return .failure(WimError(code: 33)) } // ERR_XML
        return .success(WimFileInfo(version: version, imageCount: imageCount, xml: xml))
    }

    public static func info(path: String) -> Result<WimFileInfo, WimError> {
        guard let fh = FileHandle(forReadingAtPath: path) else { return .failure(WimError(code: 9)) }  // WIMLIB_ERR_OPEN
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        return info(size: size) { off, n in
            try? fh.seek(toOffset: off)
            return try? fh.read(upToCount: n)
        }
    }

    public static func info(image: String, path: String, mask: UInt8) -> Result<WimFileInfo, WimError> {
        guard let f = ISOFileReader(image: image, path: path, mask: mask) else { return .failure(WimError(code: 9)) }
        return info(size: f.size) { f.read(offset: $0, count: $1) }
    }
}

/// The parts of a WIM XML index Rufus reads (ezxml_get_val(pxml, "IMAGE", index, "WINDOWS", 0, ...)).
public struct WimXML {
    public struct Image {
        public var index: Int
        public var name: String?
        public var displayName: String?
        public var description: String?
        public var arch: Int?
        public var major: String?, minor: String?, build: String?, spBuild: String?
        public var languages: [String]
    }
    public var images: [Image] = []

    public init?(_ data: Data) {
        var d = data
        if d.starts(with: [0xFF, 0xFE]) { d = d.dropFirst(2) }
        let s = String(decoding: d.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }.map { UInt16(littleEndian: $0) },
                       as: UTF16.self)
        // The XML comes from the image: never load external entities (XXE)
        guard let doc = try? XMLDocument(xmlString: s, options: [.nodeLoadExternalEntitiesNever]),
              let root = doc.rootElement() else { return nil }
        func child(_ e: XMLElement?, _ n: String) -> XMLElement? { e?.elements(forName: n).first }
        func val(_ e: XMLElement?) -> String? { e?.stringValue }
        for img in root.elements(forName: "IMAGE") {
            let w = child(img, "WINDOWS")
            let v = child(w, "VERSION")
            let langs = child(w, "LANGUAGES")?.elements(forName: "LANGUAGE").compactMap { $0.stringValue } ?? []
            images.append(Image(index: Int(img.attribute(forName: "INDEX")?.stringValue ?? "") ?? images.count + 1,
                                name: val(child(img, "NAME")), displayName: val(child(img, "DISPLAYNAME")),
                                description: val(child(img, "DESCRIPTION")),
                                arch: val(child(w, "ARCH")).flatMap { Int($0) },
                                major: val(child(v, "MAJOR")), minor: val(child(v, "MINOR")),
                                build: val(child(v, "BUILD")), spBuild: val(child(v, "SPBUILD")),
                                languages: langs))
        }
    }

    /// wue.c PopulateWindowsVersionFromXml()
    public func windowsVersion(index: Int) -> WinVersion {
        var v = WinVersion()
        guard index < images.count else { return v }
        let i = images[index]
        v.major = UInt16(truncatingIfNeeded: safeAtoi(i.major))
        v.minor = UInt16(truncatingIfNeeded: safeAtoi(i.minor))
        v.build = UInt16(truncatingIfNeeded: safeAtoi(i.build))
        v.revision = UInt16(truncatingIfNeeded: safeAtoi(i.spBuild))
        if v.major <= 5 {
            v.major = 0; v.minor = 0
        } else if v.major == 6 {
            switch v.minor {
            case 0: v.major = 0
            case 1: v.major = 7; v.minor = 0
            case 2: v.major = 8; v.minor = 0
            case 3: v.major = 8; v.minor = 1
            case 4: v.major = 10; v.minor = 0
            default: break
            }
        } else if v.major == 10 {
            if v.build > 20000 { v.major = 11 }
        }
        return v
    }

    /// safe_atoi(): atoi() of a possibly NULL string
    func safeAtoi(_ s: String?) -> Int32 {
        guard let s else { return 0 }
        return s.withCString { atoi($0) }
    }

    /// WINDOWS/ARCH (PROCESSOR_ARCHITECTURE_*) as the processorArchitecture names of an unattend.xml
    public static func archName(_ a: Int?) -> String {
        switch a {
        case 0: return "x86"
        case 5: return "arm"
        case 6: return "ia64"
        case 9: return "amd64"
        case 12: return "arm64"
        default: return ""
        }
    }
}
