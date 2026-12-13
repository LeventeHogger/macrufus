import Foundation
import CryptoKit

/// Full Flash Update (.ffu) image format, as published by Microsoft ("FFU image format") and as written by
/// `dism /Capture-Ffu`. Rufus runs DISM for both directions (format.c FormatThread, vhd.c FfuSaveImageThread);
/// MacRufus reads and writes the format itself.
///
/// Layout (every region padded with zeroes to the chunk size):
///   security header (SECURITY_HEADER) + catalog + hash table
///   image header (IMAGE_HEADER) + manifest
///   for each store: store header (STORE_HEADER, v2 adds the multi-store fields) + validation descriptors
///                   + write descriptors (BLOCK_DATA_ENTRY + DISK_LOCATION[]), then the store's block data
/// The hash table holds one SHA-256 per chunk of everything that follows the security region; the catalog is a
/// PKCS #7 certificate trust list that holds the hash of the hash table.
///
/// Compressed images (`dism /Capture-Ffu /Compress:Default`, DISM's default) are FullFlash version 3.0. Microsoft's
/// description stops at 2.0; what follows was read from images DISM 10.0.26100 wrote and checked by decoding them:
/// - the store header has one more UINT32 after the v1 fields: the compression algorithm, 3 =
///   COMPRESS_ALGORITHM_XPRESS ([MS-XCA] plain LZ77, `XpressLZ77`);
/// - every BLOCK_DATA_ENTRY has one more UINT32 after dwBlockCount: the compressed size of its blocks;
/// - the block data is the concatenation of the compressed blocks, without padding;
/// - the hash table still describes the uncompressed image: header chunks as stored, then the chunks of the
///   uncompressed block data, as if it were stored at the (chunk aligned) start of the block data.
public enum FFU {
    public static let securitySignature = Array("SignedImage ".utf8)
    public static let imageSignature = Array("ImageFlash  ".utf8)
    public static let calgSHA256: UInt32 = 0x800C       // ALG_ID CALG_SHA_256
    public static let securityHeaderSize = 32
    public static let imageHeaderSize = 24
    public static let storeHeaderV1Size = 248
    public static let compressionXpress: UInt32 = 3     // COMPRESS_ALGORITHM_XPRESS
    public static let platformIdSize = 192
    public static let maxBlockSize: UInt32 = 64 << 20
    /// Largest uncompressed size of one write descriptor of a compressed image (DISM: one 128 KB block)
    public static let maxCompressedRun = 64 << 20

    /// DISK_ACCESS_METHOD
    public enum AccessMethod: UInt32, Sendable {
        case begin = 0          // DISK_BEGIN: block index from the start of the disk
        case sequential = 1     // DISK_SEQ: right after the previous write
        case end = 2            // DISK_END: block index from the end of the disk
    }

    /// DISK_LOCATION
    public struct DiskLocation: Equatable, Sendable {
        public var method: UInt32
        public var blockIndex: UInt32
        public init(_ method: AccessMethod, _ blockIndex: UInt32) { self.method = method.rawValue; self.blockIndex = blockIndex }
        public init(method: UInt32, blockIndex: UInt32) { self.method = method; self.blockIndex = blockIndex }
    }

    /// BLOCK_DATA_ENTRY: `blockCount` consecutive payload blocks, written to every location.
    public struct WriteDescriptor: Equatable, Sendable {
        public var blockCount: UInt32
        public var locations: [DiskLocation]
        /// FullFlash 3.0: size of the compressed data of these blocks
        public var compressedSize: UInt32 = 0
        public init(blockCount: UInt32, locations: [DiskLocation], compressedSize: UInt32 = 0) {
            self.blockCount = blockCount; self.locations = locations; self.compressedSize = compressedSize
        }
        public func byteSize(compressed: Bool) -> Int { (compressed ? 12 : 8) + 8 * locations.count }
    }

