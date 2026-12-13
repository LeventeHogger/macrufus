import Foundation
import Testing
@testable import RufusCore

/// The persistence controls (ui.c TogglePersistenceControls/SetPersistencePos/SetPersistenceSize,
/// rufus.c WM_HSCROLL and the IDC_PERSISTENCE_SIZE/UNITS handlers). Expected values worked out by hand.
@Suite struct PersistenceTests {
    static let GiB: UInt64 = 1 << 30, MiB: UInt64 = 1 << 20

    /// A Debian live ISO: isolinux + GRUB 2, no Windows.
    static func debian() -> ImgReport {
        var r = ImgReport()
        r.label = "d-live 13.2.0 st amd64"
        r.isISO = true
        r.slVersion = 0x0604
        r.hasGrub2 = 1
        r.hasEFI = 0x0004
        r.imageSize = 794_820_608
        r.projectedSize = 794_820_608
        return r
    }

    static func withDebian(size: UInt64, loc: Localization = UIRulesTests.en) -> RufusUI {
        var u = RufusUI(loc: loc)
        u.setBootOptions(shortImagePath: nil)
        u.toggleImageOptions()
        u.enableControls(true, remove: false)
        u.deviceChanged(deviceIndex: 0, drive: UIRulesTests.drive(size))
        u.imagePath = "/tmp/debian.iso"
        u.img = debian()
        u.selectionDefault = .image
        u.imageScanned(shortImagePath: "debian.iso")
        return u
    }

    @Test func rowAppearsForPersistenceISOs() {
        var u = Self.withDebian(size: 8 * Self.GiB)
        #expect(u.imageOptions == RufusConst.imopPersistenceBit)
        #expect(u.imageOptionRowVisible && !u.imageOptionComboVisible)
        // 8 GiB - 110% of 794820608 = 7715631924 bytes: [MB, GB], GB proposed, 0…7
        #expect(u.maxPersistenceSize == 7_715_631_924)
        #expect(u.persistenceUnits.items.map(\.text) == ["MB", "GB"])
        #expect(u.persistenceUnitSelection == 1 && u.persistenceUnits.selected == 1)
        #expect(u.persistenceSlider.min == 0 && u.persistenceSlider.max == 7 && u.persistenceSlider.pos == 0)
        #expect(u.persistenceSlider.enabled)
        #expect(u.persistenceSizeText == "0 (No persistence)")
        #expect(!u.persistenceDisplay && !u.persistenceSizeEnabled && !u.persistenceUnits.enabled)
        // A Windows ISO has no persistence row
        u.img = UIRulesTests.win11()
        u.imageScanned(shortImagePath: "win11.iso")
        #expect(u.imageOptions & RufusConst.imopPersistenceBit == 0)
    }

    @Test func sliderEditAndUnits() {
        var u = Self.withDebian(size: 8 * Self.GiB)
        u.persistenceSliderMoved(1)
        #expect(u.persistenceSize == Self.GiB && u.persistenceSizeText == "1")
        #expect(u.persistenceDisplay && u.persistenceSizeEnabled && u.persistenceUnits.enabled)
        // Typing within range moves the slider and leaves the text alone
        #expect(u.persistenceSizeEdited("3") == nil)
        #expect(u.persistenceSize == 3 * Self.GiB && u.persistenceSlider.pos == 3)
        // Above the maximum: clamped, and the edit is rewritten with the slider position
        #expect(u.persistenceSizeEdited("9") == "7")
        #expect(u.persistenceSize == 7_715_631_924 && u.persistenceSlider.pos == 7)
        // GB → MB: the size is recomputed from the text ("7" GB) and the range becomes 0…7358
        u.persistenceUnitsChanged(index: 0)
        #expect(u.persistenceSize == 7 * Self.GiB)
        #expect(u.persistenceSlider.max == 7358 && u.persistenceSlider.pos == 7168 && u.persistenceSizeText == "7168")
        // Below MIN_EXT_SIZE: raised to 256 MB when the edit loses the focus
        #expect(u.persistenceSizeEdited("100") == nil)
        u.persistenceSizeKillFocus()
        #expect(u.persistenceSize == 256 * Self.MiB && u.persistenceSizeText == "256" && u.persistenceSlider.pos == 256)
        // 0 turns persistence off on kill focus
        u.persistenceSizeEdited("0")
        #expect(u.persistenceDisplay)
        u.persistenceSizeKillFocus()
        #expect(!u.persistenceDisplay && u.persistenceSizeText == "0 (No persistence)")
        // Back to the slider at the far end
        u.persistenceSliderMoved(99999)
        #expect(u.persistenceSlider.pos == 7358 && u.persistenceSize == 7358 * Self.MiB)
    }

    @Test func smallDriveProposesMegabytes() {
        let u = Self.withDebian(size: 4 * Self.GiB, loc: UIRulesTests.hu)
        #expect(u.persistenceUnits.items.count == 2 && u.persistenceUnitSelection == 0)
        // 4 GiB - 874302668 = 3420664628 → 3262 MB
        #expect(u.persistenceSlider.max == 3262)
        #expect(u.persistenceSizeText.hasPrefix("0 (") && u.persistenceSizeText != "0 (No persistence)")
    }

    @Test func deviceChangeResetsUnitAndClampsSize() {
        var u = Self.withDebian(size: 8 * Self.GiB)
        u.persistenceSliderMoved(5)
        // A smaller drive: the unit is proposed again and the size clamped to the new maximum
        u.deviceChanged(deviceIndex: 0, drive: UIRulesTests.drive(2 * Self.GiB))
        // 2 GiB - 874302668 = 1273180980 → 1214 MB; GB is still listed (the drive is not < 2 × 1 GiB)
        #expect(u.persistenceUnitSelection == 0 && u.persistenceUnits.items.count == 2)
        #expect(u.persistenceSize == 1_273_180_980 && u.persistenceSlider.max == 1214 && u.persistenceSizeText == "1214")
    }

    @Test func strtolLikeRufus() {
        #expect(RufusUI.strtol("0 (No persistence)") == 0)
        #expect(RufusUI.strtol("1234567") == 1234567)
        #expect(RufusUI.strtol("") == 0)
    }
}
