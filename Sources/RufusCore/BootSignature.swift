import Foundation
import Security

/// pki.c ValidateOpensslSignature() and stdio.c read_signed_file()/copy_signed_file(): the files Rufus downloads
/// from https://rufus.ie/files are signed (RSA-2048, SHA-256, PKCS#1 v1.5) with Pete Batard's key; a `.sig` file
/// (256 bytes, OpenSSL byte order) sits next to every downloaded file.
public enum RufusSignature {
    public static let signatureSize = 256          // RSA_SIGNATURE_SIZE

    /// pki.c rsa_pubkey_modulus (OpenSSL order, without the leading 0x00 sign byte).
    static let modulus: [UInt8] = [
        0xb6, 0x40, 0x7d, 0xd1, 0x98, 0x7b, 0x81, 0x9e, 0xbe, 0x23, 0x0f, 0x32, 0x5d, 0x55,
        0x60, 0xc6, 0xbf, 0xb4, 0x41, 0xbb, 0x43, 0x1b, 0xf1, 0xe1, 0xe6, 0xf9, 0x2b, 0xd6, 0xdd,
        0x11, 0x50, 0xe8, 0xb9, 0x3f, 0x19, 0x97, 0x5e, 0xa7, 0x8b, 0x4a, 0x30, 0xc6, 0x76, 0x58,
        0x72, 0x1c, 0xac, 0xff, 0xa1, 0xf8, 0x96, 0x6c, 0x51, 0x5d, 0x13, 0x11, 0xe3, 0x5b, 0x11,
        0x82, 0xf5, 0x9a, 0x69, 0xe4, 0x28, 0x97, 0x0f, 0xca, 0x1f, 0x02, 0xea, 0x1f, 0x7d, 0xdc,
        0xf9, 0xfc, 0x79, 0x2f, 0x61, 0xff, 0x8e, 0x45, 0x60, 0x65, 0xba, 0x37, 0x9b, 0xde, 0x49,
        0x05, 0x6a, 0xa8, 0xfd, 0x70, 0xd0, 0x0c, 0x79, 0xb6, 0xd7, 0x81, 0xaa, 0x54, 0xc3, 0xc6,
        0x4a, 0x87, 0xa0, 0x45, 0xee, 0xca, 0xd5, 0xd5, 0xc5, 0xc2, 0xac, 0x86, 0x42, 0xb3, 0x58,
        0x27, 0xd2, 0x43, 0xb9, 0x37, 0xf2, 0xe6, 0x75, 0x66, 0x17, 0x53, 0xd0, 0x38, 0xd0, 0xc6,
        0x57, 0xc2, 0x55, 0x36, 0xa2, 0x43, 0x87, 0xea, 0x24, 0xf0, 0x96, 0xec, 0x34, 0xdd, 0x79,
        0x4d, 0x80, 0x54, 0x9d, 0x84, 0x81, 0xa7, 0xcf, 0x0c, 0xa5, 0x7c, 0xd6, 0x63, 0xfa, 0x7a,
        0x66, 0x30, 0xa9, 0x50, 0xee, 0xf0, 0xe5, 0xf8, 0xa2, 0x2d, 0xac, 0xfc, 0x24, 0x21, 0xfe,
        0xef, 0xe8, 0xd3, 0x6f, 0x0e, 0x27, 0xb0, 0x64, 0x22, 0x95, 0x3e, 0x6d, 0xa6, 0x66, 0x97,
        0xc6, 0x98, 0xc2, 0x47, 0xb3, 0x98, 0x69, 0x4d, 0xb1, 0xb5, 0xd3, 0x6f, 0x43, 0xf5, 0xd7,
        0xa5, 0x13, 0x5e, 0x8c, 0x28, 0x4f, 0x62, 0x4e, 0x01, 0x48, 0x0a, 0x63, 0x89, 0xe7, 0xca,
        0x34, 0xaa, 0x7d, 0x2f, 0xbb, 0x70, 0xe0, 0x31, 0xbb, 0x39, 0x49, 0xa3, 0xd2, 0xc9, 0x2e,
        0xa6, 0x30, 0x54, 0x9a, 0x5c, 0x4d, 0x58, 0x17, 0xd9, 0xfc, 0x3a, 0x43, 0xe6, 0x8e, 0x2a,
        0x18, 0xe9,
    ]

