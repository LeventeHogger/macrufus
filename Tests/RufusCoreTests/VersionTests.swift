import Foundation
import Testing
@testable import RufusCore

@Suite struct VersionTests {
    /// MacRufus' own version is major.minor.patch, three numbers as the update check compares them
    @Test func macRufusVersionHasThreeParts() {
        #expect(MacRufusVersion.parts.count == 3)
        #expect(MacRufusVersion.string == MacRufusVersion.parts.map(String.init).joined(separator: "."))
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