    /// VALIDATION_ENTRY: bytes the target must already hold before the image is written.
    public struct ValidationEntry: Equatable, Sendable {
        public var sectorIndex: UInt32
        public var sectorOffset: UInt32
        public var data: [UInt8]
        public var byteSize: Int { 12 + data.count }
    }

    /// SECURITY_HEADER
    public struct SecurityHeader: Equatable, Sendable {
        public var size: UInt32 = UInt32(securityHeaderSize)
        public var chunkSizeKB: UInt32
        public var algId: UInt32 = calgSHA256
        public var catalogSize: UInt32
        public var hashTableSize: UInt32
        public var chunkSize: Int { Int(chunkSizeKB) * 1024 }
    }

    /// IMAGE_HEADER
    public struct ImageHeader: Equatable, Sendable {
        public var size: UInt32 = UInt32(imageHeaderSize)
        public var manifestLength: UInt32
        public var chunkSize: UInt32
    }

    /// STORE_HEADER (v1 fields, then the v2 multi-store fields when MajorVersion >= 2)
    public struct StoreHeader: Equatable, Sendable {
        public var updateType: UInt32 = 0                   // 0: full flash
        public var majorVersion: UInt16 = 2
        public var minorVersion: UInt16 = 0
        public var fullFlashMajorVersion: UInt16 = 2
        public var fullFlashMinorVersion: UInt16 = 0
        public var platformId = ""
        public var blockSize: UInt32
        public var writeDescriptorCount: UInt32 = 0
        public var writeDescriptorLength: UInt32 = 0
        public var validateDescriptorCount: UInt32 = 0
        public var validateDescriptorLength: UInt32 = 0
        public var initialTableIndex: UInt32 = 0
        public var initialTableCount: UInt32 = 0
        public var flashOnlyTableIndex: UInt32 = 0
        public var flashOnlyTableCount: UInt32 = 0
        public var finalTableIndex: UInt32 = 0
        public var finalTableCount: UInt32 = 0
        // v2
        public var numOfStores: UInt16 = 1
        public var storeIndex: UInt16 = 1
        public var storePayloadSize: UInt64 = 0
        public var devicePath = ""
        // FullFlash 3.0
        public var compressionAlgorithm: UInt32 = 0
        public init(blockSize: UInt32) { self.blockSize = blockSize }

        public var isCompressed: Bool { fullFlashMajorVersion >= 3 }
        public var byteSize: Int {
            FFU.storeHeaderV1Size + (majorVersion >= 2 ? 14 + 2 * devicePath.utf16.count : 0) + (isCompressed ? 4 : 0)
        }
    }

    public struct Store: Sendable {
        public var header: StoreHeader
        public var validation: [ValidationEntry]
        public var writes: [WriteDescriptor]
        /// File offsets of the store header and of the block data
        public var headerOffset: UInt64
        public var payloadOffset: UInt64
        /// Offsets of the same in the uncompressed image, which the hash table describes
        public var logicalHeaderOffset: UInt64
        public var logicalPayloadOffset: UInt64
        public var blockCount: UInt64 { writes.reduce(0) { $0 + UInt64($1.blockCount) } }
        /// Uncompressed size of the block data
        public var payloadSize: UInt64 { blockCount * UInt64(header.blockSize) }
        /// Size of the block data in the file
        public var storedPayloadSize: UInt64 {
            header.isCompressed ? writes.reduce(0) { $0 + UInt64($1.compressedSize) } : payloadSize
        }
    }

    public struct Image: Sendable {
        public var security: SecurityHeader
        public var catalog: [UInt8]
        public var hashTable: [UInt8]
        public var imageHeaderOffset: UInt64
        public var imageHeader: ImageHeader
        public var manifest: String
        public var stores: [Store]
        public var fileSize: UInt64
        public var chunkSize: Int { security.chunkSize }
        /// Hash table entry of a chunk of the uncompressed image
        public func hash(chunkAt logicalOffset: UInt64) -> ArraySlice<UInt8>? {
            guard logicalOffset >= imageHeaderOffset else { return nil }
            let i = (logicalOffset - imageHeaderOffset) / UInt64(chunkSize)
            guard i < UInt64(hashTable.count / 32) else { return nil }
            return hashTable[(Int(i) * 32)..<((Int(i) + 1) * 32)]
        }
    }

