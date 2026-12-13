import Foundation

/// A boot configuration data (BCD) store as bcdboot.exe creates it, built with RegistryHive. MacRufus needs this
/// for Windows To Go, where Rufus runs `bcdboot <drive>\Windows /f UEFI|BIOS|ALL /s <ESP or drive>` (wue.c
/// SetupWinToGo()) and then `bcdedit /store …\EFI\Microsoft\Boot\BCD /set {default} recoveryenabled no`; macOS has
/// neither tool.
///
/// Layout (a BCD store is a registry hive; references: Microsoft's BCD WMI provider documentation for object and
/// element types, Geoff Chappell's BCD notes, and the stores Microsoft ships: the installation media's
/// \EFI\Microsoft\Boot\BCD and \Boot\BCD, and Windows\System32\config\BCD-Template, which is what bcdboot builds
/// its stores from):
///
///     <root> "NewStoreRoot"
///       Description\KeyName           SZ     "BCD00000001"
///       Description\System, \TreatAsSystem  DWORD 1: marks the system store (the one on the system partition that
///           the firmware boots). Windows refuses a store without them while it specializes ("SYSPRP BCD: File is
///           not system store", Sysprep_Specialize_Bcd); the media stores and the template do not have them.
///       Objects\{guid}\Description\Type  DWORD  object type (0x10100002 boot manager, 0x10200003 OS loader, …)
///       Objects\{guid}\Elements\<id>\Element   the element value; its format is bits 24-27 of the 8-hex-digit id:
///           1 device: BINARY (BCDDevice), 2 string: SZ, 3 object: SZ "{guid}", 4 object list: MULTI_SZ,
///           5 integer: BINARY, 8 bytes LE, 6 boolean: BINARY, 1 byte, 7 integer list: BINARY
///
/// Hive format version 1.3 with "lf" subkey lists, as in all three reference stores.
public enum BCDStore {
    // Well-known objects (bcdedit's aliases)
    public static let bootmgr = "{9dea862c-5cdd-4e70-acc1-f32b344d4795}"
    public static let memdiag = "{b2721d73-1db4-4c62-bf78-c548a880142d}"
    public static let globalSettings = "{7ea2e1ac-2e61-4728-aaa3-896d9d0a9f0e}"
    public static let bootLoaderSettings = "{6efb52bf-1766-41db-a6b3-0ee5eff72bd7}"
    public static let resumeLoaderSettings = "{1afa9c49-16ab-4a5c-901b-212802da9460}"
    /// BCD-Template objects the OS loader and resume entries are instantiated from: (loader, resume)
    static let templateEFI = (loader: "{b012b84d-c47c-4ed5-b722-c0c42163e569}", resume: "{0c334284-9a41-4de1-99b3-a7e87e8ff07e}")
    static let templateBIOS = (loader: "{a1943bbc-ea85-487c-97c7-c9ede908a38a}", resume: "{98b02a23-0674-4ce7-bdad-e0a15a8ff97b}")

    /// Element ids (BcdLibraryElementTypes, BcdOSLoaderElementTypes, BcdBootMgrElementTypes)
    public enum Element {
        public static let device: UInt32 = 0x1100_0001            // BcdLibraryDevice_ApplicationDevice
        public static let path: UInt32 = 0x1200_0002              // BcdLibraryString_ApplicationPath
        public static let description: UInt32 = 0x1200_0004
        public static let locale: UInt32 = 0x1200_0005
        public static let inherit: UInt32 = 0x1400_0006
        public static let recoveryEnabled: UInt32 = 0x1600_0009   // BcdLibraryBoolean_AutoRecoveryEnabled
        public static let osDevice: UInt32 = 0x2100_0001          // OS loader: osdevice; resume: filedevice
        public static let systemRoot: UInt32 = 0x2200_0002        // OS loader: systemroot; resume: filepath
        public static let resumeObject: UInt32 = 0x2300_0003      // OS loader: resumeobject; bootmgr: default
        public static let bootmgrResumeObject: UInt32 = 0x2300_0006
        public static let displayOrder: UInt32 = 0x2400_0001
        public static let toolsDisplayOrder: UInt32 = 0x2400_0010
        public static let timeout: UInt32 = 0x2500_0004
        public static let bootMenuPolicy: UInt32 = 0x2500_00C2
        /// BCD-Template only: element pairs migrated from an existing store (absent from Microsoft's stores)
        static let templateMigrate: UInt32 = 0x4700_0006
    }

