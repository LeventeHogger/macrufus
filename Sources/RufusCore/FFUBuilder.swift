import Foundation

/// Layout and headers of an FFU image as `dism /Capture-Ffu` writes it: 128 KB chunks and blocks, one v1 store
/// header (platform "*"), one write descriptor per block with a single DISK_BEGIN location, no validation
/// descriptors, dwFinalTableIndex 0 / dwFinalTableCount = number of blocks, and FullFlash 3.0 with XPRESS
/// compressed blocks unless `compressed` is false (2.0, `/Compress:None`).
public struct FFUBuilder {
    public static let chunkSize = 128 * 1024
    public static let blockSize: UInt32 = 128 * 1024

    public let blocks: [UInt64]
    public let compressed: Bool
    public let manifest: [UInt8]
    public let imageHeaderOffset: UInt64
    public let storeHeaderOffset: UInt64
    public let payloadOffset: UInt64
    public let hashCount: Int
    public let catalogSize: Int

    public init(blocks: [UInt64], manifest: String, compressed: Bool) {
        self.blocks = blocks
        self.compressed = compressed
        self.manifest = Array(manifest.utf8)
        let c = UInt64(FFUBuilder.chunkSize)
        catalogSize = FFUCatalog.build(hashTable: [], identifier: [UInt8](repeating: 0, count: 16), date: Date()).count
        let storeHeaderOffset0 = FFU.pad(UInt64(FFU.imageHeaderSize + self.manifest.count), FFUBuilder.chunkSize)
        let descLen = UInt64(blocks.count * (compressed ? 20 : 16))
        let storeHeader = UInt64(FFU.storeHeaderV1Size + (compressed ? 4 : 0))
        let payload0 = storeHeaderOffset0 + FFU.pad(storeHeader + descLen, FFUBuilder.chunkSize)
        let payloadChunks = (UInt64(blocks.count) * UInt64(FFUBuilder.blockSize) + c - 1) / c
        hashCount = Int(payload0 / c + payloadChunks)
        let security = FFU.pad(UInt64(FFU.securityHeaderSize + catalogSize + 32 * hashCount), FFUBuilder.chunkSize)
        imageHeaderOffset = security
        storeHeaderOffset = security + storeHeaderOffset0
        payloadOffset = security + payload0
    }

    public var storeHeader: FFU.StoreHeader {
        var h = FFU.StoreHeader(blockSize: FFUBuilder.blockSize)
        h.majorVersion = 1; h.minorVersion = 0
        h.fullFlashMajorVersion = compressed ? 3 : 2; h.fullFlashMinorVersion = 0
        h.platformId = "*"
        h.writeDescriptorCount = UInt32(blocks.count)
        h.writeDescriptorLength = UInt32(blocks.count * (compressed ? 20 : 16))
        h.finalTableIndex = 0
        h.finalTableCount = UInt32(blocks.count)
        h.compressionAlgorithm = compressed ? FFU.compressionXpress : 0
        return h
    }

    /// Bytes [imageHeaderOffset, payloadOffset): image header, manifest, store header and descriptors.
    public func headerRegion(compressedSizes: [UInt32]) -> [UInt8] {
        var b = FFU.bytes(FFU.ImageHeader(manifestLength: UInt32(manifest.count), chunkSize: UInt32(FFUBuilder.chunkSize / 1024)))
        b += manifest
        b += [UInt8](repeating: 0, count: Int(storeHeaderOffset - imageHeaderOffset) - b.count)
        b += FFU.bytes(storeHeader)
        let desc = blocks.enumerated().map { i, idx in
            FFU.WriteDescriptor(blockCount: 1, locations: [FFU.DiskLocation(.begin, UInt32(idx))],
                                compressedSize: compressed ? compressedSizes[i] : 0)
        }
        b += FFU.bytes(desc, compressed: compressed)
        b += [UInt8](repeating: 0, count: Int(payloadOffset - imageHeaderOffset) - b.count)
        return b
    }

    /// SHA-256 of every chunk of the header region, the first entries of the hash table.
    public static func chunkHashes(_ region: [UInt8]) -> [UInt8] {
        var h = [UInt8]()
        region.withUnsafeBytes { p in
            var o = 0
            while o < p.count {
                h += FFU.chunkHash(UnsafeRawBufferPointer(rebasing: p[o..<min(o + chunkSize, p.count)]))
                o += chunkSize
            }
        }
        return h
    }

    /// Bytes [0, imageHeaderOffset): security header, catalog, hash table.
    public func securityRegion(hashTable: [UInt8], date: Date = Date(), identifier: [UInt8] = PartitionTable.guidBytes(UUID())) -> [UInt8] {
        precondition(hashTable.count == 32 * hashCount)
        let cat = FFUCatalog.build(hashTable: hashTable, identifier: identifier, date: date)
        var b = FFU.bytes(FFU.SecurityHeader(chunkSizeKB: UInt32(FFUBuilder.chunkSize / 1024), catalogSize: UInt32(cat.count),
                                             hashTableSize: UInt32(hashTable.count)))
        b += cat + hashTable
        b += [UInt8](repeating: 0, count: Int(imageHeaderOffset) - b.count)
        return b
    }
}