    public enum FormatError: Error, CustomStringConvertible, Equatable {
        case notFFU
        case unsupported(String)
        case corrupt(String)
        public var description: String {
            switch self {
            case .notFFU: return "Not an FFU image"
            case .unsupported(let s): return "Unsupported FFU image: \(s)"
            case .corrupt(let s): return "Corrupt FFU image: \(s)"
            }
        }
    }

    public static func pad(_ v: UInt64, _ chunk: Int) -> UInt64 { (v + UInt64(chunk) - 1) / UInt64(chunk) * UInt64(chunk) }

    // MARK: Parsing

    /// Parses every header of an FFU image; `read(offset, count)` returns exactly `count` bytes or throws.
    public static func parse(fileSize: UInt64, read: (UInt64, Int) throws -> [UInt8]) throws -> Image {
        guard fileSize >= UInt64(securityHeaderSize) else { throw FormatError.notFFU }
        var r = ByteReader(try read(0, securityHeaderSize))
        let cb = r.u32()
        guard Array(r.bytes(12)) == securitySignature else { throw FormatError.notFFU }
        var sec = SecurityHeader(chunkSizeKB: r.u32(), catalogSize: 0, hashTableSize: 0)
        sec.size = cb
        sec.algId = r.u32()
        sec.catalogSize = r.u32()
        sec.hashTableSize = r.u32()
        guard cb >= UInt32(securityHeaderSize), sec.chunkSizeKB > 0, sec.chunkSizeKB <= 64 * 1024 else {
            throw FormatError.corrupt("security header")
        }
        guard sec.algId == calgSHA256 else { throw FormatError.unsupported(String(format: "hash algorithm 0x%04X", sec.algId)) }
        guard sec.hashTableSize % 32 == 0 else { throw FormatError.corrupt("hash table size") }
        let chunk = sec.chunkSize
        let secEnd = UInt64(cb) + UInt64(sec.catalogSize) + UInt64(sec.hashTableSize)
        guard secEnd <= fileSize else { throw FormatError.corrupt("truncated security header") }
        let catalog = try read(UInt64(cb), Int(sec.catalogSize))
        let hashTable = try read(UInt64(cb) + UInt64(sec.catalogSize), Int(sec.hashTableSize))

        // Image header + manifest
        let imgOff = pad(secEnd, chunk)
        guard imgOff + UInt64(imageHeaderSize) <= fileSize else { throw FormatError.corrupt("truncated image header") }
        r = ByteReader(try read(imgOff, imageHeaderSize))
        let icb = r.u32()
        guard Array(r.bytes(12)) == imageSignature else { throw FormatError.corrupt("image header signature") }
        let ih = ImageHeader(size: icb, manifestLength: r.u32(), chunkSize: r.u32())
        guard icb >= UInt32(imageHeaderSize), imgOff + UInt64(icb) + UInt64(ih.manifestLength) <= fileSize else {
            throw FormatError.corrupt("image header")
        }
        let man = try read(imgOff + UInt64(icb), Int(ih.manifestLength))
        let manifest = String(decoding: man, as: UTF8.self)

        // Stores
        var stores: [Store] = []
        var off = pad(imgOff + UInt64(icb) + UInt64(ih.manifestLength), chunk)
        var logical = off
        var count = 1
        while stores.count < count {
            guard off + UInt64(storeHeaderV1Size) <= fileSize else { throw FormatError.corrupt("truncated store header") }
            let fixed = try read(off, storeHeaderV1Size)
            var h = parseStoreHeaderV1(fixed)
            var hsize = storeHeaderV1Size
            // DISM writes 128 KB blocks; anything above 64 MB is not an image any tool wrote
            guard h.blockSize > 0, h.blockSize % 512 == 0, h.blockSize <= maxBlockSize else {
                throw FormatError.corrupt("block size")
            }
            if h.majorVersion >= 2 {
                guard off + UInt64(hsize + 14) <= fileSize else { throw FormatError.corrupt("truncated store header") }
                var v = ByteReader(try read(off + UInt64(hsize), 14))
                h.numOfStores = v.u16(); h.storeIndex = v.u16(); h.storePayloadSize = v.u64()
                let plen = Int(v.u16())
                hsize += 14
                let p = try read(off + UInt64(hsize), plen * 2)
                h.devicePath = String(decoding: stride(from: 0, to: p.count, by: 2).map { UInt16(p[$0]) | UInt16(p[$0 + 1]) << 8 },
                                      as: UTF16.self)
                hsize += plen * 2
                if stores.isEmpty { count = max(1, Int(h.numOfStores)) }
            } else {
                h.numOfStores = 1; h.storeIndex = 1
            }
            if h.isCompressed {
                // The compression field follows the v1 fields; images DISM compresses have v1 store headers only
                guard h.majorVersion < 2 else { throw FormatError.unsupported("compressed multi-store image") }
                guard off + UInt64(hsize + 4) <= fileSize else { throw FormatError.corrupt("truncated store header") }
                var v = ByteReader(try read(off + UInt64(hsize), 4))
                h.compressionAlgorithm = v.u32()
                hsize += 4
                guard h.compressionAlgorithm == compressionXpress else {
                    throw FormatError.unsupported("compression algorithm \(h.compressionAlgorithm)")
                }
            }
            let descLen = Int(h.validateDescriptorLength) + Int(h.writeDescriptorLength)
            guard off + UInt64(hsize + descLen) <= fileSize else { throw FormatError.corrupt("truncated descriptors") }
            let desc = try read(off + UInt64(hsize), descLen)
            var d = ByteReader(desc)
            var validation: [ValidationEntry] = []
            for _ in 0..<h.validateDescriptorCount {
                guard d.remaining >= 12 else { throw FormatError.corrupt("validation descriptors") }
                let si = d.u32(), so = d.u32(), bc = Int(d.u32())
                guard d.remaining >= bc else { throw FormatError.corrupt("validation descriptors") }
                validation.append(ValidationEntry(sectorIndex: si, sectorOffset: so, data: Array(d.bytes(bc))))
            }
            guard d.position == Int(h.validateDescriptorLength) else { throw FormatError.corrupt("validation descriptor length") }
            var writes: [WriteDescriptor] = []
            writes.reserveCapacity(Int(h.writeDescriptorCount))
            for _ in 0..<h.writeDescriptorCount {
                guard d.remaining >= (h.isCompressed ? 12 : 8) else { throw FormatError.corrupt("write descriptors") }
                let lc = Int(d.u32()), bc = d.u32()
                let csize = h.isCompressed ? d.u32() : 0
                guard d.remaining >= 8 * lc else { throw FormatError.corrupt("write descriptors") }
                // Blocks written nowhere would escape the drive size check, and the helper decompresses a whole
                // descriptor at once: DISM writes one location and one block per descriptor
                guard lc > 0 else { throw FormatError.corrupt("write descriptor without a location") }
                if h.isCompressed {
                    let size = UInt64(bc) * UInt64(h.blockSize)
                    guard size <= UInt64(maxCompressedRun),
                          UInt64(csize) <= UInt64(XpressLZ77.maxCompressedSize(Int(size))) else {
                        throw FormatError.corrupt("compressed write descriptor size")
                    }
                }
                var locs: [DiskLocation] = []
                for _ in 0..<lc { locs.append(DiskLocation(method: d.u32(), blockIndex: d.u32())) }
                for l in locs where AccessMethod(rawValue: l.method) == nil {
                    throw FormatError.unsupported("disk access method \(l.method)")
                }
                writes.append(WriteDescriptor(blockCount: bc, locations: locs, compressedSize: csize))
            }
            guard d.position == descLen else { throw FormatError.corrupt("write descriptor length") }
            // Block counts and sizes come from the file: sum them with overflow checks before the Store's
            // computed sizes are used (an image's uncompressed block data cannot reach 2^63 bytes)
            let blocks = writes.reduce(UInt64(0)) { $0 + UInt64($1.blockCount) }   // < 2^62: ≤ 2^30 descriptors
            guard blocks <= UInt64(Int64.max) / UInt64(h.blockSize) else { throw FormatError.corrupt("block count") }
            let payload = pad(off + UInt64(hsize + descLen), chunk)
            let lpayload = logical + (payload - off)
            let s = Store(header: h, validation: validation, writes: writes, headerOffset: off, payloadOffset: payload,
                          logicalHeaderOffset: logical, logicalPayloadOffset: lpayload)
            // A compressed image is not padded after its last block
            guard payload <= fileSize, s.storedPayloadSize <= fileSize - payload,
                  lpayload <= UInt64(Int64.max), s.payloadSize <= UInt64(Int64.max) - lpayload else {
                throw FormatError.corrupt("truncated block data")
            }
            if h.majorVersion >= 2 && h.storePayloadSize != 0 && h.storePayloadSize != s.payloadSize {
                throw FormatError.corrupt("store payload size")
            }
            stores.append(s)
            off = pad(payload + s.storedPayloadSize, chunk)
            logical = pad(lpayload + s.payloadSize, chunk)
        }
        guard UInt64(sec.hashTableSize / 32) * UInt64(chunk) >= logical - imgOff else {
            throw FormatError.corrupt("hash table does not cover the image")
        }
        return Image(security: sec, catalog: catalog, hashTable: hashTable, imageHeaderOffset: imgOff, imageHeader: ih,
                     manifest: manifest, stores: stores, fileSize: fileSize)
    }

