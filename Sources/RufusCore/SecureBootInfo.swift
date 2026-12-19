import Foundation
import CryptoKit

// Port of rufus.c GetBootladerInfo() and of the hash.c/parser.c/pki.c pieces it uses:
// IsSignedBySecureBootAuthority(), IsBootloaderRevoked() (DBX, SSP, SBAT, SVN, cert DBX), PE256Buffer(),
// efi_image_parse(), GetPeSignatureData(), GetPeSection(), RvaToPhysical(), FindResourceRva(),
// GetSbatEntries(), GetThumbprintEntries() and GetIssuerCertificateInfo().
//
// GetIssuerCertificateInfo() uses CryptoAPI's chain engine on Windows; here the PKCS#7 SignedData is parsed
// directly and the issuer is looked up among the certificates embedded in the signature (Windows may also
// find it in the system stores; UEFI bootloader signatures embed their issuing CA).

public enum SecureBootInfo {
    static let maxPESize = 256 << 20
    static let revocationType = ["UEFI DBX", "Windows SSP", "Linux SBAT", "Windows SVN", "Cert DBX"]
    /// CA_2023_SIGNED (rufus.h:368): the bit IsBootloaderRevoked() adds to its result, and GetBootladerInfo() to
    /// has_secureboot_bootloader, for a bootloader signed with one of the "CA 2023" certificates
    public static let ca2023Signed = 0x100

    /// db.h db_sb_active_txt: SHA-1 thumbprints of the Secure Boot signing authorities
    static let dbSBActive = "580a6f4cc4e4b669b9ebdc1b2b3e087b80d0678d\n" +  // Microsoft Windows Production PCA 2011
        "46def63b5ce61cf8ba0de2e6639c1019d0ed14f3\n" +                     // Microsoft Corporation UEFI CA 2011
        "45a0fa32604773c82433c3b7d59e7466b3ac0c67\n" +                     // Windows UEFI CA 2023
        "b5eeb4a6706048073f0ed296e7f580a790b59eaa"                         // Microsoft UEFI CA 2023
    /// db.h db_sb_revoked_txt: SHA-1 thumbprints of the certificates DBX is revoking ('Microsoft Windows Production
    /// PCA 2011' for now)
    static let dbSBRevoked = "580a6f4cc4e4b669b9ebdc1b2b3e087b80d0678d"
    /// db.h db_sbat_level_txt
    static let dbSbatLevel = "sbat,1,2025051000\nshim,4\ngrub,5\ngrub.proxmox,2\nBOOTMGRSECURITYVERSIONNUMBER,0xB0000"

    // MARK: Remote lists (stdlg.c CheckForFidoThread(), rufus.c globals)

    /// RUFUS_URL: CheckForFidoThread() fetches `sbat_level.txt`, `sb_active.txt` and `sb_revoked.txt` from there
    /// (unsigned, kept in memory for the session), so that a new revocation needs no new release.
    public static let remoteListsURL = "https://rufus.ie"
    public static let remoteListFiles = ["sbat_level.txt", "sb_active.txt", "sb_revoked.txt"]
    /// A list is used when its download is not empty and under 1 KB
    public static let remoteListMaxSize = 1024 - 1

    private static let remoteLock = NSLock()
    /// sbat_entries: nil uses the embedded list (also when the remote one has no entry, GetSbatEntries() = NULL)
    nonisolated(unsafe) private static var sbatRemote: [SbatEntry]?
    /// sb_active_certs, sb_revoked_certs: nil uses the embedded list, also when the remote one has no entry
    /// (GetThumbprintEntries() = NULL, parser.c:1727-1730)
    nonisolated(unsafe) private static var activeRemote: [[UInt8]]?
    nonisolated(unsafe) private static var revokedRemote: [[UInt8]]?

    /// safe_free(sbat_entries) at the start of CheckForFidoThread() (the certificate lists are kept)
    public static func clearRemoteSbat() { remoteLock.withLock { sbatRemote = nil } }

