import Foundation
import Testing
@testable import RufusCore

@Suite struct LargeMBRAndSFDPlans {
    let tb3: UInt64 = 3 * TB

    /// MBR entries hold 32-bit sector numbers: everything must lie within the first 2^32 sectors (MSG_134).
    @Test func mbrOnA3TBDriveStaysWithin2TB() throws {
        let p = try RufusPartitionPlan.compute(style: .mbr, fileSystem: .ntfs, bootable: true, extra: .uefiNTFS,
                                               diskSize: tb3, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 1 * MB)
        let limit: UInt64 = (1 << 32) * 512
        for part in p.partitions { #expect(part.offset + part.size <= limit) }
        // The extra partition sits at the end of the addressable 2 TB, track aligned, as on an exactly 2 TB drive
        let twoTB = try RufusPartitionPlan.compute(style: .mbr, fileSystem: .ntfs, bootable: true, extra: .uefiNTFS,
                                                   diskSize: limit, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                                   writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 1 * MB)
        #expect(p.partitions == twoTB.partitions)
        // The sector written holds exactly the planned values (no wrap-around)
        let s = [UInt8](p.mbrSector(signature: 0))
        for (i, part) in p.partitions.enumerated() {
            let e = 0x1BE + i * 16
            let lba = UInt64(s[e + 8]) | UInt64(s[e + 9]) << 8 | UInt64(s[e + 10]) << 16 | UInt64(s[e + 11]) << 24
            let n = UInt64(s[e + 12]) | UInt64(s[e + 13]) << 8 | UInt64(s[e + 14]) << 16 | UInt64(s[e + 15]) << 24
            #expect(lba == part.offset / 512)
            #expect(n == part.size / 512)
        }
    }

    @Test func gptIsNotCapped() throws {
        let p = try RufusPartitionPlan.compute(style: .gpt, fileSystem: .ntfs, bootable: true, extra: .uefiNTFS,
                                               diskSize: tb3, sectorSize: 512, clusterSize: 4096, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 1 * MB)
        #expect(p.partitions.last!.offset + p.partitions.last!.size > 2 * TB)
    }

    /// CreatePartition() does nothing for a super floppy disk: the file system covers the whole drive.
    @Test func sfdIsTheWholeDrive() throws {
        let p = try RufusPartitionPlan.compute(style: .sfd, fileSystem: .fat32, bootable: false, extra: [],
                                               diskSize: 8 * GB, sectorSize: 512, clusterSize: 0, oldBIOSFixes: false,
                                               writeAsESP: false, persistenceSize: 0, uefiNTFSSize: 0)
        #expect(p.partitions.count == 1)
        #expect(p.main.offset == 0 && p.main.size == 8 * GB && p.mainIndex == 0)
    }
}

@Suite struct TargetPolicyTests {
    func job(_ bsd: String = "disk9", virtual: Bool = false) -> FormatJob {
        var j = FormatJob(device: DeviceIdentity(bsdName: bsd, size: 16 * GB, mediaName: "USB DISK"))
        j.allowVirtual = virtual
        return j
    }
    func usbStick() -> TargetPolicy.Disk {
        var d = TargetPolicy.Disk()
        d.whole = true; d.isInternal = false; d.removable = true; d.writable = true
        d.size = 16 * GB; d.mediaName = "USB DISK"
        return d
    }
    func check(_ j: FormatJob, _ d: TargetPolicy.Disk?, root: Bool = true, write: Bool = true,
               protected: Set<String> = ["disk0"], image: String? = nil, save: String? = nil) -> String? {
        TargetPolicy.refusal(job: j, disk: d, forWriting: write, isRoot: root, protectedDisks: protected,
                             imageDisk: image, saveDisk: save)?.description
    }

    @Test func acceptsTheSelectedUSBDrive() {
        #expect(check(job(), usbStick()) == nil)
        // An internal card reader holds removable media
        var card = usbStick(); card.isInternal = true
        #expect(check(job(), card) == nil)
    }

