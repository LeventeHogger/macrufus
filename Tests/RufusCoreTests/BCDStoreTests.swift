import Foundation
import Testing
@testable import RufusCore

// BCDStore (bcdboot's store), BCDDevice and DiskIdentity, and the offlineServicing hive edit. Stores are read back
// with RegistryHive and with wimlib's registry parser (WimlibHive, RegistryHiveTests.swift).

/// A BCD-Template with the objects bcdboot uses, values as in Windows Server 2022's
/// Windows\System32\config\BCD-Template
func syntheticBCDTemplate() throws -> Data {
    let h = RegistryHive(rootName: "NewStoreRoot", minorVersion: 3)
    try h.setString(try h.createKey(path: "Description"), "KeyName", "BCD00000000")
    func obj(_ g: String, _ type: UInt32, _ els: [(UInt32, UInt32, [UInt8])]) throws {
        let o = try h.createKey(path: "Objects\\" + g)
        try h.setDWORD(try h.createKey(o, "Description"), "Type", type)
        for (id, t, d) in els {
            try h.setValue(try h.createKey(path: "Objects\\\(g)\\Elements\\" + String(format: "%08X", id)), "Element", type: t, data: d)
        }
    }
    func sz(_ s: String) -> [UInt8] { Array((s + "\0").utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) }
    func multi(_ l: [String]) -> [UInt8] { l.flatMap(sz) + [0, 0] }
    let SZ: UInt32 = 1, BIN: UInt32 = 3, MULTI: UInt32 = 7
    try obj(BCDStore.globalSettings, 0x2010_0000, [(0x1400_0006, MULTI, multi(["{4636856e-540f-4170-a130-a84776f4c654}"]))])
    try obj("{4636856e-540f-4170-a130-a84776f4c654}", 0x2010_0000, [(0x1500_0011, BIN, [4]), (0x4700_0006, BIN, [7, 0, 0, 0x46, 0, 0, 0, 0])])
    try obj(BCDStore.bootLoaderSettings, 0x2020_0003, [(0x1400_0006, MULTI, multi([BCDStore.globalSettings]))])
    try obj(BCDStore.resumeLoaderSettings, 0x2020_0004, [(0x1400_0006, MULTI, multi([BCDStore.globalSettings]))])
    try obj(BCDStore.bootmgr, 0x1010_0002, [
        (0x1200_0002, SZ, sz("\\EFI\\Microsoft\\Boot\\bootmgfw.efi")), (0x1200_0004, SZ, sz("Windows Boot Manager")),
        (0x1200_0005, SZ, sz("en-US")), (0x1400_0006, MULTI, multi([BCDStore.globalSettings])),
        (0x2300_0003, SZ, sz("{cbd971bf-b7b8-4885-951a-fa03044f5d71}")), (0x2500_0004, BIN, [0x1E]), (0x4500_0001, BIN, [1])])
    try obj(BCDStore.memdiag, 0x1020_0005, [
        (0x1200_0002, SZ, sz("\\boot\\memtest.exe")), (0x1200_0005, SZ, sz("en-US")),
        (0x1400_0006, MULTI, multi([BCDStore.globalSettings])), (0x1600_000B, BIN, [1])])
    for (loader, resume, ext) in [("{b012b84d-c47c-4ed5-b722-c0c42163e569}", "{0c334284-9a41-4de1-99b3-a7e87e8ff07e}", "efi"),
                                  ("{a1943bbc-ea85-487c-97c7-c9ede908a38a}", "{98b02a23-0674-4ce7-bdad-e0a15a8ff97b}", "exe")] {
        try obj(loader, 0x1020_0003, [
            (0x1200_0005, SZ, sz("en-US")), (0x1400_0006, MULTI, multi([BCDStore.bootLoaderSettings])),
            (0x1600_0060, BIN, [1]), (0x1700_0077, BIN, [0x75, 0, 0, 0x15, 0, 0, 0, 0]), (0x2200_0002, SZ, sz("\\windows")),
            (0x2300_0003, SZ, sz(resume)), (0x2500_0020, BIN, [1]), (0x4200_0002, SZ, sz("\\system32\\winload.\(ext)")),
            (0x4500_0001, BIN, [2]), (0x4700_0006, BIN, [0x10, 0, 0, 0x16, 0, 0, 0, 0])])
        try obj(resume, 0x1020_0004, [
            (0x1200_0004, SZ, sz("Windows Resume Application")), (0x1200_0005, SZ, sz("en-US")),
            (0x1400_0006, MULTI, multi([BCDStore.resumeLoaderSettings])), (0x2200_0002, SZ, sz("\\hiberfil.sys")),
            (0x4200_0002, SZ, sz("\\system32\\winresume.\(ext)"))])
    }
    return h.data()
}

