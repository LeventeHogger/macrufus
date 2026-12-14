import Foundation
import Testing
@testable import RufusCore

@Suite struct VersionTests {
    /// MacRufus' version is the Rufus release it ports and a revision: "4.16.1" for machines, "4.16-1" for people
    @Test func macRufusVersionIsRufusReleaseAndRevision() {
        #expect(MacRufusVersion.parts.count == 3)
        #expect(MacRufusVersion.string == MacRufusVersion.parts.map(String.init).joined(separator: "."))
        #expect(MacRufusVersion.string == "\(RufusBaseVersion.release).\(MacRufusVersion.revision)")
        #expect(MacRufusVersion.revision >= 1)
        #expect(MacRufusVersion.display == "\(RufusBaseVersion.release)-\(MacRufusVersion.revision)")
        #expect(MacRufusVersion.display([4, 16, 1] as [UInt16]) == "4.16-1")
        // Both version readers of the update check see the same three numbers, newer than every 1.x release
        let parsed = RufusUpdateCheck.parseUpdate(Data("version = \(MacRufusVersion.string)\n".utf8), arch: "ARM64").version
        #expect(parsed.map(Int.init) == MacRufusVersion.parts)
        #expect(MacRufusSelfUpdate.versionParts(MacRufusVersion.string) == parsed)
        #expect(RufusUpdateCheck.toUInt64(parsed) > RufusUpdateCheck.toUInt64([1, 0, 0]))
    }

    /// The release DMG names: the universal build first on the release page (GitHub sorts assets by name)
    @Test func dmgNames() {
        #expect(MacRufusFlavour.allCases.map { $0.dmgName(version: "4.16-1") }
            == ["MacRufus-4.16-1.dmg", "MacRufus-4.16-1_arm64.dmg", "MacRufus-4.16-1_x64.dmg"])
        #expect(MacRufusFlavour.allCases.map { $0.dmgName(version: "4.16-1") }.sorted() == MacRufusFlavour.allCases.map { $0.dmgName(version: "4.16-1") })
    }

    /// RufusBaseVersion names the release UPSTREAM pins (docs/UPSTREAM.md)
    @Test func rufusBaseVersionMatchesUpstream() throws {
        let upstream = try String(contentsOf: UpdateTests.repo.appendingPathComponent("UPSTREAM"), encoding: .utf8)
        func pin(_ key: String) -> String? {
            upstream.split(separator: "\n").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        #expect(pin("rufus_tag") == "v" + RufusBaseVersion.release)
        #expect(pin("rufus_version") == RufusBaseVersion.string)
        #expect(RufusBaseVersion.parts.count == 3)
    }

    /// MSG_018/MSG_019 with a MacRufus version, in every language: the numbers replace the "%d.%d (Build %d)" part
    @Test func versionMessageInEveryLanguage() {
        let file = LocalizationTests.file
        #expect(Localization(file: file, code: "en-US").versionMsg(18, version: "1.2.3") == "Your version: 1.2.3")
        for l in file.locales {
            let loc = Localization(file: file, code: l.code)
            for id in [18, 19] {
                let s = loc.versionMsg(id, version: "1.2.3")
                #expect(s.contains("1.2.3") && !s.contains("%"), "\(l.code) MSG_0\(id): \(s)")
            }
        }
    }
}
