import Foundation
import Testing
@testable import RufusCore

@Suite struct SettingsTests {
    @Test func wueMaskRestoreDropsSModeAndSilent() {
        let suite = "macrufus-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = RufusSettings(defaults: d)
        // nothing stored → UNATTEND_DEFAULT_SELECTION_MASK
        #expect(s.restoredWUEMask() == 0x0015)
        // user picked TPM + local account + S mode + silent
        s.saveWUEMask(0x0001 | 0x0040 | 0x0100 | 0x0800)
        #expect(UInt32(bitPattern: s.int32(RufusSettings.Key.wueOptions)) == (0x016FF << 16) | 0x0941)
        // 0x100 and 0x800 are outside UNATTEND_DEFAULT_MASK → not restored
        #expect(s.restoredWUEMask() == 0x0001 | 0x0040)
        #expect(s.verifyAfterWrite)
    }

    /// default_thread_priority = setting + THREAD_PRIORITY_ABOVE_NORMAL (rufus.c:3710); Alt +/- steps it within
    /// LOWEST…HIGHEST and stores it offset again (rufus.c:3965-3976)
    @Test func threadPriority() {
        let suite = "macrufus-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = RufusSettings(defaults: d)
        var p = s.defaultThreadPriority()
        #expect(p == 1)                                  // nothing stored: THREAD_PRIORITY_ABOVE_NORMAL
        p = s.stepThreadPriority(p, up: true)
        #expect(p == 2 && s.int32(RufusSettings.Key.defaultThreadPriority) == 1)
        p = s.stepThreadPriority(p, up: true)            // already THREAD_PRIORITY_HIGHEST
        #expect(p == 2 && s.int32(RufusSettings.Key.defaultThreadPriority) == 1)
        for _ in 0..<5 { p = s.stepThreadPriority(p, up: false) }
        #expect(p == -2 && s.int32(RufusSettings.Key.defaultThreadPriority) == -3)
        #expect(s.defaultThreadPriority() == -2)
    }

    /// A run with command-line setting overrides or debug hooks keeps its writes in memory.
    @Test func testRunsAreVolatile() {
        #expect(RufusSettings.hasCommandLineOverride(["MacRufus", "-Locale", "de-DE"]))
        #expect(RufusSettings.hasCommandLineOverride(["MacRufus", "-DarkMode", "1"]))
        #expect(!RufusSettings.hasCommandLineOverride(["MacRufus"]))
        #expect(!RufusSettings.hasCommandLineOverride(["MacRufus", "-NSDocumentRevisionsDebugMode", "YES"]))
        #expect(RufusSettings.forApp(arguments: ["x", "-Locale", "de-DE"], environment: [:], debugHooks: false).isVolatile)
        #expect(RufusSettings.forApp(arguments: ["x"], environment: ["MACRUFUS_DEBUG_STATE": "about"], debugHooks: true).isVolatile)
        #expect(!RufusSettings.forApp(arguments: ["x"], environment: ["MACRUFUS_DEBUG_STATE": "about"], debugHooks: false).isVolatile)
        #expect(!RufusSettings.forApp(arguments: ["x"], environment: [:], debugHooks: true).isVolatile)

        let suite = "macrufus-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set("hu-HU", forKey: RufusSettings.Key.locale)
        let v = RufusSettings(defaults: d, volatile: true)
        #expect(v.string(RufusSettings.Key.locale) == "hu-HU")       // reads fall through to the domain
        v.set(RufusSettings.Key.locale, "de-DE")
        v.set(RufusSettings.Key.darkMode, Int32(1))
        v.set(RufusSettings.Key.advancedModeDevice, true)
        #expect(v.string(RufusSettings.Key.locale) == "de-DE" && v.int32(RufusSettings.Key.darkMode) == 1 && v.bool(RufusSettings.Key.advancedModeDevice))
        #expect(d.string(forKey: RufusSettings.Key.locale) == "hu-HU")
        #expect(d.object(forKey: RufusSettings.Key.darkMode) == nil && d.object(forKey: RufusSettings.Key.advancedModeDevice) == nil)
    }