    @Test func refusesEverythingElse() {
        for bad in ["disk9s1", "disk", "../disk9", "rdisk9", "disk9 ", "/dev/disk9", "disk-1"] {
            #expect(check(job(bad), usbStick())?.contains("not a whole disk name") == true)
        }
        #expect(check(job(), nil)?.contains("not found") == true)
        var d = usbStick(); d.whole = false
        #expect(check(job(), d)?.contains("whole physical") == true)
        d = usbStick(); d.synthesized = true
        #expect(check(job(), d)?.contains("whole physical") == true)
        d = usbStick(); d.size += 512
        #expect(check(job(), d)?.contains("not the drive that was selected") == true)
        d = usbStick(); d.mediaName = "Other"
        #expect(check(job(), d)?.contains("not the drive that was selected") == true)
        #expect(check(job("disk0"), usbStick())?.contains("system disk") == true)
        d = usbStick(); d.isInternal = true; d.removable = false
        #expect(check(job(), d)?.contains("internal") == true)
        d = usbStick(); d.writable = false
        #expect(check(job(), d)?.contains("write protected") == true)
        #expect(check(job(), d, write: false) == nil)                     // Save to image only reads
        #expect(check(job(), usbStick(), image: "disk9")?.contains("image is on the target") == true)
        #expect(check(job(), usbStick(), write: false, save: "disk9")?.contains("saved on the drive") == true)
        #expect(check(job(), usbStick(), root: false)?.contains("needs root") == true)
    }

