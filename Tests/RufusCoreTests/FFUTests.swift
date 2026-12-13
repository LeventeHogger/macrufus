import Foundation
import CryptoKit
import Testing
@testable import RufusCore

/// FFU reading and writing. Expected values come from Microsoft's FFU format description and from images that
/// `dism /Capture-Ffu` (DISM 10.0.26100, WinPE) wrote of a 256 MB GPT disk (FAT32 + NTFS partitions).
@Suite struct FFUFormat {
    static func hex(_ s: String) -> [UInt8] { FormatExNTFS.hex(s) }

    // MARK: Plain LZ77 ([MS-XCA] 2.3/2.4)

    @Test func decodesDISMZeroBlock() throws {
        // A 128 KB all-zero block as DISM compressed it: literal 0, then one match of 131071 bytes at offset 1
        let src = FFUFormat.hex("ffffff7f0007000fff0000fcff0100")
        var out = [UInt8](repeating: 0xEE, count: 131072)
        let used = try src.withUnsafeBytes { s in try out.withUnsafeMutableBytes { try XpressLZ77.decompress(s, into: $0) } }
        #expect(used == 15)
        #expect(out.allSatisfy { $0 == 0 })
        // and the compressor writes the same stream
        let z = [UInt8](repeating: 0, count: 131072)
        var c = [UInt8](repeating: 0, count: XpressLZ77.maxCompressedSize(z.count))
        let n = z.withUnsafeBytes { s in c.withUnsafeMutableBytes { XpressLZ77.compress(s, into: $0) } }
        #expect(Array(c[0..<n]) == src)
    }

    @Test func roundTrips() throws {
        var g = SystemRandomNumberGenerator()
        let text = Array(String(repeating: "line of the known text file\n", count: 3000).utf8)
        let random = (0..<70_000).map { _ in UInt8.random(in: 0...255, using: &g) }
        let mixed = text.prefix(40_000) + [UInt8](repeating: 7, count: 70_000) + random.prefix(20_000) + text.suffix(1)
        for input in [[], [42], [1, 2, 3], text, random, Array(mixed), [UInt8](repeating: 0, count: 300_000)] {
            var c = [UInt8](repeating: 0, count: XpressLZ77.maxCompressedSize(input.count))
            let n = input.withUnsafeBytes { s in c.withUnsafeMutableBytes { XpressLZ77.compress(s, into: $0) } }
            var out = [UInt8](repeating: 0, count: input.count)
            let used = try c.withUnsafeBytes { s in
                try out.withUnsafeMutableBytes { try XpressLZ77.decompress(UnsafeRawBufferPointer(rebasing: s[0..<n]), into: $0) }
            }
            #expect(out == input)
            #expect(used <= n && n - used <= 4)      // at most a trailing flags word is left
        }
    }

