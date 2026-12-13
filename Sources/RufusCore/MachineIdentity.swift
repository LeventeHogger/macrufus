import CryptoKit
import Foundation
import IOKit
import IOKit.network

/// What Windows takes from the formatting computer for the volumes it writes: the machine SID in the group of new
/// files, and the network adapter's address in its time-based GUIDs. A Mac has neither a machine SID nor Windows'
/// GUID generator, so both are derived the same way from the Mac's own identity. Neither value, nor what it is made
/// from, is ever logged or sent anywhere: it only ends up on the drive, as on Windows.
public enum MachineIdentity {
    // MARK: - Machine SID

    /// The three sub-authorities of the machine SID (S-1-5-21-a-b-c) that Windows Setup draws at random: here from a
    /// hash of the Mac's IOPlatformUUID, so that every drive from one Mac carries the same one, as every drive from one
    /// Windows PC does, and the UUID itself cannot be read back from it.
    public static func machineSID(platformUUID: String) -> [UInt32] {
        let h = Array(SHA256.hash(data: Data(("MacRufus machine SID\u{0}" + platformUUID.uppercased()).utf8)))
        return (0..<3).map { k in (0..<4).reduce(UInt32(0)) { $0 | UInt32(h[4 * k + $1]) << (8 * UInt32($1)) } }
    }

    /// This Mac's machine SID sub-authorities (random for the run when the platform UUID cannot be read).
    public static let machineSID: [UInt32] = {
        if let u = platformUUID() { return machineSID(platformUUID: u) }
        return (0..<3).map { _ in UInt32.random(in: 1...UInt32.max) }
    }()

    static func platformUUID() -> String? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard s != 0 else { return nil }
        defer { IOObjectRelease(s) }
        return IORegistryEntryCreateCFProperty(s, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    // MARK: - Time-based GUIDs

    /// The node of the version 1 GUIDs Windows' UuidCreateSequential() makes: the primary network adapter's address,
    /// or, without one, a random multicast address (as Windows does without a network card).
    public static let node: [UInt8] = primaryMAC() ?? {
        var n = (0..<6).map { _ in UInt8.random(in: 0...255) }
        n[0] |= 0x01
        return n
    }()

    /// The clock sequence: random, drawn once per run as Windows' RPC runtime draws it once per boot.
    public static let clockSequence = UInt16.random(in: 0...0x3FFF)

    /// The hardware address of the primary network interface (en0: Ethernet, or Wi-Fi on Macs without it).
    static func primaryMAC() -> [UInt8]? {
        guard let match = IOServiceMatching(kIOEthernetInterfaceClass) as NSMutableDictionary? else { return nil }
        match[kIOPropertyMatchKey] = [kIOPrimaryInterface: true]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            var parent: io_object_t = 0
            guard IORegistryEntryGetParentEntry(s, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            if let d = IORegistryEntryCreateCFProperty(parent, kIOMACAddress as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data, d.count == 6, d.contains(where: { $0 != 0 }) {
                return Array(d)
            }
        }
        return nil
    }

    /// A version 1 GUID as UuidCreateSequential() lays it out (GUID byte order: the time fields little-endian), of a
    /// FILETIME: 60-bit time since 1582-10-15, the clock sequence with the RFC 4122 variant, the node.
    public static func timeGUID(fileTime: UInt64, clockSequence: UInt16, node: [UInt8]) -> [UInt8] {
        let ts = fileTime &+ 0x0146_BF33_E42C_000   // 100 ns since 1582-10-15
        var g = [UInt8](repeating: 0, count: 16)
        FormatEx.put32(&g, 0, UInt32(truncatingIfNeeded: ts))
        FormatEx.put16(&g, 4, UInt16(truncatingIfNeeded: ts >> 32))
        FormatEx.put16(&g, 6, UInt16(truncatingIfNeeded: ts >> 48) & 0x0FFF | 0x1000)
        g[8] = UInt8(clockSequence >> 8) & 0x3F | 0x80
        g[9] = UInt8(truncatingIfNeeded: clockSequence)
        for i in 0..<6 { g[10 + i] = i < node.count ? node[i] : 0 }
        return g
    }
}
