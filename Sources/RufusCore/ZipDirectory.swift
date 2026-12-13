import Foundation

/// MacRufus: the sizes a zip archive's central directory declares (APPNOTE 4.3.12-4.3.16, Zip64 included), so that
/// the helper can check the free space before it stages the extra-files archive. Rufus extracts it straight to the
/// drive and has no such check.
public struct ZipDirectory: Equatable {
    public var entries = 0
    /// The sum and the largest of the uncompressed sizes
    public var totalSize: UInt64 = 0
    public var largestFile: UInt64 = 0

    /// The central directory of the archive open at `fd` (read with pread()), or nil when it cannot be read.
    public static func read(fd: Int32, maxDirectorySize: Int = 64 << 20) -> ZipDirectory? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 22 else { return nil }
        let size = UInt64(st.st_size)
        func get(_ off: UInt64, _ n: Int) -> [UInt8]? {
            guard n >= 0, off <= size, UInt64(n) <= size - off else { return nil }
            var b = [UInt8](repeating: 0, count: n)
            var done = 0
            while done < n {
                let r = b.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, n - done, off_t(off) + off_t(done)) }
                if r < 0 && errno == EINTR { continue }
                if r <= 0 { return nil }
                done += r
            }
            return b
        }
        // End of central directory record: the last one, within the last 64 KB + 22 bytes
        let tailLen = Int(min(size, 65535 + 22))
        guard let tail = get(size - UInt64(tailLen), tailLen) else { return nil }
        var e = -1
        var i = tailLen - 22
        while i >= 0 {
            if u32(tail, i) == 0x0605_4b50 { e = i; break }
            i -= 1
        }
        guard e >= 0 else { return nil }
        var count = UInt64(u16(tail, e + 10)), cdSize = UInt64(u32(tail, e + 12)), cdOffset = UInt64(u32(tail, e + 16))
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            // Zip64 end of central directory locator, then record
            let loc = size - UInt64(tailLen) + UInt64(e)
            guard loc >= 20, let l = get(loc - 20, 20), u32(l, 0) == 0x0706_4b50,
                  let r = get(u64(l, 8), 56), u32(r, 0) == 0x0606_4b50 else { return nil }
            count = u64(r, 32); cdSize = u64(r, 40); cdOffset = u64(r, 48)
        }
        guard cdSize <= UInt64(maxDirectorySize), let cd = get(cdOffset, Int(cdSize)) else { return nil }
        var z = ZipDirectory()
        var p = 0
        while p + 46 <= cd.count, u32(cd, p) == 0x0201_4b50 {
            var usize = UInt64(u32(cd, p + 24))
            let nameLen = Int(u16(cd, p + 28)), extraLen = Int(u16(cd, p + 30)), commentLen = Int(u16(cd, p + 32))
            let extra = p + 46 + nameLen
            guard extra + extraLen + commentLen <= cd.count else { return nil }
            if usize == 0xFFFF_FFFF {
                // Zip64 extended information extra field: the uncompressed size comes first
                var x = extra
                while x + 4 <= extra + extraLen {
                    let id = u16(cd, x), len = Int(u16(cd, x + 2))
                    if id == 0x0001 && len >= 8 && x + 12 <= extra + extraLen { usize = u64(cd, x + 4); break }
                    x += 4 + len
                }
            }
            z.entries += 1
            let (t, o) = z.totalSize.addingReportingOverflow(usize)
            z.totalSize = o ? .max : t
            z.largestFile = max(z.largestFile, usize)
            p = extra + extraLen + commentLen
        }
        guard UInt64(z.entries) == count || count == 0xFFFF else { return nil }
        return z
    }

    private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(u16(b, o)) | UInt32(u16(b, o + 2)) << 16 }
    private static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(u32(b, o)) | UInt64(u32(b, o + 4)) << 32 }
}
