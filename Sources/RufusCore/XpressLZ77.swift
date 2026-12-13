import Foundation

/// "Plain LZ77" compression of [MS-XCA] section 2.3/2.4 (Windows COMPRESS_ALGORITHM_XPRESS, COMPRESSION_FORMAT_XPRESS).
/// `dism /Capture-Ffu` compresses every FFU block with it (FullFlash 3.0 images, compression algorithm 3).
public enum XpressLZ77 {
    public enum DecodeError: Error, Equatable { case truncated, badOffset, overrun }

    /// Decompresses `src` into exactly `dst.count` bytes; returns the number of input bytes consumed.
    @discardableResult
    public static func decompress(_ src: UnsafeRawBufferPointer, into dst: UnsafeMutableRawBufferPointer) throws -> Int {
        let ins = src.bindMemory(to: UInt8.self), out = dst.bindMemory(to: UInt8.self)
        let inEnd = ins.count, outEnd = out.count
        var ip = 0, op = 0
        var flags: UInt32 = 0, flagCount = 0
        var lastLengthHalfByte = -1
        @inline(__always) func u16(_ i: Int) -> Int { Int(ins[i]) | Int(ins[i + 1]) << 8 }
        while op < outEnd {
            if flagCount == 0 {
                guard ip + 4 <= inEnd else { throw DecodeError.truncated }
                flags = UInt32(ins[ip]) | UInt32(ins[ip + 1]) << 8 | UInt32(ins[ip + 2]) << 16 | UInt32(ins[ip + 3]) << 24
                ip += 4
                flagCount = 32
            }
            flagCount -= 1
            if flags & (1 << UInt32(flagCount)) == 0 {
                guard ip < inEnd else { throw DecodeError.truncated }
                out[op] = ins[ip]; op += 1; ip += 1
                continue
            }
            guard ip + 2 <= inEnd else { throw DecodeError.truncated }
            let mt = u16(ip); ip += 2
            var length = mt & 7
            let offset = (mt >> 3) + 1
            if length == 7 {
                if lastLengthHalfByte < 0 {
                    guard ip < inEnd else { throw DecodeError.truncated }
                    length = Int(ins[ip] & 15); lastLengthHalfByte = ip; ip += 1
                } else {
                    length = Int(ins[lastLengthHalfByte] >> 4); lastLengthHalfByte = -1
                }
                if length == 15 {
                    guard ip < inEnd else { throw DecodeError.truncated }
                    length = Int(ins[ip]); ip += 1
                    if length == 255 {
                        guard ip + 2 <= inEnd else { throw DecodeError.truncated }
                        length = u16(ip); ip += 2
                        if length == 0 {
                            guard ip + 4 <= inEnd else { throw DecodeError.truncated }
                            length = u16(ip) | u16(ip + 2) << 16; ip += 4
                        }
                        guard length >= 15 + 7 else { throw DecodeError.truncated }
                        length -= 15 + 7
                    }
                    length += 15
                }
                length += 7
            }
            length += 3
            guard offset <= op else { throw DecodeError.badOffset }
            guard op + length <= outEnd else { throw DecodeError.overrun }
            for _ in 0..<length { out[op] = out[op - offset]; op += 1 }   // may overlap (runs)
        }
        return ip
    }

    /// Worst case output size: every byte a literal, plus a flags word per 32 items and a final one.
    public static func maxCompressedSize(_ n: Int) -> Int { n + 4 * (n / 32 + 2) }

    /// Compresses `src` into `dst` (at least `maxCompressedSize(src.count)` bytes); returns the output size.
    /// Greedy matching over a hash of the next 3 bytes, offsets up to 8192 as the format allows.
    public static func compress(_ src: UnsafeRawBufferPointer, into dst: UnsafeMutableRawBufferPointer) -> Int {
        let ins = src.bindMemory(to: UInt8.self), out = dst.bindMemory(to: UInt8.self)
        let n = ins.count
        precondition(out.count >= maxCompressedSize(n))
        let hashBits = 15
        var head = [Int32](repeating: -1, count: 1 << hashBits)
        var ip = 0, op = 4
        var flags: UInt32 = 0, flagCount = 0, flagPos = 0
        var nibbleIndex = -1
        @inline(__always) func put16(_ v: Int) { out[op] = UInt8(v & 0xFF); out[op + 1] = UInt8(v >> 8 & 0xFF); op += 2 }
        @inline(__always) func put32(_ v: UInt32, at p: Int) {
            out[p] = UInt8(v & 0xFF); out[p + 1] = UInt8(v >> 8 & 0xFF); out[p + 2] = UInt8(v >> 16 & 0xFF); out[p + 3] = UInt8(v >> 24)
        }
        @inline(__always) func hash(_ i: Int) -> Int {
            let v = UInt32(ins[i]) | UInt32(ins[i + 1]) << 8 | UInt32(ins[i + 2]) << 16
            return Int((v &* 2_654_435_761) >> UInt32(32 - hashBits))
        }
        head.withUnsafeMutableBufferPointer { head in
            while ip < n {
                var bestLen = 0, bestOff = 0
                if ip + 3 <= n {
                    let h = hash(ip)
                    let cand = Int(head[h])
                    head[h] = Int32(ip)
                    if cand >= 0 && ip - cand <= 8192 {
                        var l = 0
                        let maxLen = n - ip
                        while l < maxLen && ins[cand + l] == ins[ip + l] { l += 1 }
                        if l >= 3 { bestLen = l; bestOff = ip - cand }
                    }
                }
                if bestLen == 0 {
                    out[op] = ins[ip]; op += 1; ip += 1
                    flags <<= 1
                } else {
                    var length = bestLen - 3
                    let offset = bestOff - 1
                    if length < 7 {
                        put16(offset << 3 | length)
                    } else {
                        put16(offset << 3 | 7)
                        length -= 7
                        if nibbleIndex < 0 {
                            nibbleIndex = op
                            out[op] = UInt8(min(length, 15)); op += 1
                        } else {
                            out[nibbleIndex] |= UInt8(min(length, 15) << 4)
                            nibbleIndex = -1
                        }
                        if length >= 15 {
                            length -= 15
                            if length < 255 {
                                out[op] = UInt8(length); op += 1
                            } else {
                                out[op] = 255; op += 1
                                length += 7 + 15
                                if length < 1 << 16 {
                                    put16(length)
                                } else {
                                    put16(0); put32(UInt32(length), at: op); op += 4
                                }
                            }
                        }
                    }
                    // Index a few positions inside the match, enough for runs and repeats
                    let end = ip + bestLen
                    var k = ip + 1
                    while k < end && k + 3 <= n && k < ip + 8 { head[hash(k)] = Int32(k); k += 1 }
                    if end - 1 > k && end + 2 <= n { head[hash(end - 1)] = Int32(end - 1) }
                    ip = end
                    flags = flags << 1 | 1
                }
                flagCount += 1
                if flagCount == 32 {
                    put32(flags, at: flagPos)
                    flagCount = 0
                    flagPos = op
                    op += 4
                }
            }
        }
        // The remaining flag bits are set, as in [MS-XCA] 2.3.4
        if flagCount == 0 {
            flags = 0xFFFF_FFFF
        } else {
            flags = flags << UInt32(32 - flagCount) | (UInt32(1) << UInt32(32 - flagCount) - 1)
        }
        put32(flags, at: flagPos)
        return op
    }
}