@Suite struct BCDStoreTests {
    let gptDisk = DiskIdentity(diskGUID: Array(0x10..<0x20), mbrSignature: 0,
                               partitions: [.init(guid: Array(0x20..<0x30), offset: 1 << 20),
                                            .init(guid: Array(0x30..<0x40), offset: 400 << 20)])

    /// The partition device as `bcdedit /export` shows it for an MBR disk: 1 MiB offset, signature 0xE86C0D8A
    @Test func mbrDevice() {
        let d = BCDDevice.mbr(offset: 1 << 20, signature: 0xE86C_0D8A).element
        var want = [UInt8](repeating: 0, count: 0x58)
        want[0x10] = 6; want[0x18] = 0x48
        want[0x22] = 0x10                                   // 0x100000
        want[0x34] = 1                                      // MBR
        want.replaceSubrange(0x38..<0x3C, with: [0x8A, 0x0D, 0x6C, 0xE8])
        #expect(d == want)
    }

    @Test func gptDevice() throws {
        let d = try #require(gptDisk.device(at: 400 << 20)).element
        #expect(d.count == 0x58 && d[0x10] == 6 && d[0x18] == 0x48 && d[0x34] == 0)
        #expect(Array(d[0x20..<0x30]) == Array(0x30..<0x40))
        #expect(Array(d[0x38..<0x48]) == Array(0x10..<0x20))
        #expect(d[0..<0x10].allSatisfy { $0 == 0 } && d[0x48...].allSatisfy { $0 == 0 })
        #expect(gptDisk.device(at: 2 << 20) == nil)
    }