    public enum Firmware: Sendable { case uefi, bios }

    public enum Failure: Swift.Error, CustomStringConvertible, Equatable {
        case template(String)
        public var description: String { switch self { case .template(let s): "BCD-Template: \(s)" } }
    }

    static func hex(_ id: UInt32) -> String { String(format: "%08X", id) }
    static func format(_ id: UInt32) -> UInt32 { (id >> 24) & 0xF }
    static func guid(_ u: UUID) -> String { "{" + u.uuidString.lowercased() + "}" }

    /// bcdboot.exe: a new store for one Windows installation. `system` is where the boot files go (the ESP, or the
    /// Windows partition itself without one), `os` the partition holding `\Windows`. The objects come from
    /// BCD-Template: every settings object (inherit targets) as is, {bootmgr} and {memdiag} with their devices and
    /// paths, and a new OS loader and resume application from the template's loader/resume for this firmware.
    /// Template-only data (element 0x47000006) is dropped and 1-byte integers are widened to 8 bytes, as in the
    /// stores on Microsoft's installation media.
    public static func create(template: Data, firmware: Firmware, system: BCDDevice, os: BCDDevice,
                              description: String, loaderID: UUID = UUID(), resumeID: UUID = UUID()) throws -> Data {
        let t = try RegistryHive(data: template, allowDirty: true)     // only read: the new store is written clean
        guard let tObjects = t.key("Objects") else { throw Failure.template("no Objects key") }
        let s = RegistryHive(rootName: "NewStoreRoot", minorVersion: 3,
                             fileName: firmware == .uefi ? "\\EFI\\Microsoft\\Boot\\BCD" : "\\Boot\\BCD")
        let desc = try s.createKey(path: "Description")
        try s.setString(desc, "KeyName", "BCD00000001")
        try s.setDWORD(desc, "System", 1)
        try s.setDWORD(desc, "TreatAsSystem", 1)
        let objects = try s.createKey(path: "Objects")
        let tmpl = firmware == .uefi ? templateEFI : templateBIOS
        let loader = guid(loaderID), resume = guid(resumeID)

        /// Template object → store object: type and elements, minus template-only data
        func copy(_ from: String, as name: String, skip: Set<UInt32> = []) throws -> RegistryHive.Key {
            guard let src = t.subkey(tObjects, from), let d = t.subkey(src, "Description"), let type = t.value(d, "Type")?.dword
            else { throw Failure.template("no object \(from)") }
            let o = try s.createKey(objects, name)
            try s.setDWORD(try s.createKey(o, "Description"), "Type", type)
            let els = try s.createKey(o, "Elements")
            for e in t.subkey(src, "Elements").map({ t.subkeys(of: $0) }) ?? [] {
                guard let id = UInt32(t.name(of: e), radix: 16), id != Element.templateMigrate, !skip.contains(id),
                      var v = t.value(e, "Element") else { continue }
                if format(id) == 5 && v.type == RegistryHive.ValueType.binary.rawValue && v.data.count < 8 {
                    v.data += [UInt8](repeating: 0, count: 8 - v.data.count)
                }
                try s.setValue(try s.createKey(els, hex(id)), "Element", type: v.type, data: v.data)
            }
            return o
        }
        func set(_ o: RegistryHive.Key, _ id: UInt32, _ type: RegistryHive.ValueType, _ data: [UInt8]) throws {
            let els = try s.createKey(o, "Elements")
            try s.setValue(try s.createKey(els, hex(id)), "Element", type: type.rawValue, data: data)
        }
        func sz(_ str: String) -> [UInt8] { Array((str + "\0").utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }) }
        func multi(_ l: [String]) -> [UInt8] { l.flatMap { sz($0) } + [0, 0] }
        func int(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }

        // Settings objects (Description\Type 0x2xxxxxxx), referenced through 'inherit'
        for k in t.subkeys(of: tObjects) {
            let n = t.name(of: k)
            if let d = t.subkey(k, "Description"), let type = t.value(d, "Type")?.dword, type >> 28 == 2 {
                _ = try copy(n, as: n.lowercased())
            }
        }