    static func parseStoreHeaderV1(_ b: [UInt8]) -> StoreHeader {
        var r = ByteReader(b)
        let upd = r.u32()
        let maj = r.u16(), mnr = r.u16(), fmaj = r.u16(), fmin = r.u16()
        let plat = r.bytes(platformIdSize)
        var h = StoreHeader(blockSize: 0)
        h.updateType = upd; h.majorVersion = maj; h.minorVersion = mnr
        h.fullFlashMajorVersion = fmaj; h.fullFlashMinorVersion = fmin
        h.platformId = String(decoding: plat.prefix { $0 != 0 }, as: UTF8.self)
        h.blockSize = r.u32()
        h.writeDescriptorCount = r.u32(); h.writeDescriptorLength = r.u32()
        h.validateDescriptorCount = r.u32(); h.validateDescriptorLength = r.u32()
        h.initialTableIndex = r.u32(); h.initialTableCount = r.u32()
        h.flashOnlyTableIndex = r.u32(); h.flashOnlyTableCount = r.u32()
        h.finalTableIndex = r.u32(); h.finalTableCount = r.u32()
        return h
    }

    // MARK: Disk locations

    /// Byte offset on a disk of `diskSize` bytes for block `n` (0-based) of a run written to `loc`.
    /// `cursor` is the end of the previous write, for DISK_SEQ. Returns nil when the block falls outside the disk.
    public static func diskOffset(_ loc: DiskLocation, block n: UInt32, blockSize: UInt32, diskSize: UInt64,
                                  cursor: UInt64) -> UInt64? {
        let bs = UInt64(blockSize)
        let off: UInt64
        switch AccessMethod(rawValue: loc.method) {
        case .begin: off = (UInt64(loc.blockIndex) + UInt64(n)) * bs
        case .sequential: off = cursor + UInt64(n) * bs
        case .end:
            // DISK_END: block index counted backwards from the last whole block of the disk. DISM 10.0.26100 never
            // writes it (an odd-sized disk loses its last partial block), so this follows Microsoft's description.
            let last = diskSize / bs
            guard UInt64(loc.blockIndex) + 1 <= last else { return nil }
            off = (last - 1 - UInt64(loc.blockIndex) + UInt64(n)) * bs
        case nil: return nil
        }
        guard off + bs <= diskSize else { return nil }
        return off
    }