    @Test func rejectsBadStreams() {
        var out = [UInt8](repeating: 0, count: 16)
        // A match before any output
        #expect(throws: XpressLZ77.DecodeError.badOffset) {
            try ([0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00] as [UInt8]).withUnsafeBytes { s in try out.withUnsafeMutableBytes { try XpressLZ77.decompress(s, into: $0) } }
        }
        #expect(throws: XpressLZ77.DecodeError.truncated) {
            try ([0x00, 0x00] as [UInt8]).withUnsafeBytes { s in try out.withUnsafeMutableBytes { try XpressLZ77.decompress(s, into: $0) } }
        }
    }

    // MARK: Catalog

    /// The catalog of DISM's uncompressed sample (listIdentifier, time and hashes of that image)
    static let dismCatalog = hex(
        "3082012e06092a864886f70d010702a082011f3082011b02010131003082011006092b0601040182370a01a08201013081fe300c060a"
        + "2b0601040182370c010104108ea51b7c844d174aa34002b752d61eec170d3236313231303230333830385a300e060a2b0601040182370c"
        + "010305003081bc302a041472c22d8972a268f2c6a3745a0b1447515104346731123010060a2b0601040182370c02033102820030818d04"
        + "20decfa25ac33eb079d6f064d342781a5b61515dfbaaa979b287b1f6fd7805e13e31693010060a2b0601040182370c0203310282003055"
        + "060a2b060104018237020104314730453010060a2b060104018237020119a20280003031300d06096086480165030402010500"
        + "0420decfa25ac33eb079d6f064d342781a5b61515dfbaaa979b287b1f6fd7805e13e3100")

    @Test func catalogMatchesDISM() {
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 10; c.hour = 20; c.minute = 38; c.second = 8
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let built = FFUCatalog.build(sha1: FFUFormat.hex("72c22d8972a268f2c6a3745a0b14475151043467"),
                                     sha256: FFUFormat.hex("decfa25ac33eb079d6f064d342781a5b61515dfbaaa979b287b1f6fd7805e13e"),
                                     identifier: FFUFormat.hex("8ea51b7c844d174aa34002b752d61eec"), date: cal.date(from: c)!)
        #expect(built == FFUFormat.dismCatalog)
        #expect(built.count == 306)
    }

    @Test func catalogCheck() {
        let ht = (0..<64).map { UInt8($0) }
        let cat = FFUCatalog.build(hashTable: ht)
        #expect(FFUCatalog.check(catalog: cat, hashTable: ht) == .match)
        #expect(FFUCatalog.check(catalog: cat, hashTable: ht.reversed()) == .mismatch)
        #expect(FFUCatalog.check(catalog: [0x30, 0x00], hashTable: ht) == .noHash)
        #expect(FFUCatalog.subjects(FFUFormat.dismCatalog)?.map(\.count) == [20, 32])
    }

    // MARK: Manifest and GPT

    static func sampleGPT() -> FFUDisk.GPT {
        let t = UUID(uuidString: "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")!
        return FFUDisk.GPT(diskGUID: UUID(uuidString: "63bc5fa9-9d31-4f4e-9956-262970aa35fb")!, currentLBA: 1,
                           alternateLBA: 524287, firstUsableLBA: 34, lastUsableLBA: 524254, entriesLBA: 2, entryCount: 128,
                           entrySize: 128, entriesCRC: 0, partitions: [
                            FFUDisk.GPTEntry(type: t, id: UUID(uuidString: "194a293e-5883-4866-8611-d4d259efe4b3")!,
                                             firstLBA: 128, lastLBA: 131199, attributes: 0, name: "Basic data partition"),
                            FFUDisk.GPTEntry(type: t, id: UUID(uuidString: "0892ee6f-031b-4d5f-ab8d-4e03e33e4176")!,
                                             firstLBA: 131200, lastLBA: 524159, attributes: 0, name: "Basic data partition")])
    }

    @Test func manifestMatchesDISM() {
        // CreationTime=134414086867756510 of the sample
        let date = Date(timeIntervalSince1970: Double(134_414_086_867_756_510 / 10_000_000) - 11_644_473_600
                        + Double(134_414_086_867_756_510 % 10_000_000) / 1e7)
        let m = FFUDisk.manifest(gpt: FFUFormat.sampleGPT(), sectorSize: 512, diskSize: 256 * 1024 * 1024, name: "SRCTEST",
                                 description: "Created by Rufus (https://rufus.ie)", date: date)
        let p = "[Partition]\r\nAttributes=0\r\nId=%@\r\nName=Basic data partition\r\n"
            + "Name_U=QgBhAHMAaQBjACAAZABhAHQAYQAgAHAAYQByAHQAaQB0AGkAbwBuAAAA\r\nOffsetInSectors=%@\r\n"
            + "RewritePartition=False\r\nTotalSectors=%@\r\nType=ebd0a0a2-b9e5-4433-87c0-68b6b72699c7\r\nUseAllSpace=False\r\n"
        let expected = "[FullFlash]\r\nCreationTime=134414086867756510\r\nDescription=Created by Rufus (https://rufus.ie)\r\n"
            + "Description_U=QwByAGUAYQB0AGUAZAAgAGIAeQAgAFIAdQBmAHUAcwAgACgAaAB0AHQAcABzADoALwAvAHIAdQBmAHUAcwAuAGkAZQApAAAA\r\n"
            + "LastModificationTime=134414086867756510\r\nName=SRCTEST\r\nName_U=UwBSAEMAVABFAFMAVAAAAA==\r\n"
            + "[Store]\r\nMaxPartitionCount=128\r\nMinSectorCount=524288\r\nSectorSize=512\r\nStartingUsableOffset=17408\r\n"
            + "StoreId=63bc5fa9-9d31-4f4e-9956-262970aa35fb\r\nUsableLength=268401152\r\n"
            + String(format: p, "194a293e-5883-4866-8611-d4d259efe4b3", "128", "131072")
            + String(format: p, "0892ee6f-031b-4d5f-ab8d-4e03e33e4176", "131200", "392960")
        // FILETIME through a Double loses the last digits: compare the rest exactly
        let fix = { (s: String) in s.replacingOccurrences(of: #"Time=\d+"#, with: "Time=T", options: .regularExpression) }
        #expect(fix(m) == fix(expected))
        #expect(m.utf8.count == 1043)
        #expect(FFUDisk.manifestValue(m, section: "Store", key: "MinSectorCount") == "524288")
        #expect(FFUDisk.manifestValue(m, section: "FullFlash", key: "Name") == "SRCTEST")
    }

    /// A GPT disk image of `sectors` 512-byte sectors, laid out like `CreatePartition()`
    static func gptDisk(sectors: UInt64) -> (primary: [UInt8], backup: [UInt8]) {
        let plan = RufusPartitionPlanStub.areas(sectors: sectors)
        return plan
    }

    @Test func relocatesBackupGPTLikeDISM() throws {
        // Image of 524288 sectors on a 655360-sector drive: DISM wrote AlternateLBA 655359, LastUsableLBA 655326,
        // the entries at 655327 and the backup header at 655359
        let (primary, _) = FFUFormat.gptDisk(sectors: 524_288)
        let h = Array(primary[512..<1024]), entries = Array(primary[1024..<(1024 + 16384)])
        let w = try #require(FFUDisk.relocateBackupGPT(primaryHeader: h, entries: entries, sectorSize: 512, diskSize: 655_360 * 512))
        #expect(w.map(\.0) == [1, 655_327, 655_359])
        let p = try #require(FFUDisk.parseGPT(header: w[0].1, entries: entries))
        #expect(p.alternateLBA == 655_359 && p.lastUsableLBA == 655_326 && p.firstUsableLBA == 34 && p.entriesLBA == 2)
        let b = try #require(FFUDisk.parseGPT(header: w[2].1, entries: w[1].1))
        #expect(b.currentLBA == 655_359 && b.alternateLBA == 1 && b.entriesLBA == 655_327 && b.lastUsableLBA == 655_326)
        #expect(b.partitions == p.partitions && b.diskGUID == p.diskGUID)
        // Same size: nothing to do
        #expect(FFUDisk.relocateBackupGPT(primaryHeader: h, entries: entries, sectorSize: 512, diskSize: 524_288 * 512) == nil)
        // unless the image left the backup GPT out (a partial last block): then it is rewritten in place
        let f = try #require(FFUDisk.relocateBackupGPT(primaryHeader: h, entries: entries, sectorSize: 512,
                                                       diskSize: 524_288 * 512, force: true))
        #expect(f.map(\.0) == [1, 524_255, 524_287] && f[0].1 == h)
        #expect(f[1].1 == Array(primary[1024..<(1024 + 16384)]))
    }

    @Test func captureBlocksLikeDISM() {
        // DISM's sample: blocks 0-608, 1008-1026 and 2047 (FAT32 whole, NTFS allocated clusters, GPT areas)
        let gpt = FFUFormat.sampleGPT()
        var bm = [UInt8](repeating: 0, count: 392_960 * 512 / 4096 / 8)
        func set(_ from: Int, _ to: Int) { for c in from..<to { bm[c / 8] |= 1 << UInt8(c % 8) } }
        // clusters of the NTFS partition (it starts at 64.0625 MB: block 512 holds its first 64 KB)
        let ntfs = UInt64(131_200 * 512)
        func cl(_ block: UInt64) -> Int { Int((block * 131_072 - ntfs) / 4096) }
        set(0, cl(609)); set(cl(1008) + 1, cl(1027))
        let blocks = FFUDisk.captureBlocks(diskSize: 256 * 1024 * 1024, sectorSize: 512, blockSize: 131_072, gpt: gpt, partitions: [
            FFUDisk.PartitionContent(offset: 128 * 512, size: 131_072 * 512),
            FFUDisk.PartitionContent(offset: ntfs, size: 392_960 * 512, clusterSize: 4096, clusterBitmap: bm)])
        #expect(blocks == Array(0...608) + Array(1008...1026) + [2047])
    }

    // MARK: Headers, descriptors, a whole image

    @Test func storeHeaderBytes() {
        var h = FFU.StoreHeader(blockSize: 131_072)
        h.majorVersion = 1; h.fullFlashMajorVersion = 2; h.platformId = "*"
        h.writeDescriptorCount = 629; h.writeDescriptorLength = 10064; h.finalTableCount = 629
        let b = FFU.bytes(h)
        #expect(b.count == 248 && h.byteSize == 248)
        #expect(Array(b[0..<13]) == [0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0x2A])
        let back = FFU.parseStoreHeaderV1(b)
        #expect(back == h)
        // v2: NumOfStores, StoreIndex, StorePayloadSize, DevicePathLength, DevicePath
        h.majorVersion = 2; h.numOfStores = 2; h.storeIndex = 2; h.storePayloadSize = 0x1_0000_0000; h.devicePath = "UFS"
        let v2 = FFU.bytes(h)
        #expect(v2.count == 248 + 14 + 6 && h.byteSize == v2.count)
        #expect(Array(v2[248...]) == [2, 0, 2, 0, 0, 0, 0, 0, 1, 0, 0, 0, 3, 0, 0x55, 0, 0x46, 0, 0x53, 0])
        // FullFlash 3.0: the compression algorithm after the v1 fields
        h.majorVersion = 1; h.fullFlashMajorVersion = 3; h.compressionAlgorithm = 3
        #expect(Array(FFU.bytes(h)[248...]) == [3, 0, 0, 0])
    }

    @Test func descriptorBytes() {
        let d = [FFU.WriteDescriptor(blockCount: 1, locations: [FFU.DiskLocation(.begin, 1)], compressedSize: 1196),
                 FFU.WriteDescriptor(blockCount: 2, locations: [FFU.DiskLocation(.begin, 7), FFU.DiskLocation(.end, 0)])]
        #expect(FFU.bytes(d, compressed: false) == [1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0,
                                                    2, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0])
        #expect(Array(FFU.bytes(d, compressed: true)[0..<20]) == [1, 0, 0, 0, 1, 0, 0, 0, 0xAC, 0x04, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0])
        let v = [FFU.ValidationEntry(sectorIndex: 3, sectorOffset: 4, data: [9, 8])]
        #expect(FFU.bytes(v) == [3, 0, 0, 0, 4, 0, 0, 0, 2, 0, 0, 0, 9, 8])
    }

    @Test func diskLocations() {
        let bs: UInt32 = 131_072, disk: UInt64 = 2048 * 131_072
        #expect(FFU.diskOffset(FFU.DiskLocation(.begin, 5), block: 2, blockSize: bs, diskSize: disk, cursor: 0) == 7 * 131_072)
        #expect(FFU.diskOffset(FFU.DiskLocation(.sequential, 0), block: 1, blockSize: bs, diskSize: disk, cursor: 4096) == 4096 + 131_072)
        #expect(FFU.diskOffset(FFU.DiskLocation(.begin, 2048), block: 0, blockSize: bs, diskSize: disk, cursor: 0) == nil)
        #expect(FFU.diskOffset(FFU.DiskLocation(method: 9, blockIndex: 0), block: 0, blockSize: bs, diskSize: disk, cursor: 0) == nil)
    }

    /// Builds a small image with FFUBuilder, the way the helper does, and reads it back.
    static func buildImage(compressed: Bool) -> ([UInt8], [[UInt8]], [UInt64]) {
        let blocks: [UInt64] = [0, 1, 5, 2047]
        let data: [[UInt8]] = blocks.map { b in
            b == 1 ? [UInt8](repeating: 0, count: 131_072) : (0..<131_072).map { UInt8(truncatingIfNeeded: Int(b) &* 31 &+ $0 / 7) }
        }
        let manifest = FFUDisk.manifest(gpt: sampleGPT(), sectorSize: 512, diskSize: 256 * 1024 * 1024, name: "T", description: nil, date: Date())
        let b = FFUBuilder(blocks: blocks, manifest: manifest, compressed: compressed)
        var payload = [UInt8](), sizes = [UInt32](), hashes = [UInt8]()
        for d in data {
            hashes += Array(SHA256.hash(data: d))
            if compressed {
                var c = [UInt8](repeating: 0, count: XpressLZ77.maxCompressedSize(d.count))
                let n = d.withUnsafeBytes { s in c.withUnsafeMutableBytes { XpressLZ77.compress(s, into: $0) } }
                payload += c[0..<n]; sizes.append(UInt32(n))
            } else {
                payload += d
            }
        }
        let header = b.headerRegion(compressedSizes: sizes)
        let file = b.securityRegion(hashTable: FFUBuilder.chunkHashes(header) + hashes) + header + payload
        return (file, data, blocks)
    }

    @Test(arguments: [false, true]) func writesAndParsesImage(compressed: Bool) throws {
        let (file, data, blocks) = FFUFormat.buildImage(compressed: compressed)
        let img = try FFU.parse(fileSize: UInt64(file.count)) { off, n in
            guard Int(off) + n <= file.count else { throw FFU.FormatError.corrupt("eof") }
            return Array(file[Int(off)..<(Int(off) + n)])
        }
        #expect(img.security.chunkSizeKB == 128 && img.security.algId == 0x800C && img.security.catalogSize == 306)
        #expect(img.imageHeaderOffset == 131_072 && img.imageHeader.chunkSize == 128)
        #expect(img.hashTable.count == 32 * (2 + blocks.count))
        #expect(FFUCatalog.check(catalog: img.catalog, hashTable: img.hashTable) == .match)
        #expect(FFUDisk.manifestValue(img.manifest, section: "FullFlash", key: "Name") == "T")
        let s = try #require(img.stores.first)
        #expect(img.stores.count == 1)
        #expect(s.header.majorVersion == 1 && s.header.fullFlashMajorVersion == (compressed ? 3 : 2))
        #expect(s.header.platformId == "*" && s.header.blockSize == 131_072)
        #expect(s.header.finalTableIndex == 0 && s.header.finalTableCount == UInt32(blocks.count))
        #expect(s.header.compressionAlgorithm == (compressed ? 3 : 0))
        #expect(s.headerOffset == 262_144 && s.payloadOffset == 393_216 && s.logicalPayloadOffset == 393_216)
        #expect(s.writes.map(\.locations) == blocks.map { [FFU.DiskLocation(.begin, UInt32($0))] })
        // Header chunks hash as stored, blocks as uncompressed data
        for c in 0..<2 {
            let off = Int(img.imageHeaderOffset) + c * 131_072
            #expect(Array(SHA256.hash(data: file[off..<(off + 131_072)]))[...] == img.hash(chunkAt: UInt64(off)))
        }
        var p = Int(s.payloadOffset)
        for (i, w) in s.writes.enumerated() {
            let n = compressed ? Int(w.compressedSize) : 131_072
            var out = [UInt8](repeating: 0, count: 131_072)
            if compressed {
                _ = try file.withUnsafeBytes { f in
                    try out.withUnsafeMutableBytes { try XpressLZ77.decompress(UnsafeRawBufferPointer(rebasing: f[p..<(p + n)]), into: $0) }
                }
            } else {
                out = Array(file[p..<(p + n)])
            }
            #expect(out == data[i])
            #expect(Array(SHA256.hash(data: out))[...] == img.hash(chunkAt: s.logicalPayloadOffset + UInt64(i) * 131_072))
            p += n
        }
        #expect(p == file.count)
    }

    @Test func rejectsDamagedImages() {
        let (file, _, _) = FFUFormat.buildImage(compressed: false)
        func parse(_ f: [UInt8]) throws -> FFU.Image {
            try FFU.parse(fileSize: UInt64(f.count)) { off, n in
                guard Int(off) + n <= f.count else { throw FFU.FormatError.corrupt("eof") }
                return Array(f[Int(off)..<(Int(off) + n)])
            }
        }
        var f = file; f[4] = 0x41
        #expect(throws: FFU.FormatError.notFFU) { try parse(f) }
        f = file; f[131_072 + 4] = 0x41                          // image header signature
        #expect(throws: FFU.FormatError.corrupt("image header signature")) { try parse(f) }
        f = Array(file.prefix(file.count - 1))                   // truncated block data
        #expect(throws: FFU.FormatError.corrupt("truncated block data")) { try parse(f) }
        f = file; f[262_144 + 248 + 8] = 7                       // unknown DISK_ACCESS_METHOD
        #expect(throws: FFU.FormatError.unsupported("disk access method 7")) { try parse(f) }
    }

    /// A compressed image whose one write descriptor has no location and 32768 blocks of 64 MB (2 TB), with a hash
    /// table that covers them: the helper sized its buffer for the whole descriptor. Sparse: only headers are stored.
    static func craftedCompressed(locations: [FFU.DiskLocation], blockCount: UInt32, compressedSize: UInt32) throws -> FFU.Image {
        let chunkKB: UInt32 = 65536, chunk = 64 << 20, nh = 32800
        var w = ByteWriter()
        w.u32(32); w.raw(FFU.securitySignature); w.u32(chunkKB); w.u32(FFU.calgSHA256); w.u32(0); w.u32(UInt32(nh * 32))
        var ih = ByteWriter()
        ih.u32(24); ih.raw(FFU.imageSignature); ih.u32(0); ih.u32(chunkKB)
        var sh = FFU.StoreHeader(blockSize: 64 << 20)
        sh.majorVersion = 1; sh.fullFlashMajorVersion = 3; sh.compressionAlgorithm = FFU.compressionXpress
        sh.writeDescriptorCount = 1; sh.writeDescriptorLength = UInt32(12 + 8 * locations.count)
        let desc = FFU.bytes([FFU.WriteDescriptor(blockCount: blockCount, locations: locations, compressedSize: compressedSize)],
                             compressed: true)
        let parts: [(UInt64, [UInt8])] = [(0, w.b), (UInt64(chunk), ih.b), (UInt64(2 * chunk), FFU.bytes(sh) + desc)]
        return try FFU.parse(fileSize: UInt64(3 * chunk) + UInt64(compressedSize)) { off, n in
            var out = [UInt8](repeating: 0, count: n)
            for (o, b) in parts where o < off + UInt64(n) && o + UInt64(b.count) > off {
                for (i, x) in b.enumerated() where o + UInt64(i) >= off && o + UInt64(i) < off + UInt64(n) {
                    out[Int(o + UInt64(i) - off)] = x
                }
            }
            return out
        }
    }

    @Test func rejectsUnboundedCompressedDescriptors() throws {
        let loc = [FFU.DiskLocation(.begin, 0)]
        #expect(throws: FFU.FormatError.corrupt("write descriptor without a location")) {
            try FFUFormat.craftedCompressed(locations: [], blockCount: 32768, compressedSize: 16)
        }
        #expect(throws: FFU.FormatError.corrupt("compressed write descriptor size")) {
            try FFUFormat.craftedCompressed(locations: loc, blockCount: 32768, compressedSize: 16)
        }
        #expect(throws: FFU.FormatError.corrupt("compressed write descriptor size")) {
            try FFUFormat.craftedCompressed(locations: loc, blockCount: 2, compressedSize: 16)
        }
        // One 64 MB block whose compressed size exceeds what XPRESS can produce for it
        #expect(throws: FFU.FormatError.corrupt("compressed write descriptor size")) {
            try FFUFormat.craftedCompressed(locations: loc, blockCount: 1,
                                            compressedSize: UInt32(XpressLZ77.maxCompressedSize(64 << 20) + 1))
        }
        let img = try FFUFormat.craftedCompressed(locations: loc, blockCount: 1, compressedSize: 16)
        #expect(img.stores[0].payloadSize == 64 << 20)
    }
}

/// A GPT layout from CreatePartition()'s writer, for the GPT tests.
enum RufusPartitionPlanStub {
    static func areas(sectors: UInt64) -> (primary: [UInt8], backup: [UInt8]) {
        let plan = try! RufusPartitionPlan.compute(style: .gpt, fileSystem: .fat32, bootable: false, extra: [],
                                                   diskSize: sectors * 512, sectorSize: 512, clusterSize: 0,
                                                   oldBIOSFixes: false, writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        let a = plan.gptAreas(diskGUID: UUID(), partGUIDs: plan.partitions.map { _ in UUID() })
        return ([UInt8](a.primary), [UInt8](a.backup))
    }
}
