import Foundation
import CBled

/// Swift side of Rufus' Bled library (vhd.c file_assoc / IsCompressedBootableImage, format.c WriteDrive).
/// Bled keeps global state: calls must not overlap (the helper and the scanner each run one at a time).
public enum Bled {
    // bled_compression_type + format.h IMG_COMPRESSION_*
    public static let none: UInt8 = 0, zip: UInt8 = 1, lzw: UInt8 = 2, gzip: UInt8 = 3, lzma: UInt8 = 4,
                      bzip2: UInt8 = 5, xz: UInt8 = 6, sevenZip: UInt8 = 7, vtsi: UInt8 = 8, zstd: UInt8 = 9
    public static let max: UInt8 = 10
    public static let ffu: UInt8 = max, vhd: UInt8 = max + 1, vhdx: UInt8 = max + 2

    /// vhd.c file_assoc[] (matched case-insensitively on the last extension)
    public static func compressionType(forPath path: String) -> UInt8 {
        switch (path as NSString).pathExtension.lowercased() {
        case "zip": return zip
        case "z": return lzw
        case "gz": return gzip
        case "lzma": return lzma
        case "bz2": return bzip2
        case "xz": return xz
        case "vtsi": return vtsi
        case "zst": return zstd
        case "ffu": return ffu
        case "vhd": return vhd
        case "vhdx": return vhdx
        default: return none
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) static var cancelFlag: UInt = 0
    nonisolated(unsafe) static var logSink: ((String) -> Void)?
    nonisolated(unsafe) static var progressSink: ((Int64) -> Void)?
    nonisolated(unsafe) static var switchSink: ((String, UInt64) -> Void)?
    nonisolated(unsafe) static var sectorSize: Int = 512
    nonisolated(unsafe) static var secBuf = [UInt8]()
    nonisolated(unsafe) static var secBufPos = 0
    /// The device write sector_write() issues (_write() in Rufus); tests stand in a device for it.
    nonisolated(unsafe) static var deviceWrite: (Int32, UnsafeRawPointer, Int) -> Int = { write($0, $1, $2) }

    private static let printer: @convention(c) (UnsafePointer<CChar>?) -> Void = { line in
        if let line { Bled.logSink?(String(cString: line).trimmingCharacters(in: .newlines)) }
    }

    private static let progress: @convention(c) (Int64) -> Void = { n in Bled.progressSink?(n) }

    private static let switchFile: @convention(c) (UnsafePointer<CChar>?, UInt64) -> Void = { name, size in
        if let name { Bled.switchSink?(String(cString: name), size) }
    }

    /// format.c sector_write(): buffers partial sectors so the device only ever sees whole sectors.
    private static let sectorWrite: @convention(c) (Int32, UnsafeRawPointer?, UInt32) -> Int32 = { fd, ptr, count in
        guard let ptr else { return -1 }
        let buf = ptr.assumingMemoryBound(to: UInt8.self)
        let sec = Bled.sectorSize
        var count = Int(count), fill = 0
        // bled's gunzip ends with a 0-byte write when the data ends on its window: _write() returns 0 for it on
        // Windows, while a macOS raw device fails it with EINVAL
        if count == 0 { return 0 }
        if Bled.secBufPos == 0 && count % sec == 0 { return Int32(Bled.deviceWrite(fd, buf, count)) }
        if Bled.secBufPos > 0 {
            fill = min(sec - Bled.secBufPos, count)
            Bled.secBuf.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress! + Bled.secBufPos, buf, fill) }
            Bled.secBufPos += fill
            if Bled.secBufPos < sec { return Int32(count) }
            Bled.secBufPos = 0
            let w = Bled.secBuf.withUnsafeBufferPointer { Bled.deviceWrite(fd, $0.baseAddress!, sec) }
            if w != sec { return Int32(w) }
        }
        let secNum = (count - fill) / sec
        let w = Bled.deviceWrite(fd, buf + fill, secNum * sec)
        if w < 0 { return Int32(w) }
        if w != secNum * sec { return Int32(fill + w) }
        let rest = count - fill - secNum * sec
        if rest > 0 {
            Bled.secBuf.withUnsafeMutableBufferPointer { _ = memcpy($0.baseAddress!, buf + fill + secNum * sec, rest) }
            Bled.secBufPos = rest
        }
        count = fill + secNum * sec + rest
        return Int32(count)
    }

    private static func withLibrary<T>(bufferSize: UInt32 = 0, sectorWrites: Bool = false,
                                       _ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        cancelFlag = 0
        // Never NULL: Bled would printf() to stdout, which carries the helper's JSON stream
        bled_mac_log_cb = printer
        _ = bled_mac_init(bufferSize, sectorWrites ? sectorWrite : nil, progressSink != nil ? progress : nil,
                          switchSink != nil ? switchFile : nil, &cancelFlag)
        defer { bled_exit() }
        return body()
    }

    /// bled_get_uncompressed_size(): ≤ 0 when unknown.
    public static func uncompressedSize(_ path: String, type: UInt8) -> Int64 {
        guard type > none && type < max else { return -1 }
        return withLibrary { bled_get_uncompressed_size(path, Int32(type)) }
    }

    /// bled_uncompress_to_buffer(): the first `size` bytes of the uncompressed stream.
    public static func uncompressPrefix(_ path: String, type: UInt8, size: Int) -> Data? {
        guard type > none && type < max else { return nil }
        var d = Data(count: size)
        let n = withLibrary {
            d.withUnsafeMutableBytes { bled_uncompress_to_buffer(path, $0.baseAddress!.assumingMemoryBound(to: CChar.self), size, Int32(type)) }
        }
        return n == Int64(size) ? d : nil
    }

    /// bled_uncompress_from_buffer_to_buffer(): `src` decompressed into `size` bytes; nil unless exactly `size` came out
    /// (net.c:900-907, the Fido script).
    public static func uncompressBuffer(_ src: Data, size: Int, type: UInt8) -> Data? {
        guard type > none && type < max, size > 0, !src.isEmpty else { return nil }
        var d = Data(count: size)
        let n = withLibrary {
            src.withUnsafeBytes { s in
                d.withUnsafeMutableBytes {
                    bled_uncompress_from_buffer_to_buffer(s.baseAddress!.assumingMemoryBound(to: CChar.self), src.count,
                                                          $0.baseAddress!.assumingMemoryBound(to: CChar.self), size, Int32(type))
                }
            }
        }
        return n == Int64(size) ? d : nil
    }

    /// stdio.c ExtractZip():bled_uncompress_to_dir(src, dir, BLED_COMPRESSION_ZIP). `switchFile` is Bled's
    /// switch_function (print_extracted_file()): the path of each file as it is created below `dir`, and its size.
    /// Entry names cannot lead out of `dir` (bled_mac_path.c). Returns the number of bytes extracted, ≤ 0 on error.
    /// `progress` is Bled's progress_function (update_progress()): minus the archive size first, then bytes read.
    public static func uncompressZip(_ src: String, toDirectory dir: String, progress: @escaping (Int64) -> Void,
                                     isCancelled: @escaping () -> Bool, log: @escaping (String) -> Void,
                                     switchFile: @escaping (String, UInt64) -> Void) -> Int64 {
        progressSink = { n in
            if isCancelled() { Bled.cancelFlag = 1 }
            progress(n)
        }
        logSink = log
        switchSink = switchFile
        defer { progressSink = nil; logSink = nil; switchSink = nil }
        return withLibrary(bufferSize: 256 * 1024) { bled_uncompress_to_dir(src, dir, Int32(zip)) }
    }

    /// uncompressZip() with flat staging (bled_mac_set_flat_staging()): `fileStarted(rel, size, staged)` gets each
    /// entry's normalised name below `dir`, its size, and the file Bled writes it to ("<dir>/<n>"). When it is
    /// called, the previous file is complete.
    public static func uncompressZipStaged(_ src: String, toDirectory dir: String, progress: @escaping (Int64) -> Void,
                                           isCancelled: @escaping () -> Bool, log: @escaping (String) -> Void,
                                           fileStarted: @escaping (_ rel: String, _ size: UInt64, _ staged: String) -> Void) -> Int64 {
        var n = 0
        let prefix = dir + "/"
        bled_mac_set_flat_staging(1)
        defer { bled_mac_set_flat_staging(0) }
        return uncompressZip(src, toDirectory: dir, progress: progress, isCancelled: isCancelled, log: log) { path, size in
            let staged = prefix + String(n)
            n += 1
            fileStarted(path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path, size, staged)
        }
    }

    /// WriteDrive() compressed branch: stream `src` into the (raw) device `dstFD`, whole sectors only.
    /// Returns bled's result; on success any trailing partial sector is padded and written.
    public static func uncompress(srcFD: Int32, dstFD: Int32, type: UInt8, sectorSize: Int,
                                  progress: @escaping (Int64) -> Void, isCancelled: @escaping () -> Bool,
                                  log: @escaping (String) -> Void, finished: () -> Void = {}) -> Int64 {
        Bled.sectorSize = sectorSize
        secBuf = [UInt8](repeating: 0, count: sectorSize)
        secBufPos = 0
        progressSink = { n in
            if isCancelled() { Bled.cancelFlag = 1 }
            progress(n)
        }
        logSink = log
        defer { progressSink = nil; logSink = nil }
        let r = withLibrary(bufferSize: 256 * 1024, sectorWrites: true) {
            bled_uncompress_with_fds(srcFD, dstFD, Int32(type))
        }
        finished()      // bled_exit(); uprintfs("\r\n"): the progress markers end before the notice (format.c:1304-1306)
        if r >= 0 && secBufPos != 0 {
            log("Notice: Compressed image data didn't end on block boundary.")
            for i in secBufPos..<sectorSize { secBuf[i] = 0 }
            _ = secBuf.withUnsafeBufferPointer { write(dstFD, $0.baseAddress!, sectorSize) }
        }
        return r
    }
}
