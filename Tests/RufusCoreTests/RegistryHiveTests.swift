import Foundation
import Testing
import CWimlib
@testable import RufusCore

// RegistryHive (offline regf editor). What it writes is read back twice: with RegistryHive itself and with
// wimlib's independent read-only hive parser (src/registry.c, through Sources/CWimlib/glue). Expected values
// come from the regf format (msuhanov's specification) and from Rufus' wue.c.

/// wimlib's registry.c on a hive file
struct WimlibHive {
    let data: Data
    var valid: Bool { data.withUnsafeBytes { mr_hive_validate($0.baseAddress, $0.count) } == 0 }
    func string(_ key: String, _ value: String) -> String? {
        data.withUnsafeBytes { p -> String? in
            var s: UnsafeMutablePointer<CChar>?
            guard mr_hive_get_string(p.baseAddress, key, value, &s) == 0, let s else { return nil }
            defer { free(s) }
            return String(cString: s)
        }
    }
    func number(_ key: String, _ value: String) -> Int64? {
        data.withUnsafeBytes { p -> Int64? in
            var v: Int64 = 0
            return mr_hive_get_number(p.baseAddress, key, value, &v) == 0 ? v : nil
        }
    }
    func subkeys(_ key: String) -> [String]? {
        data.withUnsafeBytes { p -> [String]? in
            var list: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
            guard mr_hive_list_subkeys(p.baseAddress, key, &list) == 0, let list else { return nil }
            defer { mr_hive_free_subkeys(list) }
            var r: [String] = []
            var i = 0
            while let s = list[i] { r.append(String(cString: s)); i += 1 }
            return r
        }
    }
}

@Suite struct RegistryHiveTests {
    @Test func checksumSpecialCases() {
        // XOR of the first 127 dwords; 0 becomes 1 and 0xFFFFFFFF becomes 0xFFFFFFFE
        var b = [UInt8](repeating: 0, count: 512)
        #expect(RegistryHive.checksum(b) == 1)
        b[0] = 0xFF; b[1] = 0xFF; b[2] = 0xFF; b[3] = 0xFF
        #expect(RegistryHive.checksum(b) == 0xFFFF_FFFE)
        b[4] = 0x01
        #expect(RegistryHive.checksum(b) == 0xFFFF_FFFF ^ 0x01)
    }

    @Test func lhHash() {
        // h = 37 * h + upcase(c)
        #expect(RegistryHive.lhHash("A") == 65)
        #expect(RegistryHive.lhHash("ab") == 65 * 37 + 66)
        #expect(RegistryHive.lhHash("LabConfig") == RegistryHive.lhHash("LABCONFIG"))
        #expect(RegistryHive.lfHint("Ab") == 0x6241)
        #expect(RegistryHive.compare("abc", "ABD") < 0 && RegistryHive.compare("Setup", "SETUP") == 0)
        // '_' (0x5F) sorts after upper-case letters, as in Windows' upcased comparison
        #expect(RegistryHive.compare("a_b", "aZ") > 0)
    }