    /// allowVirtual only admits disk images (without root, for tests); it never lifts another check.
    @Test func allowVirtualIsOnlyForDiskImages() {
        var img = usbStick(); img.isVirtual = true
        img.imageFile = "/Users/u/stick.img"; img.imageFileDisk = "disk0"
        #expect(check(job(), img)?.contains("disk images") == true)
        #expect(check(job(virtual: true), img, root: false) == nil)
        #expect(check(job(virtual: true), img, root: true) == nil)      // release builds: the root helper
        #expect(check(job(virtual: true), usbStick(), root: false)?.contains("needs root") == true)
        #expect(check(job("disk0", virtual: true), img, root: false)?.contains("system disk") == true)
        var internalImg = img; internalImg.isInternal = true; internalImg.removable = false
        #expect(check(job(virtual: true), internalImg, root: false)?.contains("internal") == true)
        var changed = img; changed.mediaName = "x"
        #expect(check(job(virtual: true), changed, root: false)?.contains("not the drive") == true)
        #expect(TargetPolicy.refusal(job: job(), disk: usbStick(), forWriting: true, isRoot: true, protectedDisks: [],
                                     imageDisk: nil, saveDisk: nil) == nil)
    }

    /// A disk image target (Rufus' VHDs): never one that is backed by the selected or the saved image, by a file on
    /// itself, or of unknown origin; and no drive that holds the file of an attached disk image.
    @Test func diskImageTargets() {
        var img = usbStick(); img.isVirtual = true
        img.imageFile = "/Users/u/stick.img"; img.imageFileDisk = "disk0"
        func refusal(_ j: FormatJob, _ d: TargetPolicy.Disk, holders: Set<String> = []) -> String? {
            TargetPolicy.refusal(job: j, disk: d, forWriting: true, isRoot: true, protectedDisks: ["disk0s9"],
                                 imageDisk: "disk0", saveDisk: nil, imageHolders: holders, sameFile: { $0 == $1 })?.description
        }
        #expect(refusal(job(virtual: true), img) == nil)
        var j = job(virtual: true); j.imagePath = "/Users/u/stick.img"
        #expect(refusal(j, img)?.contains("is the selected image") == true)
        j = job(virtual: true); j.saveImagePath = "/Users/u/stick.img"
        #expect(refusal(j, img)?.contains("saved over") == true)
        var unknown = img; unknown.imageFile = nil
        #expect(refusal(job(virtual: true), unknown)?.contains("was not found") == true)
        var loop = img; loop.imageFileDisk = "disk9"
        #expect(refusal(job(virtual: true), loop)?.contains("on the drive itself") == true)
        // A USB drive holding the file of an attached disk image (the DMG MacRufus runs from, say)
        #expect(refusal(job(), usbStick(), holders: ["disk9"])?.contains("attached disk image") == true)
        #expect(refusal(job(virtual: true), img, holders: ["disk0", "disk7"]) == nil)
        // Every other check still applies
        #expect(refusal(job("disk0s9", virtual: true), img)?.contains("whole disk name") == true)
        var ro = img; ro.writable = false
        #expect(refusal(job(virtual: true), ro)?.contains("write protected") == true)
        var swapped = img; swapped.registryID = 5
        var k = job(virtual: true); k.device.registryID = 4
        #expect(refusal(k, swapped)?.contains("not the drive that was selected") == true)
        #expect(TargetPolicy.refusal(job: job(virtual: true), disk: img, forWriting: true, isRoot: true,
                                     protectedDisks: ["disk9"], imageDisk: nil, saveDisk: nil)?.description
                .contains("system disk") == true)
    }

    /// The registry entry captured with the device list: a drive plugged in again (same size, name and diskN) has
    /// another one and is refused; a job without one (scripts) falls back to size and name.
    @Test func registryIDMustMatchWhenKnown() {
        var j = job()
        j.device.registryID = 0x1000_0123
        var d = usbStick(); d.registryID = 0x1000_0123
        #expect(TargetPolicy.refusal(job: j, disk: d, forWriting: true, isRoot: true, protectedDisks: [],
                                     imageDisk: nil, saveDisk: nil) == nil)
        d.registryID = 0x1000_0456
        #expect(TargetPolicy.refusal(job: j, disk: d, forWriting: true, isRoot: true, protectedDisks: [],
                                     imageDisk: nil, saveDisk: nil)?.status == RufusError.rufus(RufusError.openFailed))
        #expect(TargetPolicy.refusal(job: job(), disk: d, forWriting: true, isRoot: true, protectedDisks: [],
                                     imageDisk: nil, saveDisk: nil) == nil)
    }

    /// Every open of a node by name after TargetCheck: same whole disk, partitions where the plan put them.
    @Test func nodesAreCheckedBeforeEachOpen() {
        var n = TargetPolicy.Node()
        n.wholeRegistryID = 7; n.offset = 1 * MB; n.size = 100 * MB; n.device = 0x1000_0004
        let plan = (offset: 1 * MB, size: 100 * MB)
        #expect(TargetPolicy.nodeMismatch(n, bsd: "disk9s1", expected: 7, planned: plan) == nil)
        #expect(TargetPolicy.nodeMismatch(n, bsd: "disk9s1", expected: 7, planned: nil, opened: 0x1000_0004) == nil)
        // Gone: ERROR_DEVICE_NOT_CONNECTED
        #expect(TargetPolicy.nodeMismatch(nil, bsd: "disk9s1", expected: 7, planned: plan)?.status
                == RufusError.rufus(RufusError.deviceNotConnected))
        // Another drive under the same name
        #expect(TargetPolicy.nodeMismatch(n, bsd: "disk9s1", expected: 8, planned: plan)?.status
                == RufusError.rufus(RufusError.openFailed))
        // A partition that is not the planned one
        var moved = n; moved.offset = 2 * MB
        #expect(TargetPolicy.nodeMismatch(moved, bsd: "disk9s1", expected: 7, planned: plan) != nil)
        var shorter = n; shorter.size = 50 * MB
        #expect(TargetPolicy.nodeMismatch(shorter, bsd: "disk9s1", expected: 7, planned: plan) != nil)
        // The whole disk is never compared with a partition plan
        var whole = n; whole.whole = true; whole.offset = 0
        #expect(TargetPolicy.nodeMismatch(whole, bsd: "disk9", expected: 7, planned: plan) == nil)
        // The descriptor opened is not the node checked
        #expect(TargetPolicy.nodeMismatch(n, bsd: "disk9s1", expected: 7, planned: nil, opened: 0x1000_0005) != nil)
        #expect(Localization(file: LocalizationTests.file, code: "en-US")
                    .strError(RufusError.rufus(RufusError.deviceNotConnected)).hasSuffix("The device is not connected."))
    }

    @Test func verifyProgressIsLocalized() {
        let en = Localization(file: LocalizationTests.file, code: "en-US")
        #expect(en.render(id: "macrufus:verifying", args: ["42.0%"]) == "Verifying: 42.0%")
    }
}

