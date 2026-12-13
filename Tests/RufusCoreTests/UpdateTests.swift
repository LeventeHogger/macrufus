import Foundation
import Security
import Testing
@testable import RufusCore

@Suite struct UpdateTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // MARK: Version file names (net.c verpos)

    @Test func versionFileNamesFollowRufusFallback() {
        #expect(RufusUpdateCheck.versionFileNames(channel: 0, arch: "ARM64", osMajor: 26, osMinor: 2) ==
                ["macrufus_mac_arm64_26.2.ver", "macrufus_mac_arm64_26.ver", "macrufus_mac_arm64.ver", "macrufus_mac.ver"])
        #expect(RufusUpdateCheck.versionFileNames(channel: 1, arch: "ARM64", osMajor: 15, osMinor: 0) ==
                ["macrufus_beta_mac_arm64_15.0.ver", "macrufus_beta_mac_arm64_15.ver", "macrufus_beta_mac_arm64.ver", "macrufus_beta_mac.ver"])
        // The flavours of the three builds
        #expect(RufusUpdateCheck.versionFileNames(channel: 0, arch: MacRufusFlavour.universal.rawValue, osMajor: 14, osMinor: 6) ==
                ["macrufus_mac_universal_14.6.ver", "macrufus_mac_universal_14.ver", "macrufus_mac_universal.ver", "macrufus_mac.ver"])
        #expect(RufusUpdateCheck.versionFileNames(channel: 0, arch: MacRufusFlavour.x64.rawValue, osMajor: 26, osMinor: 2)[2] == "macrufus_mac_x64.ver")
    }

    /// The signature of a DMG is fetched from the update server, by the DMG's file name
    @Test func downloadSignatureURL() {
        let server = RufusUpdateCheck.serverURL
        #expect(RufusUpdateCheck.downloadSignatureURL("https://github.com/o/r/releases/download/v4.17.0/MacRufus-4.17.0-universal.dmg", server: server)
                == server + "MacRufus-4.17.0-universal.dmg.sig")
        #expect(RufusUpdateCheck.downloadSignatureURL("http://127.0.0.1:8765/dl/a%20b.dmg?x=1", server: "http://127.0.0.1:8765/update")
                == "http://127.0.0.1:8765/update/a%20b.dmg.sig")
        #expect(RufusUpdateCheck.downloadSignatureURL("https://example.com/", server: server) == nil)
        #expect(RufusUpdateCheck.downloadSignatureURL("https://example.com/x/..", server: server) == nil)
        #expect(RufusUpdateCheck.downloadSignatureURL("not a url", server: server) == nil)
    }

    // MARK: Version comparison

    @Test func versionComparison() {
        var u = RufusUpdate()
        u.version = [4, 16, 2445]
        u.platformMin = [14, 0]
        let cur: [UInt16] = [4, 16, 2445]
        #expect(RufusUpdateCheck.toUInt64([4, 16, 2445]) == (4 << 32) | (16 << 16) | 2445)
        #expect(!RufusUpdateCheck.isNewVersion(u, current: cur, forceUpdate: 0, osMajor: 26, osMinor: 0))
        #expect(RufusUpdateCheck.isNewVersion(u, current: [4, 16, 2444], forceUpdate: 0, osMajor: 26, osMinor: 0))
        #expect(RufusUpdateCheck.isNewVersion(u, current: [4, 15, 9999], forceUpdate: 0, osMajor: 14, osMinor: 0))
        #expect(!RufusUpdateCheck.isNewVersion(u, current: [4, 17, 0], forceUpdate: 0, osMajor: 26, osMinor: 0))
        // Alt-Y: any version counts as newer, but platform_min still applies
        #expect(RufusUpdateCheck.isNewVersion(u, current: [5, 0, 0], forceUpdate: 1, osMajor: 26, osMinor: 0))
        #expect(!RufusUpdateCheck.isNewVersion(u, current: [4, 0, 0], forceUpdate: 0, osMajor: 13, osMinor: 9))
        u.platformMin = [26, 3]
        #expect(!RufusUpdateCheck.isNewVersion(u, current: [4, 0, 0], forceUpdate: 0, osMajor: 26, osMinor: 2))
        #expect(RufusUpdateCheck.isNewVersion(u, current: [4, 0, 0], forceUpdate: 0, osMajor: 26, osMinor: 3))
    }

    // MARK: Interval

    @Test func updateInterval() {
        let now = RufusUpdateCheck.fileTimeSeconds(Date(timeIntervalSince1970: 1_800_000_000))
        #expect(now == 1_800_000_000 + 11_644_473_600)
        #expect(RufusUpdateCheck.schedule(interval: -1, lastUpdate: 0, now: now) == .disabled)
        #expect(RufusUpdateCheck.schedule(interval: 86400, lastUpdate: now - 100, now: now) == .wait(86300))
        #expect(RufusUpdateCheck.schedule(interval: 86400, lastUpdate: now - 86400, now: now) == .check)
        #expect(RufusUpdateCheck.schedule(interval: 0, lastUpdate: now - 3600, now: now) == .wait(86400 - 3600))
        #expect(RufusUpdateCheck.schedule(interval: 3600, lastUpdate: 0, now: now) == .check)
    }

    // MARK: parse_update

    @Test func parseUpdateKeysAndArchURL() {
        let ver = """
        version = 4.17.2500
        platform_min = 14.2
        download_url = https://example.com/generic.dmg
        download_url_arm64 = https://example.com/arm64.dmg
        release_notes = {\\rtf1\\ansi{\\fonttbl{\\f0 Segoe UI;}}
        \\b Changes\\b0\\par
        \\'95\\tab Item\\par
        }
        """
        let u = RufusUpdateCheck.parseUpdate(Data(ver.utf8), arch: "ARM64")
        #expect(u.version == [4, 17, 2500])
        #expect(u.platformMin == [14, 2])
        #expect(u.downloadURL == "https://example.com/arm64.dmg")
        #expect(u.releaseNotes?.hasPrefix("{\\rtf1\\ansi") == true)
        #expect(u.releaseNotes?.hasSuffix("\\par\n}") == true || u.releaseNotes?.hasSuffix("\\par\r\n}") == true)
        // No arch-specific URL: download_url
        let x = RufusUpdateCheck.parseUpdate(Data(ver.utf8), arch: "x64")
        #expect(x.downloadURL == "https://example.com/generic.dmg")
        let uni = RufusUpdateCheck.parseUpdate(Data((ver + "\ndownload_url_universal = https://example.com/u.dmg\n").utf8), arch: "universal")
        #expect(uni.downloadURL == "https://example.com/u.dmg")
    }

    @Test func parseUpdateDefaultsAndSanitizer() {
        // Defaults: version 0, platform_min 5.2 (XP)
        let d = RufusUpdateCheck.parseUpdate(Data("nothing = here\n".utf8), arch: "ARM64")
        #expect(d.version == [0, 0, 0] && d.platformMin == [5, 2] && d.downloadURL == nil && d.releaseNotes == nil)
        // Characters outside the allowed sets become spaces; a backslash before a disallowed char too
        let s = RufusUpdateCheck.parseUpdate(Data("version = 1.2.3\nrelease_notes = a`b\\Xc\\nd\n".utf8), arch: "ARM64")
        #expect(s.releaseNotes == "a b Xc\r\nd")
        // A literal \n in a value becomes CR LF
        #expect(RufusUpdateCheck.parseUpdate(Data("release_notes = x\\ny\n".utf8), arch: "ARM64").releaseNotes == "x\r\ny")
        // Rejected buffers leave the previous update untouched
        var u = RufusUpdate()
        u.version = [9, 9, 9]
        RufusUpdateCheck.parseUpdate(Data("version = 1.0.0\\".utf8), into: &u, arch: "ARM64")
        #expect(u.version == [9, 9, 9])
        RufusUpdateCheck.parseUpdate(Data(count: 70_000), into: &u, arch: "ARM64")
        #expect(u.version == [9, 9, 9])
    }

    /// The committed version file of each flavour parses and offers that flavour's DMG, and its committed signature
    /// verifies with the embedded key. The signatures are made at release time (AGENTS.md, Release): a version file
    /// without one is a known issue until then.
    @Test(arguments: MacRufusFlavour.allCases) func committedVersionFileIsSigned(_ flavour: MacRufusFlavour) throws {
        let name = "update/macrufus_mac_\(flavour.rawValue).ver"
        let ver = try Data(contentsOf: Self.repo.appendingPathComponent(name))
        if let sig = try? Data(contentsOf: Self.repo.appendingPathComponent(name + ".sig")) {
            #expect(RufusUpdateCheck.isValidSignature(ver, signature: sig), "\(name).sig")
        } else {
            withKnownIssue("\(name) is signed at release time") { Issue.record("\(name).sig is missing") }
        }
        let u = RufusUpdateCheck.parseUpdate(ver, arch: flavour.rawValue)
        #expect(u.version == MacRufusVersion.parts.map { UInt16($0) })
        let dmg = flavour.dmgName(version: MacRufusVersion.string)
        #expect(u.downloadURL == "https://github.com/LeventeHogger/macrufus/releases/download/v\(MacRufusVersion.string)/\(dmg)")
        // The signature of the DMG is published next to the version file, once the DMG is built
        if let dsig = try? Data(contentsOf: Self.repo.appendingPathComponent("update/\(dmg).sig")) {
            #expect(dsig.count == RufusUpdateCheck.signatureSize)
        }
        #expect(u.releaseNotes?.hasPrefix("{\\rtf1") == true)
        // Fido.ver is read without a signature, as in Rufus
        let fido = try Data(contentsOf: Self.repo.appendingPathComponent("update/Fido.ver"))
        #expect(RufusParser.getTokenDataBuffer(RufusFido.versionToken, 1, fido + Data([0]))?.hasPrefix("https://github.com/pbatard/Fido") == true)
    }

    // MARK: Signatures (a throwaway key, generated here)

    @Test func signatureVerification() throws {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var err: Unmanaged<CFError>?
        let priv = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, &err))
        let pub = try #require(SecKeyCopyPublicKey(priv))
        let der = try #require(SecKeyCopyExternalRepresentation(pub, &err) as Data?)
        let modulus = try #require(Self.modulus(fromPKCS1: [UInt8](der)))
        let key = RufusSignature.rsaPublicKey(modulus: modulus)
        #expect(key != nil)
        let data = Data("version = 4.17.0\n".utf8)
        let sig = try #require(SecKeyCreateSignature(priv, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, &err) as Data?)
        #expect(sig.count == 256)
        #expect(RufusSignature.isValid(data, signature: sig, key: key))
        var tampered = data; tampered[0] ^= 1
        #expect(!RufusSignature.isValid(tampered, signature: sig, key: key))
        var badSig = sig; badSig[100] ^= 0x80
        #expect(!RufusSignature.isValid(data, signature: badSig, key: key))
        #expect(!RufusSignature.isValid(data, signature: sig.prefix(255), key: key))
        // Not MacRufus' key, nor Rufus' one
        #expect(!RufusUpdateCheck.isValidSignature(data, signature: sig))
        #expect(!RufusSignature.isValid(data, signature: sig))
    }

    /// The modulus of a PKCS#1 RSAPublicKey DER, without the sign byte
    static func modulus(fromPKCS1 d: [UInt8]) -> [UInt8]? {
        var i = 0
        func len() -> Int {
            let b = Int(d[i]); i += 1
            if b < 0x80 { return b }
            var n = 0
            for _ in 0..<(b & 0x7f) { n = n << 8 | Int(d[i]); i += 1 }
            return n
        }
        guard d[i] == 0x30 else { return nil }
        i += 1; _ = len()
        guard d[i] == 0x02 else { return nil }
        i += 1
        let n = len()
        var m = Array(d[i..<(i + n)])
        while m.first == 0 { m.removeFirst() }
        return m
    }

    // MARK: DBX

    @Test func dbxTimestamp() {
        #expect(RufusDBX.timestampURL(RufusDBX.info[1].url) ==
                "https://api.github.com/repos/microsoft/secureboot_objects/commits?path=PostSignedObjects%2FSignedByKEK2023%2Fdbx_x64.efiauth2&page=1&per_page=1")
        let reply = #"[{"sha":"0","commit":{"author":{"name":"x","date":"2026-09-02T10:05:39Z"},"committer":{"date":"2026-09-03T00:00:00Z"}}}]"#
        #expect(RufusDBX.commitTimestamp(Data(reply.utf8)) == 1788343539)
        #expect(RufusDBX.commitTimestamp(Data("[]".utf8)) == nil)
        #expect(RufusDBX.settingName(arch: 4) == "DBXTimestamp_aa64")
        #expect(RufusDBX.fileName(arch: 2) == "dbx_x64.bin")
        #expect(!RufusDBX.useLocal(arch: 2, storedTimestamp: 1788300339))
        #expect(RufusDBX.useLocal(arch: 2, storedTimestamp: 1788300340))
        #expect(RufusDBX.useLocal(arch: 5, storedTimestamp: 1))
        #expect(!RufusDBX.useLocal(arch: 8, storedTimestamp: 1))
        // sscanf("%d") fields that do not fit an int: no timestamp, and no overflow trap
        for date in ["99999999999-01-01T00:00:00Z", "-9223372036854775808-01-01T00:00:00Z", "2026-01-01T00:00:4294967296Z",
                     "2026-99999999999999999999-01T00:00:00Z"] {
            #expect(RufusDBX.commitTimestamp(Data(#"[{"commit":{"author":{"date":"\#(date)"}}}]"#.utf8)) == nil)
        }
    }
}

