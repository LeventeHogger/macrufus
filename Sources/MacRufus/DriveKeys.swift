import AppKit
import RufusCore

/// The hidden drive commands Alt-C, Alt-O and Alt-P (rufus.c:4014-4020, 4105-4119).
extension AppController {
    /// Alt-O: OpticalDiscSaveImage() (iso.c:2216-2248)
    func opticalDiscSaveImage() {
        // if (op_in_progress || (format_thread != NULL)) return;
        guard busy == .none, !ui.opInProgress else { return }
        guard let m = OpticalDisc.find(log: { uprintf($0) }) else {
            uprintf("No dumpable optical media found.")
            return
        }
        // FileDialog(TRUE, NULL, "*.iso" MSG_036): the filter list ends with "All files"
        let p = NSSavePanel()
        p.nameFieldStringValue = OpticalDisc.fileName(label: m.label)
        let filter = FileTypeFilter(panel: p, filters: [(loc.msg(36), ["iso"]), (loc.msg(107), [])])
        let ok = p.runModal() == .OK
        _ = filter
        guard ok, let u = p.url else { return }
        uprintf("ISO media size \(loc.sizeToHumanReadable(m.size, copyToLog: false, fakeUnits: false))")
        var j = FormatJob(device: DeviceIdentity(bsdName: m.bsdName, size: m.size, mediaName: m.mediaName,
                                                  registryID: m.registryID))
        j.saveImagePath = u.path
        j.saveImageType = .opticalISO
        j.ownerUID = getuid(); j.ownerGID = getgid()
        var pi = ProgressInit()
        pi.onlyFormat = true      // InitProgress(TRUE) (iso.c:2263)
        slots = ProgressSlots(pi)
        uprintf("")
        uprintf("Save to ISO operation started")
        run(j, kind: .save)
    }

    /// Alt-P: ToggleEsp(DeviceNum, 0), then CyclePort() (the helper does both, see EspToggler)
    func toggleEsp() {
        guard busy == .none, let d = currentDrive else { return }
        var j = FormatJob(device: d.identity)
        j.allowVirtual = d.raw.isVHD   // a disk image the device list showed (Rufus lists VHDs)
        j.espToggle = EspToggle.settingKeys.map { settings.string($0) }
        j.ownerUID = getuid(); j.ownerGID = getgid()
        run(j, kind: .toggle)
    }

    /// Alt-C: CyclePort() (dev.c:263-306). MacRufus deviation: macOS gives no way to power-cycle a USB port
    /// (IOUSBHost needs to capture the device away from its driver); the log says so.
    func cyclePort() {
        guard let d = currentDrive else { return }
        if !d.raw.isUSB && !d.raw.isUAS {
            uprintf("The device you are trying to reset does not appear to be a USB device...")
            return
        }
        uprintf("Cycling a USB port is not available on macOS: eject the device and plug it in again")
    }

    /// The `setting` helper message: only the keys a helper job may change (ToggleEsp01…08)
    func helperSetting(_ key: String?, _ value: String?) {
        guard let key, EspToggle.settingKeys.contains(key) else { return }
        settings.set(key, value ?? "")
    }
}