/// The production entry (`macrufus-helper --pipe`) on attached sparse disk images, as the GUI runs it. Skipped when
/// the helper has not been built next to the tests; a disk image that cannot be attached fails the test.
@Suite(.serialized) struct HelperEntryTests {
    final class Marker {}
    /// The helper built with the tests: next to the test bundle (`swift test` builds every target).
    static var helper: String? {
        let p = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("macrufus-helper").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    struct Image {
        let file: String, disk: String, size: UInt64, mediaName: String
        func eject() {
            _ = try? HelperEntryTests.run("/usr/sbin/diskutil", ["eject", disk])
            try? FileManager.default.removeItem(atPath: file)
        }
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String], input: Data? = nil, env: [String: String] = [:]) throws -> (Int32, Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if !env.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = inp
        try p.run()
        if let input { inp.fileHandleForWriting.write(input) }
        try inp.fileHandleForWriting.close()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, d)
    }

    static func attach(mb: Int) throws -> Image {
        let file = NSTemporaryDirectory() + "macrufus-test-\(UUID().uuidString.prefix(8)).img"
        let fd = open(file, O_RDWR | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0, ftruncate(fd, off_t(mb) * 1024 * 1024) == 0 else { throw POSIXError(.EIO) }
        close(fd)
        let (st, out) = try run("/usr/sbin/diskutil", ["image", "attach", "--noMount", file])
        let disk = String(decoding: out, as: UTF8.self).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard st == 0, disk.hasPrefix("/dev/disk") else { try? FileManager.default.removeItem(atPath: file); throw POSIXError(.ENODEV) }
        let bsd = String(disk.dropFirst(5))
        let (_, plist) = try run("/usr/sbin/diskutil", ["info", "-plist", bsd])
        let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] ?? [:]
        let img = Image(file: file, disk: bsd, size: (info["TotalSize"] as? NSNumber)?.uint64Value ?? 0,
                        mediaName: info["IORegistryEntryName"] as? String ?? "")
        guard (info["VirtualOrPhysical"] as? String) == "Virtual" || (info["Virtual"] as? Bool) == true
                || (info["BusProtocol"] as? String) == "Disk Image" else { img.eject(); throw POSIXError(.ENODEV) }
        return img
    }

    static func messages(_ d: Data) -> [HelperMessage] {
        String(decoding: d, as: UTF8.self).split(separator: "\n").compactMap {
            try? JSONDecoder().decode(HelperMessage.self, from: Data($0.utf8))
        }
    }

    static func rawData(_ disk: String, _ count: Int) -> Data? {
        guard let h = FileHandle(forReadingAtPath: "/dev/r" + disk) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: count)
    }

    static func pattern(_ n: Int, seed: UInt32) -> Data {
        var x = seed
        return Data((0..<n).map { _ in x = x &* 1_103_515_245 &+ 12345; return UInt8(truncatingIfNeeded: x >> 16) })
    }

    /// An attached disk image as seen by the device list and by the helper: its file, attached by this user (so it
    /// is listed), and a helper job that would write the image onto itself is refused before any I/O.
    @Test(.enabled(if: helper != nil)) func diskImageBackingFile() throws {
        let img = try HelperEntryTests.attach(mb: 16)
        defer { img.eject() }
        let b = try #require(DiskImageBacking.of(bsd: img.disk))
        #expect(b.path.map { DiskImageBacking.sameFile($0, img.file) } == true)
        #expect(b.ownerUID == Int(getuid()) && !b.attachedBySystem)
        let probed = try #require(RufusDevices.probe().first { $0.bsdName == img.disk })
        #expect(probed.isVHD && !probed.isSystemImage)
        #expect(DiskImageBacking.disksHoldingAttachedImages().contains(DiskImageBacking.wholeDisk(holding: img.file) ?? "?"))
        let before = HelperEntryTests.rawData(img.disk, 4096)
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .image
        job.imagePath = img.file
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (_, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        let m = HelperEntryTests.messages(o)
        #expect(m.contains { ($0.msg ?? "").contains("this disk image is the selected image") })
        #expect(m.last?.t == .done && m.last?.code != 0)
        #expect(HelperEntryTests.rawData(img.disk, 4096) == before)
    }

    /// Save to image only reads the drive: before the fix the production entry ran FormatThread on it.
    @Test(.enabled(if: helper != nil)) func saveImageNeverFormats() throws {
        let img = try HelperEntryTests.attach(mb: 16)
        defer { img.eject() }
        let size = Int(img.size)
        let content = HelperEntryTests.pattern(size, seed: 7)
        let w = FileHandle(forWritingAtPath: "/dev/r" + img.disk)!
        try w.write(contentsOf: content); try w.close()
        let out = NSTemporaryDirectory() + "macrufus-test-\(UUID().uuidString.prefix(8)).vhd"
        defer { try? FileManager.default.removeItem(atPath: out) }
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .nonBootable           // what a format job would do to the drive
        job.saveImagePath = out
        job.saveImageType = .vhd
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        let m = HelperEntryTests.messages(o)
        #expect(st == 0)
        #expect(m.last?.t == .done && m.last?.code == 0)
        #expect(m.contains { $0.msg == "Save to image operation started" })
        #expect(!m.contains { ($0.msg ?? "").contains("Zeroed") || ($0.msg ?? "").contains("Formatting") })
        #expect(HelperEntryTests.rawData(img.disk, size) == content)          // the source survived
        let vhd = try Data(contentsOf: URL(fileURLWithPath: out))
        #expect(vhd.count == size + 512)
        #expect(vhd.prefix(size) == content)                                   // the image holds the drive
        #expect(vhd.suffix(512).prefix(8) == Data("conectix".utf8))
    }

    /// DD image write with verify-after-write (job.verify): the data is read back and compared.
    @Test(.enabled(if: helper != nil)) func ddWriteIsVerified() throws {
        let img = try HelperEntryTests.attach(mb: 16)
        defer { img.eject() }
        let src = NSTemporaryDirectory() + "macrufus-test-\(UUID().uuidString.prefix(8)).img"
        defer { try? FileManager.default.removeItem(atPath: src) }
        let content = HelperEntryTests.pattern(3 * 1024 * 1024 + 1000, seed: 3)   // not a whole number of sectors
        try content.write(to: URL(fileURLWithPath: src))
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .image
        job.writeAsImage = true
        job.imagePath = src
        var r = ImgReport(); r.isBootableImg = 1; r.imageSize = UInt64(content.count)
        job.imgReport = r
        job.verify = true
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        let m = HelperEntryTests.messages(o)
        #expect(st == 0)
        #expect(m.last?.code == 0)
        #expect(m.contains { $0.msg == "Verifying written data:" })
        #expect(m.contains { ($0.msg ?? "").hasPrefix("Verification completed:") })
        #expect(m.contains { $0.t == .progressInfo && $0.id == "macrufus:verifying" })
        let back = HelperEntryTests.rawData(img.disk, (content.count + 511) / 512 * 512)   // raw reads: whole sectors
        #expect(back?.prefix(content.count) == content)
    }

    /// The job's units reach the helper's log: format.c:739 (FALSE) in them, drive.c:2463 (TRUE) in English.
    @Test(.enabled(if: helper != nil)) func logLinesUseTheJobUnits() throws {
        let img = try HelperEntryTests.attach(mb: 16)
        defer { img.eject() }
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .nonBootable
        job.fileSystem = .fat16
        job.sizeUnits = SizeUnits(units: ["b_", "KB_", "MB_", "GB_", "TB_", "PB_"], rtl: true)
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        let m = HelperEntryTests.messages(o)
        #expect(st == 0)
        #expect(m.contains { $0.msg == "Zeroed \u{200E}8\u{200E} MB_ at the top of the drive" })
        #expect(m.contains { ($0.msg ?? "").hasPrefix("● Creating Main Data Partition") && ($0.msg ?? "").hasSuffix(" MB)") })
        #expect(!m.contains { ($0.msg ?? "").hasPrefix("● Creating") && ($0.msg ?? "").contains("MB_") })
    }

    /// The GUI dies mid-write: the helper used to die of an uncaught NSFileHandleOperationException (SIGABRT, no
    /// cleanup). Now its messages stop, the job is cancelled, and it exits through the cancel path. With only the
    /// GUI's write side shut, the cancel code still arrives.
    @Test(.enabled(if: helper != nil), arguments: [false, true]) func guiDeathCancels(halfClose: Bool) throws {
        let img = try HelperEntryTests.attach(mb: 1024)
        defer { img.eject() }
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size, mediaName: img.mediaName))
        job.allowVirtual = true
        job.zeroDrive = true
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        var sv: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        _ = setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let gui = FileHandle(fileDescriptor: sv[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: sv[1], closeOnDealloc: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: HelperEntryTests.helper!)
        p.arguments = ["--pipe"]
        p.standardInput = child; p.standardOutput = child; p.standardError = child
        try p.run()
        try child.close()
        #expect(HelperMessageWriter.writeAll(sv[0], line))
        var stream = HelperMessageStream()
        var seen: [HelperMessage] = []
        var buf = [UInt8](repeating: 0, count: 4096)
        // Until the zeroing has started (its progress), at most 30 s
        for _ in 0..<300 where !seen.contains(where: { $0.t == .progressInfo }) {
            let n = read(sv[0], &buf, buf.count)
            if n <= 0 { break }
            seen += stream.feed(Data(buf[0..<n]))
        }
        #expect(seen.contains { $0.t == .progressInfo })
        if halfClose {
            shutdown(sv[0], SHUT_WR)
            while true {
                let n = read(sv[0], &buf, buf.count)
                if n <= 0 { break }
                seen += stream.feed(Data(buf[0..<n]))
            }
            #expect(seen.last?.t == .done && seen.last?.code == RufusError.rufus(RufusError.cancelled))
        }
        try gui.close()
        for _ in 0..<300 where p.isRunning { usleep(100_000) }
        #expect(!p.isRunning)
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        #expect(p.terminationReason == .exit && p.terminationStatus == 1)
    }

    /// The selected drive is replaced by another of the same size and name, which macOS gives the same diskN (a
    /// stick swapped while the administrator prompt is up): the registry entry captured with the device list differs,
    /// and the helper refuses it before any write.
    @Test(.enabled(if: helper != nil)) func replacedDriveIsRefused() throws {
        let a = try HelperEntryTests.attach(mb: 16)
        let idA = RufusDevices.node(bsd: a.disk)?.wholeRegistryID
        a.eject()
        #expect(idA != nil && idA != 0)
        let b = try HelperEntryTests.attach(mb: 16)
        defer { b.eject() }
        #expect(RufusDevices.node(bsd: b.disk)?.wholeRegistryID != idA)
        let content = HelperEntryTests.pattern(1024 * 1024, seed: 9)
        let w = FileHandle(forWritingAtPath: "/dev/r" + b.disk)!
        try w.write(contentsOf: content); try w.close()
        // A's identity, under B's name (the same name when macOS reused it, which it usually does)
        var job = FormatJob(device: DeviceIdentity(bsdName: b.disk, size: b.size, mediaName: b.mediaName, registryID: idA))
        job.fileSystem = .fat16
        job.allowVirtual = true
        job.bootType = .nonBootable
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        let m = HelperEntryTests.messages(o)
        #expect(st == 1)
        #expect(m.last?.code == RufusError.rufus(RufusError.openFailed))
        #expect(m.contains { ($0.msg ?? "").hasPrefix("Refusing to use \(b.disk)") })
        #expect(HelperEntryTests.rawData(b.disk, content.count) == content)
        // With B's own identity the same job runs
        job.device.registryID = RufusDevices.node(bsd: b.disk)?.wholeRegistryID
        line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st2, o2) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        #expect(st2 == 0 && HelperEntryTests.messages(o2).last?.code == 0)
    }

    /// A target that is not the selected drive is refused before any I/O.
    @Test(.enabled(if: helper != nil)) func changedDriveIsRefused() throws {
        let img = try HelperEntryTests.attach(mb: 16)
        defer { img.eject() }
        let content = HelperEntryTests.pattern(1024 * 1024, seed: 5)
        let w = FileHandle(forWritingAtPath: "/dev/r" + img.disk)!
        try w.write(contentsOf: content); try w.close()
        var job = FormatJob(device: DeviceIdentity(bsdName: img.disk, size: img.size + 512, mediaName: img.mediaName))
        job.allowVirtual = true
        job.bootType = .nonBootable
        var line = try JSONEncoder().encode(job); line.append(0x0A)
        let (st, o) = try HelperEntryTests.run(HelperEntryTests.helper!, ["--pipe"], input: line)
        #expect(st == 1)
        #expect(HelperEntryTests.messages(o).last?.code == RufusError.rufus(RufusError.openFailed))
        #expect(HelperEntryTests.rawData(img.disk, content.count) == content)
    }
}

