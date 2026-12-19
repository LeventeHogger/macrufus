import Foundation
import Testing
@testable import RufusCore

/// Behaviour that was compared with the Rufus sources line by line, and differed
@Suite struct RufusParityTests {
    static let en = DevicesTests.en

    // GetDrivePartitionData() leaves Rufus' own extra partitions, the MSR and the ESP out of nPartitions
    // (drive.c:2039-2041, 2075-2078), so that re-flashing a Rufus drive gets no "multiple partitions" warning
    @Test func countedPartitions() {
        #expect(RufusDevices.isCounted(content: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", mediaName: "Main Data Partition", volumeName: "WIN"))
        #expect(!RufusDevices.isCounted(content: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7", mediaName: "UEFI:NTFS", volumeName: "UEFI_NTFS"))
        #expect(!RufusDevices.isCounted(content: "E3C9E316-0B5C-4DB8-817D-F92DF00215AE", mediaName: "", volumeName: ""))
        #expect(!RufusDevices.isCounted(content: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", mediaName: "EFI System Partition", volumeName: "EFI"))
        #expect(!RufusDevices.isCounted(content: "0xEA", mediaName: "", volumeName: ""))
        #expect(!RufusDevices.isCounted(content: "0xEF", mediaName: "", volumeName: "UEFI_NTFS"))
        #expect(RufusDevices.isCounted(content: "0xEF", mediaName: "", volumeName: "EFI"))
        #expect(RufusDevices.isCounted(content: "Windows_NTFS", mediaName: "", volumeName: "UEFI_NTFS"))
        var main = DevicesTests.vol("disk4s1", "WIN", fs: "NTFS"), extra = DevicesTests.vol("disk4s2", "UEFI_NTFS", fs: "FAT")
        extra.counted = false; extra.isUEFINTFS = true
        main.autorunLabel = "Windows 11"
        let d = RufusDevices.build([DevicesTests.usb(4, size: 16_008_609_792, parts: [main, extra])], options: DeviceListOptions(), loc: Self.en)
        #expect(d.first?.selectedDriveInfo.nPartitions == 1)
        // GetDriveLabel() reads the autorun.inf of the first letter, however many volumes are mounted
        #expect(d.first?.label == "Windows 11")
        #expect(d.first?.displayName == "Windows 11 (disk4s1) [16 GB]")
        // A drive whose only mounted volume is UEFI:NTFS: not "(Disk N)", its letters are just removed
        var only = extra; only.volumeName = "UEFI_NTFS"
        let u = RufusDevices.build([DevicesTests.usb(5, size: 16_008_609_792, parts: [only])], options: DeviceListOptions(), loc: Self.en)
        #expect(u.first?.displayName == "UEFI_NTFS [16 GB]")
    }