    private static let publicKey: SecKey? = rsaPublicKey(modulus: modulus)

    /// An RSA-2048 public key (exponent 65537) from its OpenSSL modulus, as a PKCS#1 RSAPublicKey DER:
    /// SEQUENCE { INTEGER modulus (with 0x00 sign byte), INTEGER 65537 }.
    public static func rsaPublicKey(modulus: [UInt8]) -> SecKey? {
        let mod: [UInt8] = [0x02, 0x82, 0x01, 0x01, 0x00] + modulus
        let exp: [UInt8] = [0x02, 0x03, 0x01, 0x00, 0x01]
        let body = mod + exp
        let der: [UInt8] = [0x30, 0x82, UInt8(body.count >> 8), UInt8(body.count & 0xff)] + body
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
                                      kSecAttrKeySizeInBits: 2048]
        return SecKeyCreateWithData(Data(der) as CFData, attrs as CFDictionary, nil)
    }

    /// ValidateOpensslSignature(): true if `signature` (OpenSSL byte order, as served) signs `data`.
    public static func isValid(_ data: Data, signature: Data) -> Bool { isValid(data, signature: signature, key: publicKey) }

    /// CryptVerifySignature() with CALG_SHA_256 and no flags: RSA PKCS#1 v1.5 over the SHA-256 of `data`
    /// (`openssl dgst -sha256 -sign key.pem`). `signature` must be RSA_SIGNATURE_SIZE bytes.
    public static func isValid(_ data: Data, signature: Data, key: SecKey?) -> Bool {
        guard signature.count == signatureSize, let key else { return false }
        return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, signature as CFData, nil)
    }

    /// The largest file read_signed_file() reads here (the downloaded boot files are below 2 MB)
    public static let maxSignedFileSize = 64 << 20

    /// read_signed_file(): the content of `path` if `path.sig` exists and validates, nil otherwise.
    /// `log` receives Rufus' messages ("Signature for local '…' is missing or corrupted"). `read` reads a file
    /// (the helper reads with the user's credentials); by default RegularFile.read().
    public static func readSignedFile(_ path: String, log: ((String) -> Void)? = nil,
                                      read: (String, Int) -> Data? = { RegularFile.read($0, maxSize: $1) }) -> Data? {
        // _accessU(path, 0)
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard let sig = read(path + ".sig", signatureSize), sig.count == signatureSize else {
            log?("Signature for local '\(path)' is missing or corrupted")
            return nil
        }
        guard let data = read(path, maxSignedFileSize), isValid(data, signature: sig) else {
            log?("Signature for local '\(path)' is invalid ✗")
            return nil
        }
        log?("Signature for local '\(path)' is valid ✓")
        return data
    }
}

/// MacRufus: reading a file whose name someone else can swap (a download directory, read by the root helper):
/// the last component must not be a symbolic link (O_NOFOLLOW), the file must be a regular file (a FIFO or a
/// device would block or never end; O_NONBLOCK keeps the open itself from waiting on a FIFO), at most `maxSize`.
public enum RegularFile {
    /// open(2) for reading with these checks: the descriptor (blocking again), or -1 with errno set.
    public static func open(_ path: String, maxSize: UInt64 = .max, followLinks: Bool = false) -> Int32 {
        let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followLinks ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0 else { let e = errno; close(fd); errno = e; return -1 }
        guard (st.st_mode & S_IFMT) == S_IFREG else { close(fd); errno = EFTYPE; return -1 }
        guard UInt64(st.st_size) <= maxSize else { close(fd); errno = EFBIG; return -1 }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return fd
    }

    /// The whole file (see open()), or nil.
    public static func read(_ path: String, maxSize: Int) -> Data? {
        let fd = open(path, maxSize: UInt64(maxSize))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let size = Int(st.st_size)
        var d = Data(count: size)
        let n = d.withUnsafeMutableBytes { b -> Int in
            var done = 0
            while done < size {
                let r = pread(fd, b.baseAddress! + done, size - done, off_t(done))
                if r < 0 && errno == EINTR { continue }
                if r <= 0 { break }
                done += r
            }
            return done
        }
        return n == size ? d : nil
    }
}