        // {bootmgr}: on the system partition; BIOS' bootmgr is \bootmgr, found without a path
        let bm = try copy(bootmgr, as: bootmgr, skip: firmware == .bios ? [Element.path, Element.resumeObject]
                                                                         : [Element.resumeObject])
        try set(bm, Element.device, .binary, system.element)
        try set(bm, Element.resumeObject, .sz, sz(loader))                  // default
        try set(bm, Element.bootmgrResumeObject, .sz, sz(resume))           // resumeobject
        try set(bm, Element.displayOrder, .multiSz, multi([loader]))
        try set(bm, Element.toolsDisplayOrder, .multiSz, multi([memdiag]))

        // The Windows Boot Loader for \Windows
        let ld = try copy(tmpl.loader, as: loader)
        let ext = firmware == .uefi ? "efi" : "exe"
        try set(ld, Element.device, .binary, os.element)
        try set(ld, Element.path, .sz, sz("\\Windows\\system32\\winload.\(ext)"))
        try set(ld, Element.description, .sz, sz(description))
        try set(ld, Element.osDevice, .binary, os.element)
        try set(ld, Element.systemRoot, .sz, sz("\\Windows"))
        try set(ld, Element.resumeObject, .sz, sz(resume))
        try set(ld, Element.bootMenuPolicy, .binary, int(1))                // Standard (Windows 8 and later)

        // Resume from Hibernate
        let rs = try copy(tmpl.resume, as: resume)
        try set(rs, Element.device, .binary, os.element)
        try set(rs, Element.path, .sz, sz("\\Windows\\system32\\winresume.\(ext)"))
        try set(rs, Element.osDevice, .binary, os.element)                  // filedevice
        try set(rs, Element.bootMenuPolicy, .binary, int(1))

        // {memdiag}
        let md = try copy(memdiag, as: memdiag)
        try set(md, Element.device, .binary, system.element)
        try set(md, Element.description, .sz, sz("Windows Memory Diagnostic"))
        if firmware == .uefi { try set(md, Element.path, .sz, sz("\\EFI\\Microsoft\\Boot\\memtest.efi")) }
        return s.data()
    }

    /// `bcdedit /store <store> /set {default} recoveryenabled no`
    public static func disableRecovery(store: Data) throws -> Data {
        let s = try RegistryHive(data: store)
        guard let d = s.key("Objects\\\(bootmgr)\\Elements\\\(hex(Element.resumeObject))").flatMap({ s.value($0, "Element")?.string }),
              let o = s.key("Objects\\\(d)") else { throw Failure.template("no {default} entry") }
        let els = try s.createKey(o, "Elements")
        try s.setValue(try s.createKey(els, hex(Element.recoveryEnabled)), "Element",
                       type: RegistryHive.ValueType.binary.rawValue, data: [0])
        return s.data()
    }
}

/// A BCD partition device (the value of a device element, e.g. `device partition=C:`). Layout, 0x58 bytes:
///
///     0x00  16  additional options object GUID (zero: none)
///     0x10  u32 device type: 6 = (qualified) partition   0x14 u32 flags (0)
///     0x18  u32 size of the descriptor from 0x10 (0x48)   0x1C u32 0
///     0x20  16  GPT: the partition's unique GUID; MBR: u64 partition offset in bytes + 8 zero bytes
///     0x30  u32 local device type: 0 = hard disk   0x34 u32 partition style: 0 GPT, 1 MBR
///     0x38  16  GPT: the disk GUID; MBR: u32 disk signature + 12 zero bytes
///     0x48  16  zero
///
/// The GUIDs are stored as on disk in the GPT (the Windows GUID structure). Microsoft's media stores use the same
/// 16-byte header and descriptor for their other device kinds (ramdisk, boot device).
/// Sources: `bcdedit /export` stores. Microsoft documents the content, not the bytes: a qualified partition
/// (BcdDeviceQualifiedPartitionData, the form bcdboot writes) is the partition style, the disk signature (the disk
/// GUID, or the 32-bit MBR signature) and the partition identifier (the partition GUID, or the MBR partition's
/// offset in bytes). From 0x30 the bytes are the boot library's local device (BL_LOCAL_DEVICE / BL_HARDDISK_DEVICE
/// in ReactOS' boot/environ/include/bl.h: type, then partition type GptPartition = 0 / MbrPartition = 1, then the
/// signature; WMI numbers the styles the other way). The GPT form is checked by booting a Windows To Go drive
/// through Windows' first boot (specialize opens and rewrites the store); the MBR form differs from it only in
/// those documented fields and still needs a BIOS boot check.
public enum BCDDevice: Sendable, Equatable {
    case gpt(partition: [UInt8], disk: [UInt8])
    case mbr(offset: UInt64, signature: UInt32)