    // MARK: Serialisation

    public static func bytes(_ h: SecurityHeader) -> [UInt8] {
        var w = ByteWriter()
        w.u32(h.size); w.raw(securitySignature); w.u32(h.chunkSizeKB); w.u32(h.algId)
        w.u32(h.catalogSize); w.u32(h.hashTableSize)
        return w.b
    }

    public static func bytes(_ h: ImageHeader) -> [UInt8] {
        var w = ByteWriter()
        w.u32(h.size); w.raw(imageSignature); w.u32(h.manifestLength); w.u32(h.chunkSize)
        return w.b
    }

    public static func bytes(_ h: StoreHeader) -> [UInt8] {
        var w = ByteWriter()
        w.u32(h.updateType); w.u16(h.majorVersion); w.u16(h.minorVersion)
        w.u16(h.fullFlashMajorVersion); w.u16(h.fullFlashMinorVersion)
        var plat = Array(h.platformId.utf8.prefix(platformIdSize - 1))
        plat += [UInt8](repeating: 0, count: platformIdSize - plat.count)
        w.raw(plat)
        for v in [h.blockSize, h.writeDescriptorCount, h.writeDescriptorLength, h.validateDescriptorCount,
                  h.validateDescriptorLength, h.initialTableIndex, h.initialTableCount, h.flashOnlyTableIndex,
                  h.flashOnlyTableCount, h.finalTableIndex, h.finalTableCount] { w.u32(v) }
        if h.majorVersion >= 2 {
            w.u16(h.numOfStores); w.u16(h.storeIndex); w.u64(h.storePayloadSize)
            let p = Array(h.devicePath.utf16)
            w.u16(UInt16(p.count))
            for c in p { w.u16(c) }
        }
        if h.isCompressed { w.u32(h.compressionAlgorithm) }
        return w.b
    }