    // The log lines of GetDevices() (dev.c:944-1127), and the IgnoreUsb01…08 settings
    @Test func deviceListLog() {
        var o = DeviceListOptions()
        var lines: [String] = []
        let stick = DevicesTests.usb(4, size: 16_008_609_792, parts: [DevicesTests.vol("disk4s1", "K")])
        let hdd = DevicesTests.usb(5, size: 2_000_398_934_016, vid: 0x1058, pid: 0x25A2, vendor: "WD", model: "Elements 25A2", removable: false)
        let tiny = DevicesTests.usb(6, size: 4 << 20)
        let empty = DevicesTests.usb(7, size: 0)
        let list = RufusDevices.build([stick, hdd, tiny, empty], options: o, loc: Self.en) { lines.append($0) }
        #expect(list.map(\.bsdName) == ["disk4"])
        #expect(lines.contains("Found USB device 'SanDisk Ultra USB Device' (0781:5581)") || lines.contains { $0.hasPrefix("Found USB device '") && $0.hasSuffix("(0781:5581)") })
        #expect(lines.contains { $0.hasPrefix("Device eliminated because it was detected as a Hard Drive or SSD (score ") })
        #expect(lines.contains("NOTE: You can enable the listing of Hard Drives under 'advanced drive properties'"))
        #expect(lines.contains("Device eliminated because it is smaller than 8 MB"))
        #expect(lines.contains("Device eliminated because it appears to contain no media"))
        o.ignoreVidPid = [0, 0x0781_5581]
        lines = []
        #expect(RufusDevices.build([stick], options: o, loc: Self.en) { lines.append($0) }.isEmpty)
        #expect(lines.count == 1 && lines[0].hasPrefix("Ignoring '") && lines[0].hasSuffix("(0781:5581), per user settings"))
        // The drive description of a selected drive
        #expect(list[0].partitionDataLog(loc: Self.en) == ["Disk type: Removable, Disk size: 14.9 GB, Sector size: 512 bytes",
                                                          "Partition type: MBR, NB Partitions: 1"])
    }

    // AnalyzeMBR() (drive.c:1444-1466) with ms-sys' tests
    @Test func analyzeMBR() throws {
        let dir = try Fixture.scratch()
        defer { Fixture.remove(dir) }
        func analyze(_ sector: [UInt8]) throws -> (Bool, [String]) {
            let u = dir.appendingPathComponent("mbr.bin")
            try Data(sector).write(to: u)
            let fh = try FileHandle(forReadingFrom: u)
            defer { try? fh.close() }
            var lines: [String] = []
            let r = RufusMBRAnalysis.analyze(fd: fh.fileDescriptor, sectorSize: 512, targetName: "  Image") { lines.append($0) }
            return (r, lines)
        }
        var s = [UInt8](repeating: 0, count: 512)
        #expect(try analyze(s) == (false, ["  Image does not have a Boot Marker"]))
        s[510] = 0x55; s[511] = 0xAA
        #expect(try analyze(s) == (true, ["  Image has a Zeroed Master Boot Record"]))
        s[0] = 0xEB; s[1] = 0x3C; s[100] = 0x12
        #expect(try analyze(s) == (true, ["  Image has an unknown Master Boot Record"]))
        #expect(try analyze([1, 2, 3]) == (false, ["  Image does not have a Boot Marker"]))
    }

    // Helper messages: a message nested in another (MSG_012 with MSG_011), numbers for %X, English for the log
    @Test func helperMessageRendering() {
        let loc = Self.en
        #expect(loc.render(id: "MSG_012", args: ["@MSG_011|3|1|0|2", "/Users/x/rufus.log"])
                == "Check completed: 3 bad block(s) found\n  1 read error(s)\n  0 write error(s)\n  2 corruption error(s)\n"
                + "A more detailed report can be found in:\n/Users/x/rufus.log")
        #expect(loc.render(id: "MSG_237", args: ["85"]) == "Bad Blocks: Testing with pattern 0x55")
        // The bad blocks log file gets MSG_011 in the UI language: the helper formats the text of the job, which
        // may be anything
        let hu11 = Localization(file: LocalizationTests.file, code: "hu-HU").format(11) ?? ""
        #expect(hu11 != loc.format(11) && CFormat.format(hu11, [.i(3), .i(1), .i(0), .i(2)]).contains("3"))
        #expect(CFormat.format("%s %d %5$s %n %*d %", []).isEmpty == false)
        let hu = Localization(file: LocalizationTests.file, code: "hu-HU")
        #expect(hu.renderEnglish(id: "MSG_225", args: []) == "Requesting disk access...")
        #expect(hu.renderEnglish(id: "MSG_238", args: ["MBR"]) == "Partitioning (MBR)...")
        #expect(hu.render(id: "MSG_225", args: []) != "Requesting disk access...")
    }

    // Abort/Retry/Ignore come from the system's UI language, not from the language Rufus is set to (stdlg.c:676-682)
    @Test func abortRetryIgnoreLanguage() {
        #expect(MacRufusStrings.abortRetryIgnoreLabels(systemLanguage: "en-US") == ("Abort", "Retry", "Ignore"))
        #expect(MacRufusStrings.abortRetryIgnoreLabels(systemLanguage: "hu-HU") == MacRufusStrings.abortRetryIgnore["hu-HU"]!)
        #expect(MacRufusStrings.abortRetryIgnoreLabels(systemLanguage: "xx-XX") == ("Abort", "Retry", "Ignore"))
    }

    // rufus.c:1991: Alt-S turns off the 64 KB cluster check of MS-DOS too
    @Test func msdosClusterCheckFollowsSizeCheck() {
        final class UI: BootCheckUI {
            var prompts: [String] = []
            func notification(buttons: String, icon: String, titleID: String, titleArgs: [String], textID: String, textArgs: [String]) -> String {
                prompts.append(textID); return "ok"
            }
            func printInfo(_ id: String, _ args: [String]) {}
            func log(_ s: String) {}
            func download(_ url: String, userAgent: String?, progress: Bool) -> (status: Int, data: Data?) { (404, nil) }
        }
        var j = FormatJob(device: DeviceIdentity(bsdName: "disk9", size: 8 * GB, mediaName: "x"))
        j.bootType = .msdos
        j.clusterSize = 65536
        let ui = UI()
        #expect(BootDownloads.check(job: j, downloadDir: NSTemporaryDirectory(), ui: ui) == .cancel)
        #expect(ui.prompts == ["MSG_110"])
        let ui2 = UI()
        _ = BootDownloads.check(job: j, downloadDir: NSTemporaryDirectory(), sizeCheck: false, ui: ui2)
        #expect(!ui2.prompts.contains("MSG_110"))
    }

    // parser.c: replace_char() replaces every byte; get_token_data_buffer()'s unsigned curly_count wraps
    @Test func parserDetails() {
        #expect(RufusParser.replaceChar("A \u{0301}B C", " ", "\\x20") == "A\\x20\u{0301}B\\x20C")
        // MachineToArch() knows IMAGE_FILE_MACHINE_ARM alone (rufus.c:1181-1203)
        func pe(_ machine: UInt16) -> Data {
            var b = [UInt8](repeating: 0, count: 0x100)
            b[0] = 0x4D; b[1] = 0x5A; b[0x3C] = 0x40; b[0x40] = 0x50; b[0x41] = 0x45
            b[0x44] = UInt8(machine & 0xFF); b[0x45] = UInt8(machine >> 8)
            return Data(b)
        }
        #expect(RufusImageScan.peArch(pe(0x01C0)) == 3 && RufusImageScan.peArch(pe(0x01C2)) == 0 && RufusImageScan.peArch(pe(0x8664)) == 2)
    }

    // CreateUnattendXml(arch, i | UNATTEND_WINDOWS_TO_GO) (rufus.c:1682): an answer file even with no option
    @Test func windowsToGoAnswerFileWithoutOptions() {
        #expect(Unattend.create(arch: 2, flags: [], username: "", editionIndex: 1, uiLanguage: { "en-US" }, locale: nil) == nil)
        let xml = Unattend.create(arch: 2, flags: WUE(rawValue: 0x10000), username: "", editionIndex: 1, uiLanguage: { "en-US" }, locale: nil)
        #expect(xml?.contains("<unattend xmlns=\"urn:schemas-microsoft-com:unattend\">") == true)
        #expect(xml?.contains("<settings") == false)
    }
}