/// HelperTemp's directories (macrufus-helper.<pid>.XXXXXX): which ones a new helper removes at start.
@Suite struct HelperTempPolicyTests {
    @Test func names() {
        #expect(HelperTempPolicy.template(pid: 4321) == "/private/tmp/macrufus-helper.4321.XXXXXX")
        #expect(HelperTempPolicy.pid(inName: "macrufus-helper.4321.aB3xY9") == 4321)
        #expect(HelperTempPolicy.pid(inName: "macrufus-helper.1.000000") == 1)
        // The old name without a pid, other names, and anything that is not exactly <digits>.<6 alphanumerics>
        for n in ["macrufus-helper.aB3xY9", "macrufus-helper..aB3xY9", "macrufus-helper.4321.", "macrufus-helper.4321.abc",
                  "macrufus-helper.4321.aB3xY9Z", "macrufus-helper.4321.aB3xY9.x", "macrufus-helper.-12.aB3xY9",
                  "macrufus-helper.0.aB3xY9", "macrufus-helper.12a.aB3xY9", "macrufus-helper.12.aB/xY9",
                  "macrufus-helper.12.aB3xé9", "macrufus-helper.99999999999.aB3xY9", "macrufus-4321.aB3xY9",
                  "xmacrufus-helper.4321.aB3xY9", ""] {
            #expect(HelperTempPolicy.pid(inName: n) == nil, "\(n)")
        }
    }