    /// DiskIdentity reads back what RufusPartitionPlan writes (WTG layout: ESP, MSR, NTFS)
    @Test func diskIdentityFromPlan() throws {
        let plan = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .ntfs, bootable: true, extra: [.esp, .msr],
                                                  diskSize: 32 * GB, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                                  writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        let disk = UUID(), parts = plan.partitions.map { _ in UUID() }
        let gpt = plan.gptAreas(diskGUID: disk, partGUIDs: parts).primary
        let id = try #require(DiskIdentity.parse([UInt8](gpt), sectorSize: 512))
        #expect(id.isGPT && id.diskGUID == PartitionTable.guidBytes(disk))
        #expect(id.partitions.map(\.offset) == plan.partitions.map(\.offset))
        #expect(id.partitions.map(\.guid) == parts.map(PartitionTable.guidBytes))
        #expect(id.device(at: plan.main.offset) == .gpt(partition: PartitionTable.guidBytes(parts[plan.mainIndex]),
                                                         disk: PartitionTable.guidBytes(disk)))
    }

    @Test func diskIdentityMBR() throws {
        var s = [UInt8](repeating: 0, count: 1024)
        s[510] = 0x55; s[511] = 0xAA
        s.replaceSubrange(0x1B8..<0x1BC, with: [0x78, 0x56, 0x34, 0x12])
        s[0x1BE + 4] = 0x07; s[0x1BE + 8] = 0x00; s[0x1BE + 9] = 0x08          // LBA 2048
        let id = try #require(DiskIdentity.parse(s, sectorSize: 512))
        #expect(!id.isGPT && id.device(at: 1 << 20) == .mbr(offset: 1 << 20, signature: 0x1234_5678))
    }

    /// An MBR Windows To Go drive (bcdboot /f ALL /s <the Windows partition>): the partition table RufusPartitionPlan
    /// writes, read back, gives the qualified partition device bcdboot writes for an MBR disk: the partition's byte
    /// offset (not its LBA or number) and the 32-bit disk signature, style 1, local hard disk; with 512-byte and 4K
    /// sectors. The BIOS store carries it for {bootmgr} (device) and the loader (device, osdevice).
    @Test(arguments: [512, 4096])
    func mbrWindowsToGoDevice(_ sectorSize: Int) throws {
        let plan = try RufusPartitionPlan.compute(style: .mbr, fileSystem: .ntfs, bootable: true, extra: [],
                                                  diskSize: 32 * GB, sectorSize: UInt64(sectorSize), clusterSize: 4096,
                                                  oldBIOSFixes: false, writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        var sectors = [UInt8](plan.mbrSector(signature: 0xA1B2_C3D4))
        sectors += [UInt8](repeating: 0, count: 2 * sectorSize - sectors.count)
        let id = try #require(DiskIdentity.parse(sectors, sectorSize: sectorSize))
        let dev = try #require(id.device(at: plan.main.offset))
        #expect(dev == .mbr(offset: plan.main.offset, signature: 0xA1B2_C3D4))
        var want = [UInt8](repeating: 0, count: 0x58)
        want[0x10] = 6                                                          // DeviceType: qualified partition
        want[0x18] = 0x48                                                       // Size of the descriptor
        for i in 0..<8 { want[0x20 + i] = UInt8(truncatingIfNeeded: plan.main.offset >> (8 * i)) }
        // 0x30: BL_LOCAL_DEVICE Type 0 (local hard disk); 0x34: partition type 1 (MBR); 0x38: disk signature
        want[0x34] = 1
        want.replaceSubrange(0x38..<0x3C, with: [0xD4, 0xC3, 0xB2, 0xA1])
        #expect(dev.element == want)
        #expect(plan.main.offset == 1 << 20)                                     // 2048 × 512 or 256 × 4096

        let s = try RegistryHive(data: try BCDStore.create(template: try syntheticBCDTemplate(), firmware: .bios,
                                                           system: dev, os: dev, description: "Windows 10"))
        let bm = try #require(s.key("Objects\\\(BCDStore.bootmgr)\\Elements\\11000001").flatMap { s.value($0, "Element") })
        #expect(bm.data == want)
        let loader = try #require(s.key("Objects\\\(BCDStore.bootmgr)\\Elements\\23000003").flatMap { s.value($0, "Element") }?.string)
        for e in ["11000001", "21000001"] {
            #expect(s.key("Objects\\\(loader)\\Elements\\\(e)").flatMap { s.value($0, "Element") }?.data == want)
        }
    }

    @Test(arguments: [BCDStore.Firmware.uefi, .bios])
    func store(_ fw: BCDStore.Firmware) throws {
        let loader = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let resume = UUID(uuidString: "66666666-7777-8888-9999-aaaaaaaaaaaa")!
        let sys = BCDDevice.gpt(partition: Array(0x20..<0x30), disk: Array(0x10..<0x20))
        let os = BCDDevice.gpt(partition: Array(0x30..<0x40), disk: Array(0x10..<0x20))
        let data = try BCDStore.create(template: try syntheticBCDTemplate(), firmware: fw, system: sys, os: os,
                                       description: "Windows 11", loaderID: loader, resumeID: resume)
        let s = try RegistryHive(data: data)
        let L = "{11111111-2222-3333-4444-555555555555}", R = "{66666666-7777-8888-9999-aaaaaaaaaaaa}"
        func el(_ o: String, _ id: UInt32) -> RegistryHive.Value? {
            s.key("Objects\\\(o)\\Elements\\" + String(format: "%08X", id)).flatMap { s.value($0, "Element") }
        }
        #expect(s.value(try #require(s.key("Description")), "KeyName")?.string == "BCD00000001")
        #expect(s.value(try #require(s.key("Description")), "System")?.dword == 1)
        #expect(s.value(try #require(s.key("Description")), "TreatAsSystem")?.dword == 1)
        #expect(Set(s.subkeys(of: try #require(s.key("Objects"))).map(s.name(of:))) ==
                [BCDStore.bootmgr, BCDStore.memdiag, BCDStore.globalSettings, BCDStore.bootLoaderSettings,
                 BCDStore.resumeLoaderSettings, "{4636856e-540f-4170-a130-a84776f4c654}", L, R])
        // {bootmgr}
        #expect(el(BCDStore.bootmgr, 0x1100_0001)?.data == sys.element)
        #expect(el(BCDStore.bootmgr, 0x2300_0003)?.string == L)
        #expect(el(BCDStore.bootmgr, 0x2300_0006)?.string == R)
        #expect(el(BCDStore.bootmgr, 0x2400_0001)?.strings == [L])
        #expect(el(BCDStore.bootmgr, 0x2400_0010)?.strings == [BCDStore.memdiag])
        #expect(el(BCDStore.bootmgr, 0x2500_0004)?.data == [0x1E, 0, 0, 0, 0, 0, 0, 0])    // integers widened
        #expect(el(BCDStore.bootmgr, 0x1200_0002)?.string == (fw == .uefi ? "\\EFI\\Microsoft\\Boot\\bootmgfw.efi" : nil))
        // Windows Boot Loader
        let ext = fw == .uefi ? "efi" : "exe"
        #expect(s.value(try #require(s.key("Objects\\\(L)\\Description")), "Type")?.dword == 0x1020_0003)
        #expect(el(L, 0x1100_0001)?.data == os.element && el(L, 0x2100_0001)?.data == os.element)
        #expect(el(L, 0x1200_0002)?.string == "\\Windows\\system32\\winload.\(ext)")
        #expect(el(L, 0x1200_0004)?.string == "Windows 11")
        #expect(el(L, 0x2200_0002)?.string == "\\Windows")
        #expect(el(L, 0x2300_0003)?.string == R)
        #expect(el(L, 0x1400_0006)?.strings == [BCDStore.bootLoaderSettings])
        #expect(el(L, 0x1600_0060)?.data == [1])                                            // booleans stay 1 byte
        #expect(el(L, 0x4700_0006) == nil && el(L, 0x4500_0001)?.data.count == 8)
        // Resume
        #expect(el(R, 0x1200_0002)?.string == "\\Windows\\system32\\winresume.\(ext)")
        #expect(el(R, 0x2100_0001)?.data == os.element && el(R, 0x2200_0002)?.string == "\\hiberfil.sys")
        // {memdiag}
        #expect(el(BCDStore.memdiag, 0x1100_0001)?.data == sys.element)
        #expect(el(BCDStore.memdiag, 0x1200_0002)?.string == (fw == .uefi ? "\\EFI\\Microsoft\\Boot\\memtest.efi" : "\\boot\\memtest.exe"))
        // Settings copied
        #expect(el("{4636856e-540f-4170-a130-a84776f4c654}", 0x1500_0011)?.data == [4, 0, 0, 0, 0, 0, 0, 0])

        // wimlib's parser agrees
        let w = WimlibHive(data: data)
        #expect(w.valid)
        #expect(w.string("Objects\\\(BCDStore.bootmgr)\\Elements\\23000003", "Element") == L)
        #expect(w.string("Objects\\\(L)\\Elements\\22000002", "Element") == "\\Windows")
        #expect(w.number("Objects\\\(L)\\Description", "Type") == 0x1020_0003)

        // bcdedit /set {default} recoveryenabled no
        let r = try RegistryHive(data: try BCDStore.disableRecovery(store: data))
        #expect(r.key("Objects\\\(L)\\Elements\\16000009").flatMap { r.value($0, "Element") }?.data == [0])
        #expect(WimlibHive(data: r.data()).valid)
    }

    /// The real template (gated): MACRUFUS_TEST_BCD_TEMPLATE=<Windows\System32\config\BCD-Template>, optional
    /// MACRUFUS_TEST_BCD_OUT=<file> to keep the UEFI store
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRUFUS_TEST_BCD_TEMPLATE"] != nil))
    func realTemplate() throws {
        let env = ProcessInfo.processInfo.environment
        let t = try Data(contentsOf: URL(fileURLWithPath: env["MACRUFUS_TEST_BCD_TEMPLATE"]!))
        let sys = BCDDevice.gpt(partition: Array(0x20..<0x30), disk: Array(0x10..<0x20))
        let os = BCDDevice.gpt(partition: Array(0x30..<0x40), disk: Array(0x10..<0x20))
        let d = try BCDStore.disableRecovery(store: try BCDStore.create(template: t, firmware: .uefi, system: sys, os: os,
                                                                         description: "Windows Server"))
        let s = try RegistryHive(data: d)
        // bootmgr, memdiag, loader, resume and the seven settings objects
        #expect(s.subkeys(of: try #require(s.key("Objects"))).count == 11)
        #expect(WimlibHive(data: d).valid)
        if let out = env["MACRUFUS_TEST_BCD_OUT"] { try d.write(to: URL(fileURLWithPath: out)) }
    }

    /// dism /Apply-Unattend with the offlineServicing pass
    @Test func offlineServicing() throws {
        let h = RegistryHive(rootName: "SYSTEM", minorVersion: 5)
        try h.setDWORD(try h.createKey(path: "Select"), "Current", 2)
        try h.createKey(path: "ControlSet002\\Services\\partmgr")
        let done = try Unattend.applyOfflineServicing(h, flags: [.offlineInternalDrives, .forceSMode])
        #expect(done.count == 2)
        let w = WimlibHive(data: h.data())
        #expect(w.number("ControlSet002\\Services\\partmgr\\Parameters", "SanPolicy") == 4)
        #expect(w.number("ControlSet002\\Control\\CI\\Policy", "SkuPolicyRequired") == 1)
        #expect(throws: RegistryHive.Error.self) {
            try Unattend.applyOfflineServicing(RegistryHive(rootName: "X"), flags: .offlineInternalDrives)
        }
    }
}