    public static func bytes(_ v: [ValidationEntry]) -> [UInt8] {
        var w = ByteWriter()
        for e in v { w.u32(e.sectorIndex); w.u32(e.sectorOffset); w.u32(UInt32(e.data.count)); w.raw(e.data) }
        return w.b
    }

    public static func bytes(_ d: [WriteDescriptor], compressed: Bool) -> [UInt8] {
        var w = ByteWriter()
        for e in d {
            w.u32(UInt32(e.locations.count)); w.u32(e.blockCount)
            if compressed { w.u32(e.compressedSize) }
            for l in e.locations { w.u32(l.method); w.u32(l.blockIndex) }
        }
        return w.b
    }

    // MARK: Hashing

    /// SHA-256 of one chunk, as stored in the hash table
    public static func chunkHash(_ p: UnsafeRawBufferPointer) -> [UInt8] { Array(SHA256.hash(data: p)) }
}

/// Little-endian writer
struct ByteWriter {
    var b: [UInt8] = []
    mutating func raw<S: Sequence>(_ s: S) where S.Element == UInt8 { b.append(contentsOf: s) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { b.append(contentsOf: $0) } }
}

/// Little-endian reader over a byte array
struct ByteReader {
    let b: [UInt8]
    private(set) var position = 0
    init(_ b: [UInt8]) { self.b = b }
    var remaining: Int { b.count - position }
    mutating func bytes(_ n: Int) -> ArraySlice<UInt8> { defer { position += n }; return b[position..<(position + n)] }
    mutating func u16() -> UInt16 { defer { position += 2 }; return UInt16(b[position]) | UInt16(b[position + 1]) << 8 }
    mutating func u32() -> UInt32 {
        defer { position += 4 }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[position + $1]) << (8 * UInt32($1)) }
    }
    mutating func u64() -> UInt64 { let lo = UInt64(u32()); return lo | UInt64(u32()) << 32 }
}