    @Test func newHiveReadsBackInWimlib() throws {
        let h = RegistryHive(rootName: "NewStoreRoot", fileName: "\\EFI\\Microsoft\\Boot\\BCD")
        let d = try h.createKey(path: "Description")
        try h.setString(d, "KeyName", "BCD00000000")
        let lab = try h.createKey(path: "Setup\\LabConfig")
        for n in Unattend.bypassNames { try h.setDWORD(lab, n, 1) }
        try h.setBinary(lab, "Bin", [1, 2, 3, 4, 5, 6, 7])
        try h.setMultiString(lab, "Multi", ["{a}", "{b}"])
        let data = h.data()
        let w = WimlibHive(data: data)
        #expect(w.valid)
        #expect(w.string("Description", "KeyName") == "BCD00000000")
        for n in Unattend.bypassNames { #expect(w.number("Setup\\LabConfig", n) == 1) }
        #expect(w.subkeys("")?.sorted() == ["Description", "Setup"])
        // Our own reader
        let r = try RegistryHive(data: data)
        #expect(r.name(of: r.root) == "NewStoreRoot")
        let k = try #require(r.key("SETUP\\labconfig"))
        #expect(r.value(k, "bypasstpmcheck")?.dword == 1)
        #expect(r.value(k, "Bin")?.data == [1, 2, 3, 4, 5, 6, 7])
        #expect(r.value(k, "Multi")?.strings == ["{a}", "{b}"])
        #expect(r.values(of: k).map(\.name) == Unattend.bypassNames + ["Bin", "Multi"])
        // Base block: regf, version 1.3, clean (equal sequence numbers), checksum, bins size
        let b = [UInt8](data)
        #expect(Array(b[0..<4]) == Array("regf".utf8))
        #expect(b[4] == b[8] && b[4] > 0)
        #expect(UInt32(b[0x1FC]) | UInt32(b[0x1FD]) << 8 | UInt32(b[0x1FE]) << 16 | UInt32(b[0x1FF]) << 24 == RegistryHive.checksum(b))
        #expect((UInt32(b[0x28]) | UInt32(b[0x29]) << 8 | UInt32(b[0x2A]) << 16) == UInt32(b.count - 4096))
    }

    @Test(arguments: [UInt32(3), 5])
    func manySubkeysStaySorted(minor: UInt32) throws {
        let h = RegistryHive(rootName: "ROOT", minorVersion: minor)
        var names: [String] = []
        var g = SystemRandomNumberGenerator()
        for i in 0..<700 { names.append("Key\(String(i * 7919 % 1000, radix: 16))_\(UInt8.random(in: 0...9, using: &g))") }
        names.append("{9dea862c-5cdd-4e70-acc1-f32b344d4795}")
        names.append("ÁrvíztűrőTükörfúrógép")          // a non-Latin-1 name is stored as UTF-16
        names.append("Łódź")
        for n in names.shuffled() { try h.createKey(h.root, n) }
        // Creating an existing key (any case) opens it instead
        let before = h.subkeys(of: h.root).count
        try h.createKey(h.root, names[0].uppercased())
        #expect(h.subkeys(of: h.root).count == before)
        let data = h.data()
        let r = try RegistryHive(data: data)
        let got = r.subkeys(of: r.root).map { r.name(of: $0) }
        #expect(Set(got) == Set(names))
        #expect(got == got.sorted { RegistryHive.compare($0, $1) < 0 })
        #expect(WimlibHive(data: data).valid)
        #expect(WimlibHive(data: data).subkeys("").map(Set.init) == Set(names))
        for n in names.prefix(50) { #expect(r.subkey(r.root, n.lowercased()) != nil) }
    }

    @Test func valueReplacementAndBigData() throws {
        for minor: UInt32 in [3, 5] {
            let h = RegistryHive(rootName: "R", minorVersion: minor)
            let k = try h.createKey(path: "A\\B")
            let big = (0..<40000).map { UInt8($0 % 251) }
            try h.setBinary(k, "big", big)
            try h.setString(k, "s", "short")
            try h.setString(k, "s", String(repeating: "long string ", count: 100))
            try h.setDWORD(k, "d", 0xDEADBEEF)
            try h.setDWORD(k, "D", 7)                       // same value, other case: replaced
            try h.setBinary(k, "big", big.reversed())
            try h.setBinary(k, "empty", [])
            let data = h.data()
            let r = try RegistryHive(data: data)
            let rk = try #require(r.key("a\\b"))
            #expect(r.value(rk, "big")?.data == Array(big.reversed()))
            #expect(r.value(rk, "s")?.string == String(repeating: "long string ", count: 100))
            #expect(r.value(rk, "d")?.dword == 7)
            #expect(r.value(rk, "empty")?.data == [])
            #expect(r.values(of: rk).count == 4)
            let w = WimlibHive(data: data)
            #expect(w.valid)
            #expect(w.number("A\\B", "d") == 7)
            #expect(w.string("A\\B", "s") == String(repeating: "long string ", count: 100))
        }
    }

    @Test func rejectsGarbage() {
        #expect(throws: RegistryHive.Error.self) { try RegistryHive(data: Data(repeating: 0, count: 8192)) }
    }

    /// MACRUFUS_TEST_SYSTEM_HIVE=<a SYSTEM hive> (e.g. from a boot.wim): the LabConfig edit of wue.c, plus a
    /// subkey in every key of ControlSet001\Services (large lists, "ri" indexes).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRUFUS_TEST_SYSTEM_HIVE"] != nil))
    func realSystemHive() throws {
        let path = ProcessInfo.processInfo.environment["MACRUFUS_TEST_SYSTEM_HIVE"]!
        let h = try RegistryHive(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let setup = try #require(h.key("Setup"))
        let lab = try h.createKey(setup, "LabConfig")
        for n in Unattend.bypassNames { try h.setDWORD(lab, n, 1) }
        let services = try #require(h.key("ControlSet001\\Services"))
        let names = h.subkeys(of: services).map { h.name(of: $0) }
        try h.createKey(services, "MacRufusTest")
        try h.createKey(services, "0MacRufus")
        try h.createKey(services, "zzzMacRufus")
        let data = h.data()
        let w = WimlibHive(data: data)
        #expect(w.valid)
        for n in Unattend.bypassNames { #expect(w.number("Setup\\LabConfig", n) == 1) }
        let r = try RegistryHive(data: data)
        let got = r.subkeys(of: try #require(r.key("ControlSet001\\Services"))).map { r.name(of: $0) }
        #expect(Set(got) == Set(names + ["MacRufusTest", "0MacRufus", "zzzMacRufus"]))
        #expect(got == got.sorted { RegistryHive.compare($0, $1) < 0 })
        #expect(w.subkeys("ControlSet001\\Services")?.count == names.count + 3)
        if let out = ProcessInfo.processInfo.environment["MACRUFUS_TEST_HIVE_OUT"] {
            try data.write(to: URL(fileURLWithPath: out))
        }
    }
}