    public var element: [UInt8] {
        var b = [UInt8](repeating: 0, count: 0x58)
        func put(_ v: UInt64, _ o: Int, _ n: Int) { for i in 0..<n { b[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
        put(6, 0x10, 4); put(0x48, 0x18, 4)
        switch self {
        case .gpt(let p, let d):
            b.replaceSubrange(0x20..<0x30, with: p.prefix(16))
            b.replaceSubrange(0x38..<0x48, with: d.prefix(16))
        case .mbr(let off, let sig):
            put(off, 0x20, 8); put(1, 0x34, 4); put(UInt64(sig), 0x38, 4)
        }
        return b
    }
}

/// The partition table facts a BCD device needs, read back from the disk.
public struct DiskIdentity: Sendable, Equatable {
    public struct Partition: Sendable, Equatable {
        public var guid: [UInt8]          // GPT unique partition GUID (on-disk bytes); empty on MBR
        public var offset: UInt64          // bytes
    }
    public var diskGUID: [UInt8]           // GPT; empty on MBR
    public var mbrSignature: UInt32
    public var partitions: [Partition]
    public var isGPT: Bool { !diskGUID.isEmpty }

    /// From the first sectors of the disk: LBA 0 (MBR), LBA 1 (GPT header) and the GPT entries it points to,
    /// `sectors` holding at least LBA 0 … the end of the entry array.
    public static func parse(_ sectors: [UInt8], sectorSize: Int) -> DiskIdentity? {
        func u32(_ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(sectors[o + $1]) << (8 * $1) } }
        func u64(_ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(sectors[o + $1]) << (8 * $1) } }
        guard sectorSize >= 512, sectors.count >= 2 * sectorSize, sectors[510] == 0x55, sectors[511] == 0xAA else { return nil }
        let sig = u32(0x1B8)
        let h = sectorSize
        if Array(sectors[h..<h + 8]) == Array("EFI PART".utf8) {
            // The checks of FFUDisk.parseGPT(): header size and CRC, entry size, the array in the data, its CRC
            let hsize = Int(u32(h + 12))
            guard hsize >= 92, hsize <= sectorSize else { return nil }
            var hh = Array(sectors[h..<h + hsize]); hh.replaceSubrange(16..<20, with: [0, 0, 0, 0])
            guard CRC32.checksum(hh) == u32(h + 16) else { return nil }
            let lba = u64(h + 72), count = Int(u32(h + 80)), size = Int(u32(h + 84))
            let (bytes, overflow) = count.multipliedReportingOverflow(by: size)
            guard size >= 128, !overflow, lba < UInt64(sectors.count / sectorSize) else { return nil }
            let start = Int(lba) * sectorSize
            guard bytes <= sectors.count - start,
                  CRC32.checksum(Array(sectors[start..<start + bytes])) == u32(h + 88) else { return nil }
            var parts: [Partition] = []
            for i in 0..<count {
                let o = start + i * size
                if sectors[o..<o + 16].allSatisfy({ $0 == 0 }) { continue }
                parts.append(Partition(guid: Array(sectors[o + 16..<o + 32]), offset: u64(o + 32) * UInt64(sectorSize)))
            }
            return DiskIdentity(diskGUID: Array(sectors[h + 56..<h + 72]), mbrSignature: sig, partitions: parts)
        }
        var parts: [Partition] = []
        for i in 0..<4 {
            let o = 0x1BE + 16 * i
            if sectors[o + 4] != 0 { parts.append(Partition(guid: [], offset: UInt64(u32(o + 8)) * UInt64(sectorSize))) }
        }
        return DiskIdentity(diskGUID: [], mbrSignature: sig, partitions: parts)
    }

    /// The BCD device of the partition starting at `offset`
    public func device(at offset: UInt64) -> BCDDevice? {
        guard let p = partitions.first(where: { $0.offset == offset }) else { return nil }
        return isGPT ? .gpt(partition: p.guid, disk: diskGUID) : .mbr(offset: offset, signature: mbrSignature)
    }
}
