import Foundation
import Testing
@testable import RufusCore

/// rufus.c getopt_long("ghxf:i:l:w:z:") and PrintUsage()
@Suite struct CommandLineTests {
    static func parse(_ args: String..., files: [String: Bool] = ["/img/win.iso": false, "/img": true]) -> RufusCommandLine {
        RufusCommandLine.parse(["MacRufus"] + args, cwd: "/img") { files[$0] }
    }

    @Test func options() {
        var c = Self.parse("-x", "-g", "-i", "win.iso", "-l", "de-DE", "-f", "ntfs", "-w", "150")
        #expect(c.extraDevices && c.gui && !c.help && !c.listParams)
        #expect(c.imagePath == "/img/win.iso" && c.missingImage == nil)
        #expect(c.localeName == "de-DE" && c.lcid == nil)
        #expect(c.preselectedFS == FileSystemType.ntfs.rawValue)
        #expect(c.waitForMutex == 150)
        // Long forms, attached arguments, clusters, prefixes of long options
        c = Self.parse("--extra-devs", "--iso=/img/win.iso", "--locale", "0x040E", "-fexFAT", "--wa=30", "-xg")
        // Only a separate "-g" or "--gui" disables the hogger (rufus.c:3539-3541): not one in a cluster
        #expect(c.extraDevices && !c.gui && !c.listParams && c.imagePath == "/img/win.iso")
        #expect(c.lcid == 0x040E && c.localeName == nil)
        #expect(c.preselectedFS == FileSystemType.exfat.rawValue && c.waitForMutex == 30)
        // Numbers: FS index (strtol base 0), LCID in decimal
        #expect(Self.parse("-f", "2").preselectedFS == 2)
        #expect(Self.parse("-f", "9").preselectedFS == RufusConst.fsUnknown)          // >= FS_MAX
        #expect(Self.parse("-f", "zfs").preselectedFS == RufusConst.fsUnknown)
        #expect(Self.parse("-l", "1038").lcid == 1038)
        #expect(Self.parse("-z", "a00").forcedWindowsVersion == 0xA00)
        #expect(Self.parse("/W").waitForMutex == 150)
        #expect(Self.parse("-h").help && Self.parse("--help").help)
    }

    /// "Could not find image": a missing path, or a directory
    @Test func missingImage() {
        #expect(Self.parse("-i", "nope.iso").missingImage == "/img/nope.iso")
        #expect(Self.parse("-i", "/img").imagePath == nil && Self.parse("-i", "/img").missingImage == "/img")
        #expect(Self.parse("-i", "../img/./win.iso").imagePath == "/img/win.iso")
    }

    /// An unknown option makes Rufus log the arguments; Cocoa's and the setting overrides are left alone
    @Test func unknownAndCocoaArguments() {
        let c = Self.parse("-q", "-Locale", "hu-HU", "-NSDocumentRevisionsDebugMode", "YES", "-psn_0_1234")
        #expect(c.listParams && c.localeName == nil)
        #expect(!Self.parse("-Locale", "hu-HU", "-DarkMode", "1", "-AppleLanguages", "(hu)").listParams)
        #expect(Self.parse("--isoo=x").listParams && Self.parse("-i").listParams && Self.parse("--gui=1").listParams)
        #expect(Self.parse("file.iso").arguments == ["file.iso"] && !Self.parse("file.iso").listParams)
    }

    @Test func usage() {
        let u = RufusCommandLine.usage()
        #expect(u.contains("Usage: MacRufus [-x] [-g] [-h] [-f FILESYSTEM] [-i PATH] [-l LOCALE] [-w TIMEOUT]"))
        #expect(u.contains("  -i PATH, --iso=PATH\n     Select the ISO image pointed by PATH to be used on startup"))
    }

    /// The start-up locale: the saved setting, else -l by name, else -l's LCID or the system's (rufus.c:3672-3676,
    /// 3754-3756)
    @Test func startupLocale() {
        let f = LocalizationTests.file
        #expect(Localization.initialLocale(file: f, saved: "", commandLineName: "hu-HU", preferredLanguages: ["en-US"]) == "hu-HU")
        #expect(Localization.initialLocale(file: f, saved: "de-DE", commandLineName: "hu-HU", preferredLanguages: ["en-US"]) == "de-DE")
        #expect(Localization.initialLocale(file: f, saved: "", commandLineLCID: 0x040E, preferredLanguages: ["en-US"]) == "hu-HU")
        #expect(Localization.initialLocale(file: f, saved: "", commandLineName: "xx-XX", preferredLanguages: ["hu-HU"]) == "en-US")
        #expect(Localization.initialLocale(file: f, saved: "", preferredLanguages: ["hu-HU"]) == "hu-HU")
    }
}