    /// parser.c get_token_data_file / set_token_data_file on rufus.ini text
    @Test func iniTokens() {
        let text = Data("; Rufus settings\r\n[Section]\r\n  locale = \"hu-HU\"\r\nDarkMode=2\r\nLocaleX = no\r\n".utf8)
        #expect(RufusParser.getTokenDataFile("Locale", text) == "hu-HU")
        #expect(RufusParser.getTokenDataFile("darkmode", text) == "2")
        #expect(RufusParser.getTokenDataFile("ExpertMode", text) == nil)
        // Every matching line is rewritten (spacing kept), comments and sections are not; CR LF lines
        let w = RufusParser.setTokenDataFile("Locale", "de-DE", text)!
        #expect(String(decoding: w, as: UTF8.self) == "; Rufus settings\r\n[Section]\r\n  locale = de-DE\r\nDarkMode=2\r\nLocaleX = no\r\n")
        let a = RufusParser.setTokenDataFile("ExpertMode", "1", Data("Locale = hu-HU\n".utf8))!
        #expect(String(decoding: a, as: UTF8.self) == "Locale = hu-HU\r\nExpertMode = 1\r\n")
        #expect(RufusParser.setTokenDataFile("Locale", "", text) == nil)                  // data[0] == 0: nothing written
        #expect(RufusParser.setTokenDataFile("Locale", "x", Data()) == Data("Locale = x\r\n".utf8))
        // A UTF-16 file stays UTF-16
        var u16 = Data([0xFF, 0xFE]); u16.append("Locale = hu-HU\r\n".data(using: .utf16LittleEndian)!)
        let w16 = RufusParser.setTokenDataFile("Locale", "fr-FR", u16)!
        #expect(w16.prefix(2) == Data([0xFF, 0xFE]) && RufusParser.getTokenDataFile("Locale", w16) == "fr-FR")
    }

    /// Portable mode: every setting in rufus.ini with Rufus' key names and number formats (settings.h)
    @Test func portableIni() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macrufus-ini-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appendingPathComponent("MacRufus.app")
        // No rufus.ini, and a name without 'p': the defaults domain
        #expect(RufusSettings.portableIniFile(appURL: app, create: true) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("rufus.ini").path))
        // "ALPHA" is not portable; "MacRufus Portable" is, and creates its rufus.ini
        #expect(RufusSettings.portableIniFile(appURL: dir.appendingPathComponent("MacRufus ALPHA.app"), create: true) == nil)
        #expect(RufusSettings.portableIniFile(appURL: dir.appendingPathComponent("MacRufus Portable.app"), create: false) == nil)
        let ini = try #require(RufusSettings.portableIniFile(appURL: dir.appendingPathComponent("MacRufus Portable.app"), create: true))
        #expect(ini == dir.appendingPathComponent("rufus.ini").path)
        // Now any app next to it uses it
        #expect(RufusSettings.portableIniFile(appURL: app, create: false) == ini)

        try Data("Locale = hu-HU\r\nDisableVHDs = 1\r\n".utf8).write(to: URL(fileURLWithPath: ini))
        let suite = "macrufus-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = RufusSettings(defaults: d, iniFile: ini)
        #expect(s.string(RufusSettings.Key.locale) == "hu-HU" && s.bool(RufusSettings.Key.disableVHDs))
        #expect(s.int32(RufusSettings.Key.darkMode) == 0 && s.verifyAfterWrite)
        s.set(RufusSettings.Key.locale, "de-DE")
        s.set(RufusSettings.Key.advancedModeDevice, true)
        s.set(RufusSettings.Key.lastUpdate, Int64(13441377971))
        s.saveWUEMask(0x0001)
        s.verifyAfterWrite = false
        #expect(s.string(RufusSettings.Key.locale) == "de-DE" && s.bool(RufusSettings.Key.advancedModeDevice))
        #expect(s.int64(RufusSettings.Key.lastUpdate) == 13441377971 && s.restoredWUEMask() == 0x0001 && !s.verifyAfterWrite)
        let file = String(decoding: try Data(contentsOf: URL(fileURLWithPath: ini)), as: UTF8.self)
        let wue = Int32(bitPattern: (0x016FF << 16) | 0x0001)
        #expect(file == "Locale = de-DE\r\nDisableVHDs = 1\r\nShowAdvancedDriveProperties = 1\r\nLastUpdateCheck = 13441377971\r\n"
                + "WindowsUserExperienceOptions = \(wue)\r\nMacRufusVerifyAfterWrite = 0\r\n")
        // Nothing reached the defaults domain
        #expect(d.dictionaryRepresentation().keys.allSatisfy { !RufusSettings.Key.all.contains($0) })
        // Hexadecimal and out-of-range numbers read like strtol() with Windows' 32-bit long
        try Data("DarkMode = 0x10\r\nDefaultThreadPriority = 99999999999\r\n".utf8).write(to: URL(fileURLWithPath: ini))
        #expect(s.int32(RufusSettings.Key.darkMode) == 16 && s.int32(RufusSettings.Key.defaultThreadPriority) == Int32.max)
        // A test run reads the ini file and keeps its writes in memory
        let v = RufusSettings(defaults: d, volatile: true, iniFile: ini)
        v.set(RufusSettings.Key.darkMode, Int32(1))
        #expect(v.int32(RufusSettings.Key.darkMode) == 1 && s.int32(RufusSettings.Key.darkMode) == 16)
    }
}