// MARK: - Self-update (MacRufusSelfUpdate)

/// Serialized: each test checks that no test DMG of any of them stays mounted
@Suite(.serialized) struct SelfUpdateTests {
    @Test func replaceBlockers() {
        let all: (String) -> Bool = { _ in true }
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: "/Applications/MacRufus.app", isReadOnlyVolume: false, writable: all) == nil)
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: "/Users/x/proj/.build/debug", isReadOnlyVolume: false, writable: all)
                == "not running from an application bundle")
        #expect(MacRufusSelfUpdate.replaceBlocker(
            bundle: "/private/var/folders/ab/T/AppTranslocation/5E1F-22/d/MacRufus.app", isReadOnlyVolume: false, writable: all)
                == "running from App Translocation")
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: "/Volumes/MacRufus 4.16.2445/MacRufus.app", isReadOnlyVolume: true, writable: all)
                == "running from a read-only volume")
        // A non-admin user: /Applications is not writable
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: "/Applications/MacRufus.app", isReadOnlyVolume: false) { $0 != "/Applications" }
                == "no write permission on '/Applications'")
        // A bundle installed by another user: it can be renamed but not deleted afterwards
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: "/Applications/MacRufus.app", isReadOnlyVolume: false) { !$0.hasSuffix("/MacOS") }
                == "no write permission on '/Applications/MacRufus.app/Contents/MacOS'")
    }

    @Test func versionsCompareAsRufus() {
        #expect(MacRufusSelfUpdate.versionParts("4.16.2445") == [4, 16, 2445])
        #expect(MacRufusSelfUpdate.versionParts("4.17") == [4, 17, 0])
        #expect(MacRufusSelfUpdate.versionParts("5.0.1.9") == [5, 0, 1])
        #expect(MacRufusSelfUpdate.versionParts("x") == [0, 0, 0])
        #expect(MacRufusSelfUpdate.isNewer([4, 16, 2446], than: [4, 16, 2445], forceUpdate: 0))
        #expect(MacRufusSelfUpdate.isNewer([4, 17, 0], than: [4, 16, 9999], forceUpdate: 0))
        #expect(!MacRufusSelfUpdate.isNewer([4, 16, 2445], than: [4, 16, 2445], forceUpdate: 0))
        #expect(!MacRufusSelfUpdate.isNewer([4, 15, 9999], than: [4, 16, 0], forceUpdate: 0))
        // Alt-Y (force_update) lets the same or an older version through, as found_new_version does
        #expect(MacRufusSelfUpdate.isNewer([4, 16, 2445], than: [4, 16, 2445], forceUpdate: 1))
    }

    @Test func machOArchitectures() throws {
        // Thin arm64 (MH_MAGIC_64, CPU_TYPE_ARM64), thin x86_64, and a fat header with both
        #expect(MacRufusSelfUpdate.machOCPUTypes(Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 0x01])) == [0x0100_000c])
        #expect(MacRufusSelfUpdate.machOCPUTypes(Data([0xcf, 0xfa, 0xed, 0xfe, 0x07, 0, 0, 0x01])) == [0x0100_0007])
        var fat = Data([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 2])
        fat += Data([0x01, 0, 0, 0x07] + [UInt8](repeating: 0, count: 16)) + Data([0x01, 0, 0, 0x0c] + [UInt8](repeating: 0, count: 16))
        #expect(MacRufusSelfUpdate.machOCPUTypes(fat) == [0x0100_0007, 0x0100_000c])
        #expect(MacRufusSelfUpdate.machOCPUTypes(Data("#!/bin/sh\n".utf8)) == [])
        #expect(MacRufusSelfUpdate.machOCPUTypes(Data([0xca, 0xfe])) == [])
        let arm: UInt32 = 0x0100_000c, x86: UInt32 = 0x0100_0007
        #expect(MacRufusSelfUpdate.machOCPUTypes(of: URL(fileURLWithPath: "/usr/bin/true")).contains(arm))
        // Flavours: every executable must agree
        #expect(MacRufusSelfUpdate.flavour([[x86, arm], [arm, x86, arm]]) == .universal)
        #expect(MacRufusSelfUpdate.flavour([[arm], [arm]]) == .arm64)
        #expect(MacRufusSelfUpdate.flavour([[x86]]) == .x64)
        #expect(MacRufusSelfUpdate.flavour([[x86, arm], [arm]]) == nil)
        #expect(MacRufusSelfUpdate.flavour([[0x0000_0012]]) == nil)
        #expect(MacRufusSelfUpdate.flavour([]) == nil)
    }

    // MARK: End to end on fake app bundles (hdiutil, codesign; no network)

    /// A scratch directory with an "Applications" folder holding the old app, and DMGs of new apps.
    final class Scratch {
        let dir: URL
        var apps: URL { dir.appendingPathComponent("Applications") }
        var old: URL { apps.appendingPathComponent("Test.app") }
        /// The old app is of the given flavour
        init(_ flavour: MacRufusFlavour = .universal) throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("selfupdate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
            try Self.makeApp(at: old, id: "test.macrufus.selfupdate", version: "4.16.2445", marker: "old", flavour: flavour)
        }
        deinit {
            chmod(apps.path, 0o755)
            try? FileManager.default.removeItem(at: dir)
        }

        /// An ad-hoc signed bundle whose executable is /usr/bin/true (universal: x86_64 and arm64e), or one slice of
        /// it; `mixed` adds a second executable of another flavour
        static func makeApp(at app: URL, id: String, version: String, marker: String, flavour: MacRufusFlavour = .universal,
                            mixed: Bool = false) throws {
            let macos = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            func exe(_ f: MacRufusFlavour, _ name: String) throws {
                let out = macos.appendingPathComponent(name).path
                switch f {
                case .universal: try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: out)
                case .arm64: try Shell.run("/usr/bin/lipo", ["/usr/bin/true", "-thin", "arm64e", "-output", out])
                case .x64: try Shell.run("/usr/bin/lipo", ["/usr/bin/true", "-thin", "x86_64", "-output", out])
                }
            }
            try exe(flavour, "Test")
            if mixed { try exe(flavour == .x64 ? .arm64 : .x64, "helper") }
            let res = app.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
            try Data(marker.utf8).write(to: res.appendingPathComponent("marker.txt"))
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleVersion": version,
                                        "CFBundleExecutable": "Test", "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            try Shell.run("/usr/bin/codesign", ["--force", "-s", "-", app.path])
        }

        /// The DMG of scripts/make-dmg.sh: the app and an Applications link
        func dmg(id: String = "test.macrufus.selfupdate", version: String, flavour: MacRufusFlavour = .universal,
                 mixed: Bool = false, tamper: Bool = false) throws -> Data {
            let stage = dir.appendingPathComponent("stage-\(UUID().uuidString)")
            try Self.makeApp(at: stage.appendingPathComponent("Test.app"), id: id, version: version, marker: "new",
                             flavour: flavour, mixed: mixed)
            if tamper { try Data("changed".utf8).write(to: stage.appendingPathComponent("Test.app/Contents/Resources/marker.txt")) }
            try FileManager.default.createSymbolicLink(atPath: stage.appendingPathComponent("Applications").path, withDestinationPath: "/Applications")
            let out = dir.appendingPathComponent("\(UUID().uuidString).dmg")
            try Shell.run("/usr/bin/hdiutil", ["create", "-quiet", "-fs", "HFS+", "-format", "UDZO", "-volname", "Test \(version)",
                                               "-srcfolder", stage.path, out.path])
            try FileManager.default.removeItem(at: stage)
            return try Data(contentsOf: out)
        }

        func install(_ dmg: Data, current: [UInt16] = [4, 16, 2445], log: @escaping (String) -> Void = { _ in }) throws(MacRufusSelfUpdate.Failure) {
            try MacRufusSelfUpdate.install(dmg: dmg, name: "Test-update.dmg", bundle: old, bundleID: "test.macrufus.selfupdate",
                                           current: current, forceUpdate: 0, log: log)
        }
        var marker: String { (try? String(contentsOf: old.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8)) ?? "" }
        var leftovers: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: apps.path)) ?? []).filter { $0 != "Test.app" } }
    }

    /// No mount of a test DMG may stay behind
    static func mountedTestVolumes() -> [String] {
        ((try? Shell.run("/sbin/mount", [])) ?? "").split(separator: "\n").filter { $0.contains("/macrufus-update.") }.map(String.init)
    }

    @Test func installReplacesTheBundle() throws {
        let s = try Scratch()
        var lines: [String] = []
        try s.install(try s.dmg(version: "4.17.0")) { lines.append($0) }
        #expect(s.marker == "new")
        let info = NSDictionary(contentsOf: s.old.appendingPathComponent("Contents/Info.plist"))
        #expect(info?["CFBundleShortVersionString"] as? String == "4.17.0")
        #expect(s.leftovers.isEmpty)
        #expect(lines.contains { $0.hasPrefix("Found Test.app 4.17.0") })
        #expect(lines.contains { $0.hasPrefix("Replaced '") })
        #expect(lines.contains { $0.hasPrefix("Detached ") })
        try Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", s.old.path])
        #expect(Self.mountedTestVolumes().isEmpty)
    }

    @Test func installRefusesBadApps() throws {
        let s = try Scratch()
        func refused(_ dmg: Data, _ prefix: String) {
            do {
                try s.install(dmg)
                Issue.record("installed, expected: \(prefix)")
            } catch {
                guard case .invalid(let why) = error else { Issue.record("\(error)"); return }
                #expect(why.hasPrefix(prefix), "\(why)")
            }
            #expect(s.marker == "old")
            #expect(s.leftovers.isEmpty)
        }
        refused(try s.dmg(id: "other.app", version: "4.17.0"), "bundle identifier 'other.app'")
        refused(try s.dmg(version: "4.16.2445"), "version 4.16.2445 is not newer than 4.16.2445")
        refused(try s.dmg(version: "4.15.9999"), "version 4.15.9999 is not newer")
        refused(try s.dmg(version: "4.17.0", tamper: true), "the code signature of 'Test.app' is invalid")
        refused(try s.dmg(version: "4.17.0", flavour: .arm64), "'Test.app' is arm64 only, not universal as this one")
        refused(try s.dmg(version: "4.17.0", mixed: true), "the executables of 'Test.app' are not of one architecture")
        refused(Data("not a disk image".utf8), "could not attach 'Test-update.dmg'")
        #expect(Self.mountedTestVolumes().isEmpty)
    }

    /// The release step (AGENTS.md): `MACRUFUS_TEST_RELEASE_DMG=<build/MacRufus-<version>-<flavour>.dmg of
    /// scripts/make-dmg.sh>`, signed with scripts/sign-update.sh, and `MACRUFUS_DEBUG_UPDATE_KEY=<modulus of the key
    /// that signed it>`. The signature is `update/<name>.sig` (or `MACRUFUS_TEST_RELEASE_SIG=<file>`), the one the
    /// update dialog checks, and the DMG holds an app of its flavour that Launch would install.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRUFUS_TEST_RELEASE_DMG"] != nil))
    func releaseDMGIsInstallable() throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["MACRUFUS_TEST_RELEASE_DMG"])
        let name = (path as NSString).lastPathComponent
        let dmg = try Data(contentsOf: URL(fileURLWithPath: path))
        let sig = try Data(contentsOf: env["MACRUFUS_TEST_RELEASE_SIG"].map { URL(fileURLWithPath: $0) }
                           ?? UpdateTests.repo.appendingPathComponent("update/\(name).sig"))
        let flavour = try #require(MacRufusFlavour.allCases.first { name.hasSuffix("-\($0.rawValue).dmg") })
        #expect(sig.count == RufusUpdateCheck.signatureSize)
        #expect(RufusUpdateCheck.isValidSignature(dmg, signature: sig))
        let (dir, mp) = try MacRufusSelfUpdate.attach(dmg, name: name)
        defer { MacRufusSelfUpdate.detach(dir, mp) { _ in } }
        let app = try MacRufusSelfUpdate.findApp(in: mp)
        #expect(app.lastPathComponent == "MacRufus.app")
        var lines: [String] = []
        let older = MacRufusVersion.parts.map { UInt16($0) }.enumerated().map { $0.offset == 2 ? $0.element - 1 : $0.element }
        try MacRufusSelfUpdate.validate(app: app, bundleID: "io.github.leventehogger.macrufus", current: older, forceUpdate: 0, flavour: flavour) { lines.append($0) }
        #expect(lines == ["Found MacRufus.app \(MacRufusVersion.string) (io.github.leventehogger.macrufus): code signature and architecture are valid ✓"])
    }

    /// An update keeps the flavour of the running app: universal → universal and arm64 → arm64 install, a universal
    /// app refuses an arm64-only one and an arm64-only app an x64-only one.
    @Test func installKeepsTheFlavour() throws {
        for f in [MacRufusFlavour.arm64, .x64] {
            let s = try Scratch(f)
            try s.install(try s.dmg(version: "4.17.0", flavour: f))
            #expect(s.marker == "new")
            #expect(MacRufusSelfUpdate.flavour(app: s.old) == f)
        }
        for (old, new) in [(MacRufusFlavour.universal, MacRufusFlavour.arm64), (.universal, .x64), (.arm64, .x64), (.arm64, .universal),
                           (.x64, .arm64)] {
            let s = try Scratch(old)
            #expect(throws: MacRufusSelfUpdate.Failure.invalid("'Test.app' is \(new.name), not \(old.name) as this one")) {
                try s.install(try s.dmg(version: "4.17.0", flavour: new))
            }
            #expect(s.marker == "old")
            #expect(s.leftovers.isEmpty)
        }
        #expect(Self.mountedTestVolumes().isEmpty)
    }

    @Test func readOnlyLocationFallsBack() throws {
        let s = try Scratch()
        chmod(s.apps.path, 0o555)
        let dmg = try s.dmg(version: "4.17.0")
        #expect(throws: MacRufusSelfUpdate.Failure.cannotReplace("no write permission on '\(s.apps.path)'")) { try s.install(dmg) }
        #expect(s.marker == "old")
        // Running from the DMG itself: a read-only volume
        let (dir, mp) = try MacRufusSelfUpdate.attach(dmg, name: "t.dmg")
        defer { MacRufusSelfUpdate.detach(dir, mp) { _ in } }
        #expect(MacRufusSelfUpdate.replaceBlocker(bundle: mp.appendingPathComponent("Test.app")) == "running from a read-only volume")
    }
}
