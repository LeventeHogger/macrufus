import Foundation
import Testing
@testable import RufusCore

/// PrivacyAccess: a refusal of macOS' privacy protection (EPERM) is told apart from file permissions (EACCES), and the
/// dialog names the switch to turn on.
@Suite struct PrivacyAccessTests {
    let home = "/Users/someone"

    @Test func areaFromLocation() {
        let a = { (p: String, v: PrivacyAccess.VolumeKind) in PrivacyAccess.area(for: p, home: self.home, volume: v) }
        #expect(a("/Users/someone/Downloads/win11.iso", .system) == .downloads)
        #expect(a("/Users/someone/Desktop/x/y.img", .system) == .desktop)
        #expect(a("/Users/someone/Documents", .system) == .documents)
        #expect(a("/Users/someone/Documents/../Downloads/a.iso", .system) == .downloads)
        // Not the folder itself: a sibling with the same prefix, another user's folder
        #expect(a("/Users/someone/DownloadsOld/a.iso", .system) == .fullDiskAccess)
        #expect(a("/Users/other/Downloads/a.iso", .system) == .fullDiskAccess)
        #expect(a("/Volumes/USB/a.iso", .removable) == .removableVolumes)
        #expect(a("/Volumes/share/a.iso", .network) == .networkVolumes)
        #expect(a("/Users/someone/Library/Mail/a.iso", .system) == .fullDiskAccess)
        #expect(a("/Volumes/Internal2/a.iso", .other) == .fullDiskAccess)
    }

    @Test func onlyEPERMIsAPrivacyRefusal() {
        #expect(PrivacyAccess.area(forDenied: "/Users/someone/Downloads/a.iso", error: EACCES, home: home) == nil)
        #expect(PrivacyAccess.area(forDenied: "/Users/someone/Downloads/a.iso", error: ENOENT, home: home) == nil)
        #expect(PrivacyAccess.area(forDenied: "/Users/someone/Downloads/a.iso", error: EPERM, home: home) == .downloads)
        #expect(PrivacyAccess.area(forDenied: "/dev/rdisk9", error: EPERM, home: home) == .removableVolumes)
        // A file still to be created is classified by its nearest existing parent
        #expect(PrivacyAccess.area(forDenied: "/private/tmp/no/such/dir/a.img", error: EPERM, home: home) == .fullDiskAccess)
    }

    @Test func volumeKinds() {
        #expect(PrivacyAccess.volumeKind("/") == .system)
        #expect(PrivacyAccess.volumeKind(NSHomeDirectory()) == .system)
        #expect(PrivacyAccess.volumeKind("/no/such/path") == .system)
        #expect(PrivacyAccess.home(uid: getuid()) == NSHomeDirectory())
    }

    /// Every area has its switch's name in English and Hungarian, and the path is in the text
    @Test func messages() {
        for loc in [DevicesTests.en, DevicesTests.hu] {
            for area in PrivacyArea.allCases {
                let m = PrivacyAccess.message(area, path: "/Volumes/USB/a.iso", loc: loc)
                #expect(m.contains("'/Volumes/USB/a.iso'") && !m.contains("%s") && !m.contains("privacy_"), "\(area) \(m)")
                if area != .fullDiskAccess { #expect(m.contains(loc.extra("privacy_" + area.rawValue))) }
            }
        }
        #expect(PrivacyAccess.message(.downloads, path: "x", loc: DevicesTests.en).contains("Files & Folders"))
        #expect(PrivacyAccess.message(.fullDiskAccess, path: "x", loc: DevicesTests.hu).contains("Teljes lemezhozzáférés"))
        #expect(Set(MacRufusStrings.english.keys) == Set(MacRufusStrings.hungarian.keys))
    }

    /// The helper's message reaches the GUI through the JSON-lines contract
    @Test func helperMessageRoundTrip() throws {
        var m = HelperMessage(t: .privacy)
        m.id = PrivacyArea.removableVolumes.rawValue
        m.msg = "/dev/rdisk9"
        let d = try JSONDecoder().decode(HelperMessage.self, from: JSONEncoder().encode(m))
        #expect(d.t == .privacy && d.id.flatMap(PrivacyArea.init(rawValue:)) == .removableVolumes && d.msg == "/dev/rdisk9")
    }
}
