import Foundation
import CryptoKit

/// The FFU catalog: a PKCS #7 SignedData holding a certificate trust list (szOID_CTL) with one catalog member,
/// the hash table, identified by its SHA-1 and SHA-256. `dism /Capture-Ffu` writes it unsigned (no certificates,
/// no signer infos), and `dism /Apply-Ffu` accepts that; `build()` writes the same structure.
public enum FFUCatalog {
    public enum Check: Equatable { case match, mismatch, noHash }

    // MARK: DER

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var b = [tag]
        let n = content.count
        if n < 0x80 { b.append(UInt8(n)) }
        else if n < 0x100 { b += [0x81, UInt8(n)] }
        else { b += [0x82, UInt8(n >> 8), UInt8(n & 0xFF)] }
        return b + content
    }
    static func seq(_ items: [UInt8]...) -> [UInt8] { tlv(0x30, items.flatMap { $0 }) }
    static func set(_ items: [UInt8]...) -> [UInt8] { tlv(0x31, items.flatMap { $0 }) }
    static func octets(_ b: [UInt8]) -> [UInt8] { tlv(0x04, b) }
    static let null: [UInt8] = [0x05, 0x00]
    static func oid(_ s: String) -> [UInt8] {
        let p = s.split(separator: ".").map { UInt64($0)! }
        var b = [UInt8(p[0] * 40 + p[1])]
        for v in p.dropFirst(2) {
            var chunk = [UInt8(v & 0x7F)]
            var x = v >> 7
            while x > 0 { chunk.insert(UInt8(x & 0x7F) | 0x80, at: 0); x >>= 7 }
            b += chunk
        }
        return tlv(0x06, b)
    }
    static func utcTime(_ d: Date) -> [UInt8] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Array(f.string(from: d).utf8))
    }

    static let oidSignedData = "1.2.840.113549.1.7.2"
    static let oidCTL = "1.3.6.1.4.1.311.10.1"
    static let oidCatalogList = "1.3.6.1.4.1.311.12.1.1"
    static let oidCatalogListMember2 = "1.3.6.1.4.1.311.12.1.3"
    static let oidMemberInfo2 = "1.3.6.1.4.1.311.12.2.3"
    static let oidIndirectData = "1.3.6.1.4.1.311.2.1.4"
    static let oidSpcPEImageData = "1.3.6.1.4.1.311.2.1.25"
    static let oidSHA256 = "2.16.840.1.101.3.4.2.1"

    /// The catalog `dism /Capture-Ffu` writes for a hash table (306 bytes).
    public static func build(hashTable: [UInt8], identifier: [UInt8] = PartitionTable.guidBytes(UUID()), date: Date = Date()) -> [UInt8] {
        build(sha1: Array(Insecure.SHA1.hash(data: hashTable)), sha256: Array(SHA256.hash(data: hashTable)),
              identifier: identifier, date: date)
    }

    static func build(sha1: [UInt8], sha256: [UInt8], identifier: [UInt8], date: Date) -> [UInt8] {
        let memberInfo = seq(oid(oidMemberInfo2), set([0x82, 0x00]))   // CAT_MEMBERINFO2 { [2] {} }
        let indirect = seq(oid(oidIndirectData),
                           set(seq(seq(oid(oidSpcPEImageData), tlv(0xA2, [0x80, 0x00])),
                                   seq(seq(oid(oidSHA256), null), octets(sha256)))))
        let ctl = seq(seq(oid(oidCatalogList)),
                      octets(identifier),
                      utcTime(date),
                      seq(oid(oidCatalogListMember2), null),
                      seq(seq(octets(sha1), set(memberInfo)),
                          seq(octets(sha256), set(memberInfo, indirect))))
        let signedData = seq([0x02, 0x01, 0x01],                       // version 1
                             set(),                                    // no digest algorithms
                             seq(oid(oidCTL), tlv(0xA0, ctl)),
                             set())                                    // no signer infos
        return seq(oid(oidSignedData), tlv(0xA0, signedData))
    }

    // MARK: Reading

    struct Node { let tag: UInt8; let content: ArraySlice<UInt8> }

    static func children(_ b: ArraySlice<UInt8>) -> [Node]? {
        var out: [Node] = []
        var i = b.startIndex
        while i < b.endIndex {
            guard i + 1 < b.endIndex else { return nil }
            let tag = b[i]
            var len = Int(b[i + 1]); i += 2
            if len & 0x80 != 0 {
                let k = len & 0x7F
                guard k >= 1, k <= 4, i + k <= b.endIndex else { return nil }
                len = 0
                for j in 0..<k { len = len << 8 | Int(b[i + j]) }
                i += k
            }
            guard i + len <= b.endIndex else { return nil }
            out.append(Node(tag: tag, content: b[i..<(i + len)]))
            i += len
        }
        return out
    }

    /// The subject identifiers of the catalog's trust list, or nil when it is not a CTL catalog.
    static func subjects(_ catalog: [UInt8]) -> [[UInt8]]? {
        guard let top = children(catalog[...]), top.count == 1, top[0].tag == 0x30,
              let ci = children(top[0].content), ci.count == 2, ci[1].tag == 0xA0,
              let sdw = children(ci[1].content), sdw.count == 1, sdw[0].tag == 0x30,
              let sd = children(sdw[0].content), sd.count >= 3, sd[2].tag == 0x30,
              let eci = children(sd[2].content), eci.count == 2, eci[1].tag == 0xA0,
              let ctlw = children(eci[1].content), ctlw.count == 1, ctlw[0].tag == 0x30,
              let ctl = children(ctlw[0].content) else { return nil }
        // CTL ::= SEQUENCE { [version,] subjectUsage, [listIdentifier,] [sequenceNumber,] thisUpdate, [nextUpdate,]
        //                    subjectAlgorithm, trustedSubjects, ... }: the subjects are the first SEQUENCE OF SEQUENCE
        //                    that follows the time
        guard let t = ctl.firstIndex(where: { $0.tag == 0x17 || $0.tag == 0x18 }) else { return nil }
        for n in ctl[(t + 1)...] where n.tag == 0x30 {
            guard let list = children(n.content), !list.isEmpty, list.allSatisfy({ $0.tag == 0x30 }) else { continue }
            let octets: [Node] = list.compactMap { children($0.content)?.first }.filter { $0.tag == 0x04 }
            let ids: [[UInt8]] = octets.map { Array($0.content) }
            if ids.count == list.count, ids.allSatisfy({ $0.count == 20 || $0.count == 32 }) { return ids }
        }
        return nil
    }

    /// Does the catalog hold the hash of this hash table?
    public static func check(catalog: [UInt8], hashTable: [UInt8]) -> Check {
        guard let ids = subjects(catalog), !ids.isEmpty else { return .noHash }
        let sha1 = Array(Insecure.SHA1.hash(data: hashTable)), sha256 = Array(SHA256.hash(data: hashTable))
        return ids.contains(sha256) || ids.contains(sha1) ? .match : .mismatch
    }
}
