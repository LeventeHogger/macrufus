import Foundation
import CryptoKit

/// Port of Rufus hash.c HashThread(): MD5, SHA1, SHA256 (+ SHA512 with the "extra hashes" setting)
/// of the selected image in one read pass, the algorithms running in parallel on each buffer.
public enum RufusHash {
    public struct Result: Sendable, Equatable {
        public var md5: String
        public var sha1: String
        public var sha256: String
        public var sha512: String?

        /// The uprintf() lines HashThread() logs (SHA512 split after 64 hex chars, like SHA512_HASHSIZE)
        public var logLines: [String] {
            var l = ["  MD5:    \(md5)", "  SHA1:   \(sha1)", "  SHA256: \(sha256)"]
            if let s = sha512 {
                l.append("  SHA512: \(s.prefix(64))")
                l.append("          \(s.dropFirst(64))")
            }
            return l
        }
    }

    /// Why HashThread() stopped: the error it logs and the ErrorStatus it sets (hash.c:2046-2072).
    public enum Failure: Error, Equatable {
        /// "Could not open file: …", ERROR_OPEN_FAILED
        case openFailed(String)
        /// "Read error: …", ERROR_READ_FAULT
        case readFault(String)
        /// CHECK_FOR_USER_CANCEL: ErrorStatus is already ERROR_CANCELLED
        case cancelled

        public var status: UInt32 {
            switch self {
            case .openFailed: return RufusError.rufus(RufusError.openFailed)
            case .readFault: return RufusError.rufus(RufusError.readFault)
            case .cancelled: return RufusError.rufus(RufusError.cancelled)
            }
        }

        public var logLine: String? {
            switch self {
            case .openFailed(let e): return "Could not open file: \(e)"
            case .readFault(let e): return "Read error: \(e)"
            case .cancelled: return nil
            }
        }
    }

    private static func lastError() -> String { String(cString: strerror(errno)) }

    /// Lowercase hex, as IndividualHashThread() formats it.
    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 {
        d.map { String(format: "%02x", $0) }.joined()
    }

    /// `progress(processed, total)` is called for every buffer (MSG_271 with OP_NOOP_WITH_TASKBAR).
    public static func compute(path: String, extraHashes: Bool, isCancelled: () -> Bool = { false },
                               progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> Result {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Failure.openFailed(lastError()) }
        defer { close(fd) }
        _ = fcntl(fd, F_RDAHEAD, 1)
        var st = stat(); fstat(fd, &st)
        let total = UInt64(st.st_size)

        var md5 = Insecure.MD5(), sha1 = Insecure.SHA1(), sha256 = SHA256(), sha512 = SHA512()
        // Larger reads than Rufus' 64 KB: same result, fewer syscalls. Double buffered like hash.c: the next
        // read runs while the current buffer is hashed.
        let chunk = 4 * 1024 * 1024
        let bufs = [UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 64),
                    UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 64)]
        final class Pending: @unchecked Sendable {
            let done = DispatchSemaphore(value: 0)
            var n = 0
            var error = ""
        }
        func startRead(_ buf: UnsafeMutableRawBufferPointer) -> Pending {
            let p = Pending()
            let ptr = buf.baseAddress!
            DispatchQueue.global(qos: .userInitiated).async {
                p.n = read(fd, ptr, chunk)
                if p.n < 0 { p.error = lastError() }
                p.done.signal()
            }
            return p
        }
        var pending = startRead(bufs[0])
        // A read still running when the loop exits (cancel, error) must end before the buffers are freed
        var waited = false
        defer {
            if !waited { pending.done.wait() }
            bufs.forEach { $0.deallocate() }
        }
        var cur = 0
        var processed: UInt64 = 0
        while true {
            progress(processed, total)
            if isCancelled() { throw Failure.cancelled }
            pending.done.wait(); waited = true
            let n = pending.n
            if n < 0 { throw Failure.readFault(pending.error) }
            if n == 0 { break }
            let data = UnsafeRawBufferPointer(rebasing: bufs[cur][0..<n])
            cur = 1 - cur
            pending = startRead(bufs[cur]); waited = false
            DispatchQueue.concurrentPerform(iterations: extraHashes ? 4 : 3) { i in
                switch i {
                case 0: md5.update(bufferPointer: data)
                case 1: sha1.update(bufferPointer: data)
                case 2: sha256.update(bufferPointer: data)
                default: sha512.update(bufferPointer: data)
                }
            }
            processed += UInt64(n)
        }
        progress(processed, total)
        return Result(md5: hex(md5.finalize()), sha1: hex(sha1.finalize()), sha256: hex(sha256.finalize()),
                      sha512: extraHashes ? hex(sha512.finalize()) : nil)
    }

    /// hash.c GetMd5Entry() (Rufus c070e5a, after 4.16): the start of the md5sum.txt line whose path is exactly
    /// `path` ("/sources/setup.exe"), so that "/setup.exe" matches neither "/setup.exe.mui" nor "/x/setup.exe".
    /// A line is "<32 hex> " then ' ' or '*' then the path, a leading "./" counting as "/"; CRLF is accepted. As in
    /// C, the data ends at its first NUL.
    public static func md5Entry(_ data: [UInt8], path: String) -> Int? {
        func skipDotSlash(_ s: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
            s.count >= 2 && s[s.startIndex] == 0x2E && s[s.startIndex + 1] == 0x2F ? s.dropFirst() : s
        }
        let want = skipDotSlash(ArraySlice(path.utf8))
        let end = data.firstIndex(of: 0) ?? data.count
        var line = 0
        while line < end {
            let eol = data[line..<end].firstIndex(of: 0x0A)
            var lineEnd = eol ?? end
            if lineEnd > line && data[lineEnd - 1] == 0x0D { lineEnd -= 1 }
            if lineEnd - line > 34, data[line + 32] == 0x20, data[line + 33] == 0x20 || data[line + 33] == 0x2A,
               skipDotSlash(data[(line + 34)..<lineEnd]).elementsEqual(want) {
                return line
            }
            guard let eol else { break }
            line = eol + 1
        }
        return nil
    }
}

/// hash.c IsBufferInDB() / IsFileInDB(): whether a file Rufus downloads (Syslinux, GRUB, Grub4DOS…) has a SHA-256 of
/// db.h's sha256db[] (HashDBData, generated by scripts/gen-hash-db.py). It decides the ✓ or ✗ of the log line that
/// names the file; the file is used either way. IsFileInDB() hashes the file, which the helper has already read.
public enum RufusHashDB {
    static let sha256 = Set(HashDBData.sha256)

    public static func isBufferInDB(_ d: Data) -> Bool { sha256.contains(RufusHash.hex(SHA256.hash(data: d))) }

    /// "✓" or "✗"
    public static func mark(_ d: Data?) -> String { d.map(isBufferInDB) == true ? "✓" : "✗" }
}