    /// GetSbatEntries(sbat_level_txt) of a remote sbat_level.txt: the number of entries, 0 when none (the embedded
    /// list stays in use)
    @discardableResult
    public static func setRemoteSbatLevel(_ d: Data) -> Int {
        let e = sbatEntries(cString(d))
        remoteLock.withLock { sbatRemote = e.isEmpty ? nil : e }
        return e.count
    }

    /// GetThumbprintEntries() of a remote sb_active.txt / sb_revoked.txt: the number of entries
    @discardableResult
    public static func setRemoteThumbprints(_ d: Data, revoked: Bool) -> Int {
        let t = thumbprints(cString(d))
        guard !t.isEmpty else { return 0 }
        remoteLock.withLock { if revoked { revokedRemote = t } else { activeRemote = t } }
        return t.count
    }

    /// The text of a downloaded buffer, up to its first NUL as Rufus' C string
    static func cString(_ d: Data) -> String { String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) }

    /// sbat_entries, or the embedded db_sbat_level_txt when there is no remote list
    static var sbatLevel: [SbatEntry] { remoteLock.withLock { sbatRemote } ?? sbatEntries(dbSbatLevel) }
    /// sb_active_certs, or the embedded db_sb_active_txt
    static var activeCerts: [[UInt8]] { remoteLock.withLock { activeRemote } ?? thumbprints(dbSBActive) }
    /// sb_revoked_certs, or the embedded db_sb_revoked_txt. Only IsRevokedByCert() reads it, in expert mode.
    static var revokedCerts: [[UInt8]] { remoteLock.withLock { revokedRemote } ?? thumbprints(dbSBRevoked) }

    /// `expertMode`: expert_mode (Ctrl-Alt-E), `usbDebug`: usb_debug (Alt-.), for uuprintf()
    static func getBootloaderInfo(_ image: String, _ r: inout ImgReport, mask: UInt8, size: SizeUnits,
                                  expertMode: Bool = false, usbDebug: Bool = false, log: (String) -> Void) {
        guard r.isEFIBootable else { return }
        log("UEFI bootloaders analysis:")
        for e in r.efiBootEntry {
            guard let buf = ISOImage.readFile(image: image, path: e.path, mask: mask), !buf.isEmpty else {
                log("  Warning: Failed to extract '\(e.path)' to check for UEFI Secure Boot info")
                continue
            }
            if buf.count > maxPESize {   // rufus.c:1278-1282, SizeToHumanReadable(len, FALSE, FALSE)
                log("  Warning: Ignoring '\(e.path)' (\(size.format(UInt64(buf.count)))) for UEFI Secure Boot info")
                continue
            }
            let b = [UInt8](buf)
            let signed = isSignedBySecureBootAuthority(b)
            if signed { r.hasSecurebootBootloader |= 1 }
            log("  • \(e.path)\(signed ? "*" : "")")
            var rv = isBootloaderRevoked(b, expertMode: expertMode, usbDebug: usbDebug, log: log)
            // The call above also tells us if the bootloader uses any of the CA 2023
            if rv >= 0 && rv & ca2023Signed != 0 {
                r.hasSecurebootBootloader |= UInt16(ca2023Signed)
                rv &= 0xff
            }
            if rv > 0 {
                log("  WARNING: '\(e.path)' has been revoked by \(revocationType[rv - 1])")
                r.hasSecurebootBootloader |= UInt16(1 << rv)
            }
        }
    }

    // MARK: hash.c

    /// IsRevokedByCert() (hash.c:2343-2367): the issuer is a certificate DBX revokes. Expert mode only, until the
    /// PCA 2011 revocation is enforced.
    static func isRevokedByCert(_ info: CertInfo, expertMode: Bool, usbDebug: Bool, log: (String) -> Void) -> Bool {
        guard expertMode else { return false }
        guard revokedCerts.contains(info.thumbprint) else { return false }
        if usbDebug { log("  Found '\(info.name)' revoked certificate") }
        return true
    }

    public static func isSignedBySecureBootAuthority(_ buf: [UInt8]) -> Bool {
        guard buf.count >= 0x100 else { return false }
        let cert = PE(buf)?.signatureData()
        guard let info = issuerCertificateInfo(cert), info.index == 2 else { return false }
        return activeCerts.contains(info.thumbprint)
    }

    /// Returns 0 (not revoked) or 1…5 (revocation_type), with `ca2023Signed` added for a "CA 2023" signer; < 0 on error
    public static func isBootloaderRevoked(_ buf: [UInt8], expertMode: Bool = false, usbDebug: Bool = false,
                                           log: (String) -> Void) -> Int {
        guard buf.count >= 0x100, buf[0] == 0x4D, buf[1] == 0x5A else { return -2 }
        let lfanew = Int(Int32(bitPattern: le32(buf, 0x3C)))
        guard lfanew >= 0, lfanew <= maxPESize, lfanew + 264 <= buf.count, le32(buf, lfanew) == 0x4550 else { return -2 }
        let pe = PE(buf)
        let info = issuerCertificateInfo(pe?.signatureData())
        var revoked = 0
        guard let info else {
            log("  (Unsigned Bootloader)")
            return 0
        }
        log("  Signed by '\(info.name)'")
        guard let hash = pe256(buf) else { return -1 }
        if isRevokedByDbx(hash, buf, log: log) { revoked = 1 }
        // Windows SSP: Rufus 4.16 never loads pe256ssp (always empty) => never revoked by SSP
        if revoked == 0, let pe, isRevokedBySbat(pe, usbDebug: usbDebug, log: log) { revoked = 3 }
        if revoked == 0, let pe, isRevokedBySvn(pe, usbDebug: usbDebug, log: log) { revoked = 4 }
        if revoked == 0 && isRevokedByCert(info, expertMode: expertMode, usbDebug: usbDebug, log: log) { revoked = 5 }
        if revoked == 0 {
            switch info.name {
            case "Microsoft Windows Production PCA 2011":
                log("  Note: This bootloader may fail Secure Boot validation on systems that")
                log("  have been updated to use the 'Windows UEFI CA 2023' certificate.")
            case "Windows UEFI CA 2023":
                log("  Note: This bootloader will fail Secure Boot validation on systems that")
                log("  have not been updated to use the latest Secure Boot certificates")
            // "Not sure whether OROM gets enabled with 3-rd party..." (hash.c:2461)
            case "Microsoft Corporation UEFI CA 2011", "Microsoft UEFI CA 2023", "Microsoft Option ROM UEFI CA 2023":
                log("  Note: This bootloader may fail Secure Boot validation on *some* systems,")
                log("  unless you enable \"Microsoft 3rd-party UEFI CA\" in your 'BIOS'.")
            default: break
            }
        }
        // Look for a trailing "CA 2023" in the cert name to indicate use of the newer CA 2023 creds
        if isCA2023Name(info.name) { revoked |= ca2023Signed }
        return revoked
    }

    /// hash.c:2468-2470: `p = strstr(info.name, "CA 2023"); p != NULL && p[7] == '\0'`, the first "CA 2023" of the
    /// name must end it
    static func isCA2023Name(_ name: String) -> Bool {
        let n = Array(name.utf8), needle = Array("CA 2023".utf8)
        guard n.count >= needle.count else { return false }
        let first = (0...(n.count - needle.count)).first { Array(n[$0..<($0 + needle.count)]) == needle }
        return first.map { $0 + needle.count == n.count } ?? false
    }

    /// PE256Buffer(): Authenticode-style SHA-256 of a PE image
    public static func pe256(_ buf: [UInt8]) -> [UInt8]? {
        guard buf.count >= 1024, buf.count <= 64 << 20, let regs = efiImageParse(buf) else { return nil }
        // A region that is not inside the image fails the hash (hash.c:1852-1853)
        guard regs.allSatisfy({ $0.0 >= 0 && $0.1 <= buf.count }) else { return nil }
        var h = SHA256()
        buf.withUnsafeBytes { p in
            for (s, e) in regs { h.update(bufferPointer: UnsafeRawBufferPointer(rebasing: p[s..<e])) }
        }
        return Array(h.finalize())
    }

    /// efi_image_parse() + efi_image_region_add(): sorted, non-overlapping byte ranges to hash. Like Rufus', they
    /// can lie outside the image; PE256Buffer() checks them.
    static func efiImageParse(_ efi: [UInt8]) -> [(Int, Int)]? {
        let len = efi.count
        guard len >= 0x80 else { return nil }
        let lfanew = Int(Int32(bitPattern: le32(efi, 0x3C)))
        guard lfanew <= len - 0x40, lfanew >= 0 else { return nil }
        let nt = lfanew, opt = nt + 24
        let nsec = Int(le16(efi, nt + 6)), optSize = Int(le16(efi, nt + 20))
        var regs: [(Int, Int)] = []
        func add(_ s: Int, _ e: Int) {
            guard e >= s else { return }
            var idx = regs.count
            for (i, r) in regs.enumerated() {
                if s >= r.1 { continue }
                if e <= r.0 { idx = i; break }
                return      // new region already part of another
            }
            regs.insert((s, e), at: idx)
        }
        let magic = le16(efi, opt)
        var authsz = 0, bytesHashed = 0, align = 0
        let ctidx = 4
        let ddOff: Int, nRvaOff: Int
        switch magic {
        case 0x20B: ddOff = opt + 112; nRvaOff = opt + 108
        case 0x10B: ddOff = opt + 96; nRvaOff = opt + 92
        default: return nil
        }
        guard ddOff + 8 * (ctidx + 1) <= len else { return nil }
        let sizeOfHeaders = Int(le32(efi, opt + 60))
        add(0, opt + 64)                                   // up to CheckSum
        if Int(le32(efi, nRvaOff)) <= ctidx {
            add(opt + 68, sizeOfHeaders)                   // from Subsystem
        } else {
            add(opt + 68, ddOff + 8 * ctidx)
            add(ddOff + 8 * (ctidx + 1), sizeOfHeaders)
            authsz = Int(le32(efi, ddOff + 8 * ctidx + 4))
        }
        bytesHashed = sizeOfHeaders
        align = Int(le32(efi, opt + 36))
        let secBase = opt + optSize
        guard secBase + 40 * nsec <= len else { return nil }
        let sorted = (0..<nsec).map { secBase + 40 * $0 }.sorted { le32(efi, $0 + 12) < le32(efi, $1 + 12) }
        for s in sorted {
            let raw = Int(le32(efi, s + 16))
            if raw == 0 { continue }
            // uint32_t arithmetic, as in Rufus: a crafted size wraps around
            let a = UInt32(truncatingIfNeeded: align)
            let size = Int((UInt32(truncatingIfNeeded: raw) &+ a &- 1) & ~(a &- 1))
            let p = Int(le32(efi, s + 20))
            add(p, p + size)
            bytesHashed += size
        }
        if bytesHashed + authsz < len { add(bytesHashed, len - authsz) }
        return regs
    }

    /// UseLocalDbx() and the path of the downloaded dbx_<arch>.bin (net.c CheckForDBXUpdates), for an arch index of
    /// efi_archname[]. Set by the GUI, which owns the settings and the download directory; nil means none.
    nonisolated(unsafe) public static var localDbx: ((Int) -> String?)?

    static func isRevokedByDbx(_ hash: [UInt8], _ buf: [UInt8], log: (String) -> Void = { _ in }) -> Bool {
        let arch = Int(RufusImageScan.peArch(Data(buf)))
        let names = [1: "ia32", 2: "x64", 3: "arm", 4: "aarch64", 5: "ia64", 6: "riscv64", 7: "loongarch64"]
        guard let n = names[arch] else { return false }
        // Check if a more recent local DBX should be preferred over embedded
        var d: Data?
        if let p = localDbx?(arch) { d = FileManager.default.contents(atPath: p) }
        if d?.isEmpty ?? true { d = FileManager.default.contents(atPath: Paths.resource("dbx/dbx_\(n).efiauth2").path) }
        guard let d else { return false }
        return dbxContains(hash, [UInt8](d), name: "dbx_\(n).bin", log: log)
    }

    /// The EFI_VARIABLE_AUTHENTICATION_2 + EFI_SIGNATURE_LIST walk of IsRevokedByDbx()
    static func dbxContains(_ hash: [UInt8], _ dbx: [UInt8], name: String = "", log: (String) -> Void = { _ in }) -> Bool {
        let sha256Guid: [UInt8] = [0x26, 0x16, 0xc4, 0xc1, 0x4c, 0x50, 0x92, 0x40, 0xac, 0xa9, 0x41, 0xf9, 0x36, 0x93, 0x43, 0x28]
        guard dbx.count > 16 + 24 + 1 else { return false }
        var fluff = Int(le32(dbx, 16)) + 16
        guard dbx.count > fluff + 28 else { return false }
        let list = fluff
        fluff += 28
        guard Array(dbx[list..<(list + 16)]) == sha256Guid else {
            log("  Warning: \(name) is not using SHA-256 hashes - Cannot check for UEFI revocation!")
            return false
        }
        let listSize = Int(le32(dbx, list + 16)), hdrSize = Int(le32(dbx, list + 20)), sigSize = Int(le32(dbx, list + 24))
        guard sigSize > 0 else { return false }
        fluff += hdrSize
        let n = (listSize - hdrSize - 28) / sigSize
        fluff += 16
        for i in 0..<max(0, n) {
            let o = fluff + i * sigSize
            guard o + 32 <= dbx.count else { break }
            if Array(dbx[o..<(o + 32)]) == hash { return true }
        }
        return false
    }

    struct SbatEntry { var product: String; var version: UInt32 }

    /// parser.c GetSbatEntries()
    static func sbatEntries(_ txt: String) -> [SbatEntry] {
        var out: [SbatEntry] = []
        for raw in txt.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("#") { continue }
            let f = raw.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 2 else { break }
            let v = String(f[1])
            let ver = strtoul32(v, v.hasPrefix("0x") ? 16 : 10)
            if ver != 0 { out.append(SbatEntry(product: String(f[0]), version: ver)) }
        }
        return out
    }

    /// strtoul() of Windows, whose unsigned long has 32 bits: saturates at 0xFFFFFFFF, and negates within 32 bits
    static func strtoul32(_ s: String, _ base: Int32) -> UInt32 {
        let u = strtoul(s, nil, base)
        let negative = s.drop { " \t\n\u{0B}\u{0C}\r".contains($0) }.hasPrefix("-")
        let magnitude = negative ? 0 &- u : u
        if magnitude > UInt(UInt32.max) { return UInt32.max }
        return negative ? 0 &- UInt32(magnitude) : UInt32(magnitude)
    }

    /// hash.c IsRevokedBySbat(): the same walk over the bytes of the section, which is a C string for Rufus
    static func isRevokedBySbat(_ pe: PE, usbDebug: Bool = false, log: (String) -> Void) -> Bool {
        let entries = sbatLevel
        guard let sec = pe.section(".sbat") else { return false }
        // MacRufus deviation: the text ends with the section, where Rufus reads on to the next NUL of the file
        let sbat = Array(pe.buf[sec.0..<(sec.0 + sec.1)]) + [0]
        func text(_ from: Int, _ to: Int) -> String { String(decoding: sbat[from..<to], as: UTF8.self) }
        var i = 0
        while sbat[i] != 0 {
            while sbat[i] == 0x0A { i += 1 }
            if sbat[i] == 0 { break }
            let productStart = i
            while sbat[i] != 0x2C && sbat[i] != 0 && sbat[i] != 0x0A { i += 1 }
            if sbat[i] == 0 || sbat[i] == 0x0A { break }
            let product = text(productStart, i)
            i += 1
            let versionStart = i
            while sbat[i] != 0x2C && sbat[i] != 0 && sbat[i] != 0x0A { i += 1 }
            if sbat[i] == 0 { break }
            // entry.version is a uint32_t that atoi() fills
            let version = UInt32(bitPattern: atoi(text(versionStart, i)))
            if usbDebug { log("  SBAT: \(product),\(Int32(bitPattern: version))") }
            i += 1
            while sbat[i] != 0 && sbat[i] != 0x0A { i += 1 }
            if version == 0 { continue }
            for e in entries where e.product == product && version < e.version {
                log("  SBAT version for '\(product)' (\(Int32(bitPattern: version))) is lower than the current minimum SBAT version (\(Int32(bitPattern: e.version)))!")
                return true
            }
        }
        return false
    }

    static func isRevokedBySvn(_ pe: PE, usbDebug: Bool = false, log: (String) -> Void) -> Bool {
        for e in sbatLevel where !e.product.isEmpty && e.product.allSatisfy({ $0.isASCII && $0.isUppercase }) {
            guard let rsrcVA = pe.dataDirectory(2)?.0, let root = pe.rvaToPhysical(rsrcVA) else { continue }
            var found = false
            guard let (rva, len) = pe.findResourceRva(Array(e.product.utf16), root: root, dir: root, found: &found), rva != 0 else { continue }
            if len == 4 {
                if let p = pe.rvaToPhysical(rva), p + 4 <= pe.buf.count {
                    let svn = le32(pe.buf, p)
                    if usbDebug { log("  SVN version: \(svn >> 16).\(svn & 0xffff)") }
                    if svn < e.version {
                        log("  SVN version \(svn >> 16).\(svn & 0xffff) is lower than required minimum SVN version \(e.version >> 16).\(e.version & 0xffff)!")
                        return true
                    }
                }
            } else {
                log("  Warning: Unexpected Secure Version Number size")
            }
        }
        return false
    }

    /// parser.c GetThumbprintEntries()
    static func thumbprints(_ txt: String) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for line in txt.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n") {
            var bytes = [UInt8](repeating: 0, count: 20)
            var j = 0
            for c in line {
                guard let v = c.hexDigitValue, c.isASCII, j < 40 else { break }
                bytes[j / 2] = (bytes[j / 2] << 4) | UInt8(v)
                j += 1
            }
            if j == 40 { out.append(bytes) }
        }
        return out
    }

    // MARK: pki.c GetIssuerCertificateInfo()

    public struct CertInfo { public var name: String; public var thumbprint: [UInt8]; public var index: Int }

    /// Returns nil when unsigned/unparsable (0 in Rufus), index 1 = signer only, 2 = issuer found
    static func issuerCertificateInfo(_ winCert: ArraySlice<UInt8>?) -> CertInfo? {
        guard let wc = winCert, wc.count > 8 else { return nil }
        let blob = Array(wc.dropFirst(8))
        guard let ci = DER.parse(blob, 0), ci.tag == 0x30, let ciKids = DER.children(blob, ci), ciKids.count >= 2,
              ciKids[1].tag == 0xA0, let sdWrap = DER.children(blob, ciKids[1])?.first, sdWrap.tag == 0x30,
              let sd = DER.children(blob, sdWrap) else { return nil }
        let certs = sd.first(where: { $0.tag == 0xA0 }).map { DER.children(blob, $0) ?? [] } ?? []
        guard let signerInfos = sd.last, signerInfos.tag == 0x31, let si = DER.children(blob, signerInfos)?.first,
              let siKids = DER.children(blob, si), siKids.count >= 2, let ias = DER.children(blob, siKids[1]), ias.count >= 2 else { return nil }
        let wantIssuer = DER.bytes(blob, ias[0]), wantSerial = DER.bytes(blob, ias[1])
        func tbs(_ c: DER.Node) -> (serial: [UInt8], issuer: [UInt8], subject: [UInt8], subjectNode: DER.Node)? {
            guard let k = DER.children(blob, c)?.first, var t = DER.children(blob, k) else { return nil }
            if t.first?.tag == 0xA0 { t.removeFirst() }
            guard t.count >= 5 else { return nil }
            return (DER.bytes(blob, t[0]), DER.bytes(blob, t[2]), DER.bytes(blob, t[4]), t[4])
        }
        guard let signer = certs.first(where: { c in tbs(c).map { $0.issuer == wantIssuer && $0.serial == wantSerial } ?? false }),
              let st = tbs(signer) else { return nil }
        var chosen = signer, index = 1
        if let issuer = certs.first(where: { c in tbs(c).map { $0.subject == st.issuer } ?? false }), tbs(issuer)?.subject != st.subject {
            chosen = issuer
            index = 2
        }
        guard let ct = tbs(chosen), let name = DER.commonName(blob, ct.subjectNode), !name.isEmpty else { return nil }
        let der = DER.bytes(blob, chosen)
        return CertInfo(name: name, thumbprint: Array(Insecure.SHA1.hash(data: der)), index: index)
    }

    // MARK: PE helpers (parser.c)

    struct PE {
        let buf: [UInt8]
        let nt: Int, headerSize: Int, nsec: Int, is32: Bool
        init?(_ b: [UInt8]) {
            guard b.count < SecureBootInfo.maxPESize, b.count >= 64, b[0] == 0x4D, b[1] == 0x5A else { return nil }
            let lfanew = Int(Int32(bitPattern: le32(b, 0x3C)))
            guard lfanew >= 0, lfanew + 248 <= b.count, le32(b, lfanew) == 0x4550 else { return nil }
            let machine = le16(b, lfanew + 4)
            is32 = machine == 0x014C || machine == 0x01C0
            headerSize = is32 ? 248 : 264
            nsec = Int(le16(b, lfanew + 6))
            guard lfanew + headerSize + nsec * 40 <= b.count else { return nil }
            buf = b
            nt = lfanew
        }
        func dataDirectory(_ i: Int) -> (UInt32, UInt32)? {
            let o = nt + 24 + (is32 ? 96 : 112) + 8 * i
            guard o + 8 <= buf.count else { return nil }
            return (le32(buf, o), le32(buf, o + 4))
        }
        /// GetPeSignatureData(): the WIN_CERTIFICATE (header included)
        func signatureData() -> ArraySlice<UInt8>? {
            guard let (va, size) = dataDirectory(4) else { return nil }
            let max = UInt32(SecureBootInfo.maxPESize)
            guard va != 0, va < max, size != 0, size < max, Int(va) + Int(size) <= buf.count, size >= 8 else { return nil }
            let len = le32(buf, Int(va)), type = le16(buf, Int(va) + 6)
            guard len > 8, len <= size, type == 2 else { return nil }
            return buf[Int(va)..<(Int(va) + Int(len))]
        }
        func section(_ name: String) -> (Int, Int)? {
            var n = Array(name.utf8.prefix(8)); n += [UInt8](repeating: 0, count: 8 - n.count)
            for i in 0..<nsec {
                let s = nt + headerSize + 40 * i
                if Array(buf[s..<(s + 8)]) == n {
                    let p = Int(le32(buf, s + 20)), size = Int(le32(buf, s + 16))
                    guard p + size <= buf.count else { return nil }
                    return (p, size)
                }
            }
            return nil
        }
        func rvaToPhysical(_ rva: UInt32) -> Int? {
            for i in 0..<nsec {
                let s = nt + headerSize + 40 * i
                let va = UInt64(le32(buf, s + 12)), vs = UInt64(le32(buf, s + 8))
                if va <= UInt64(rva) && UInt64(rva) < va + vs {
                    let off = UInt64(le32(buf, s + 20)) + UInt64(rva) - va
                    guard off < UInt64(buf.count - 4) else { return nil }
                    return Int(off)
                }
            }
            return nil
        }
        /// FindResourceRva(): `found` is Rufus' FoundResourceRva global. Name comparison is memcmp() over
        /// wcslen(name) *bytes*, as in Rufus.
        /// MacRufus deviation: each directory is searched once (`visited`) and at most `maxResourceDepth` levels
        /// deep, so that a directory pointing back at itself cannot recurse until the stack runs out (parser.c:1871
        /// follows every OffsetToDirectory). Resource trees from linkers have 3 levels: type, name, language.
        func findResourceRva(_ name: [UInt16], root: Int, dir: Int, found: inout Bool) -> (UInt32, UInt32)? {
            var visited = Set<Int>()
            return findResourceRva(name, root: root, dir: dir, found: &found, visited: &visited, depth: 0)
        }
        static let maxResourceDepth = 16
        private func findResourceRva(_ name: [UInt16], root: Int, dir: Int, found: inout Bool, visited: inout Set<Int>,
                                     depth: Int) -> (UInt32, UInt32)? {
            guard dir + 16 <= buf.count, depth < Self.maxResourceDepth, visited.insert(dir).inserted else { return nil }
            let named = Int(le16(buf, dir + 12)), ids = Int(le16(buf, dir + 14))
            let nameBytes = name.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            for i in 0..<(named + ids) {
                let e = dir + 16 + 8 * i
                guard e + 8 <= buf.count else { return nil }
                if !found && i < named {
                    let so = root + Int(le32(buf, e) & 0x7FFF_FFFF)
                    guard so + 2 + name.count <= buf.count else { continue }
                    if Int(le16(buf, so)) != name.count || Array(buf[(so + 2)..<(so + 2 + name.count)]) != Array(nameBytes.prefix(name.count)) {
                        continue
                    }
                    found = true
                }
                let otd = le32(buf, e + 4)
                if otd & 0x8000_0000 != 0 {
                    // parser.c:1869-1872: a directory at the root or outside the image ends the search of this level
                    let offset = Int(otd & 0x7FFF_FFFF)
                    guard offset != 0, root + offset + 8 <= buf.count else { return nil }
                    if let r = findResourceRva(name, root: root, dir: root + offset, found: &found,
                                               visited: &visited, depth: depth + 1), r.0 != 0 { return r }
                } else if found {
                    let de = root + Int(otd)
                    guard de + 8 <= buf.count else { return nil }
                    return (le32(buf, de), le32(buf, de + 4))
                }
            }
            return nil
        }
    }

    // MARK: minimal DER reader

    enum DER {
        struct Node { var tag: UInt8; var start: Int; var hdr: Int; var len: Int; var end: Int { start + hdr + len } }
        static func parse(_ b: [UInt8], _ at: Int) -> Node? {
            guard at + 2 <= b.count else { return nil }
            let tag = b[at]
            var l = Int(b[at + 1]), h = 2
            if l & 0x80 != 0 {
                let n = l & 0x7F
                guard n > 0, n <= 4, at + 2 + n <= b.count else { return nil }
                l = 0
                for i in 0..<n { l = (l << 8) | Int(b[at + 2 + i]) }
                h += n
            }
            guard at + h + l <= b.count else { return nil }
            return Node(tag: tag, start: at, hdr: h, len: l)
        }
        static func children(_ b: [UInt8], _ n: Node) -> [Node]? {
            var out: [Node] = []
            var p = n.start + n.hdr
            while p < n.end {
                guard let c = parse(b, p) else { return nil }
                out.append(c)
                p = c.end
            }
            return out
        }
        static func bytes(_ b: [UInt8], _ n: Node) -> [UInt8] { Array(b[n.start..<n.end]) }
        /// First commonName (2.5.4.3) of a Name
        static func commonName(_ b: [UInt8], _ name: Node) -> String? {
            let cnOID: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
            for rdn in children(b, name) ?? [] {
                for atv in children(b, rdn) ?? [] {
                    guard let k = children(b, atv), k.count == 2, bytes(b, k[0]) == cnOID else { continue }
                    let v = Array(b[(k[1].start + k[1].hdr)..<k[1].end])
                    if k[1].tag == 0x1E {   // BMPString
                        let u = stride(from: 0, to: v.count - 1, by: 2).map { UInt16(v[$0]) << 8 | UInt16(v[$0 + 1]) }
                        return String(decoding: u, as: UTF16.self)
                    }
                    return String(decoding: v, as: UTF8.self)
                }
            }
            return nil
        }
    }
}

@inline(__always) func le16(_ b: [UInt8], _ o: Int) -> UInt16 {
    guard o >= 0, o + 2 <= b.count else { return 0 }
    return UInt16(b[o]) | UInt16(b[o + 1]) << 8
}
@inline(__always) func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
    guard o >= 0, o + 4 <= b.count else { return 0 }
    return UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}
