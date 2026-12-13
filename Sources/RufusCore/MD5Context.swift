import Foundation
import CryptoKit

/// Incremental MD5 (hash.c HASH_MD5 init/write/final) for md5sum.txt generation and updates.
public struct MD5Context {
    private var h = Insecure.MD5()
    public init() {}
    public mutating func update(_ p: UnsafeRawBufferPointer) { h.update(bufferPointer: p) }
    public mutating func update(_ d: Data) { h.update(data: d) }
    public func finalBytes() -> [UInt8] { Array(h.finalize()) }
    public func finalHex() -> String { finalBytes().map { String(format: "%02x", $0) }.joined() }
}