    @Test func staleDecision() {
        let dir = S_IFDIR | 0o700
        func stale(_ name: String = "macrufus-helper.500.abcdef", mode: mode_t = S_IFDIR | 0o700, uid: uid_t = 0,
                   me: pid_t = 600, owner: uid_t = 0, running: Set<pid_t> = []) -> Bool {
            HelperTempPolicy.isStale(name: name, mode: mode, uid: uid, me: me, owner: owner, isRunning: { running.contains($0) })
        }
        #expect(stale())
        #expect(!stale(running: [500]))                         // its helper still runs
        #expect(!stale(me: 500))                                 // our own directory
        #expect(!stale("macrufus-helper.abcdef"))                // no pid: cannot tell
        #expect(!stale(mode: S_IFLNK | 0o700))                   // a symbolic link is never followed
        #expect(!stale(mode: S_IFREG | 0o700))
        #expect(!stale(mode: S_IFDIR | 0o755))                   // not as mkdtemp() made it
        #expect(!stale(mode: S_IFDIR | 0o1700))
        #expect(!stale(uid: 501))                                // a user's directory, for a root helper
        #expect(stale(mode: dir, uid: 501, owner: 501))          // test mode: the helper runs as the user
        // The real liveness check: this process runs, a pid beyond the system's limit does not
        #expect(HelperTempPolicy.isRunning(getpid()))
        #expect(HelperTempPolicy.isRunning(1))                   // launchd, another user (EPERM)
        #expect(!HelperTempPolicy.isRunning(99_999_999))
    }
}
