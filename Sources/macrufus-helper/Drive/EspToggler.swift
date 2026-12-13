import Foundation
import RufusCore

/// Alt-P (rufus.c:4112-4119): ToggleEsp(DeviceNum, 0) (drive.c:1576-1720), then CyclePort(). EspToggle decides; this
/// reads and writes the drive. The settings changes go to the GUI (`setting` messages), which writes them.
///
/// MacRufus deviation: CyclePort() has no macOS counterpart (see DIFFERENCES.md); closing the whole disk after the
/// write makes macOS read the new table, as the port reset makes Windows do. The ESP turned into Basic Data is then
/// mounted, as Rufus mounts it on S:.
struct EspToggler {
    let job: FormatJob
    let e: RufusEmitter
    let disk: String

    func run() throws {
        _ = try? Shell.run("/usr/sbin/diskutil", ["unmountDisk", "force", disk], allowFailure: true)
        let dev: RawDevice
        do { dev = try RawDevice("/dev/r\(disk)", write: true) } catch {
            e.log("Could not get layout for drive \(disk): \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), "\(error)")
        }
        let plan: EspToggle.Result
        do {
            plan = try EspToggle.plan(sectorSize: Int(dev.sectorSize), stored: job.espToggle ?? []) { off, n in
                [UInt8](try dev.read(at: off, count: n))
            }
        } catch {
            dev.close()
            e.log("Could not get layout for drive \(disk): \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.readFault), "\(error)")
        }
        for l in plan.log { e.log(l) }
        // StoreEspInfo() (ESP -> Basic Data) runs before the layout is written, ClearEspInfo() after
        let toBasic = plan.mountPartition != nil
        if toBasic { for (k, v) in plan.settings { e.setting(k, v) } }
        guard plan.toggled else { dev.close(); return }
        do {
            for w in plan.writes { try dev.writeOnce(Data(w.bytes), at: w.offset) }
            _ = fsync(dev.fd)
        } catch {
            dev.close()
            e.log("Could not set drive layout: \(error)")
            throw RufusFailure(RufusError.rufus(RufusError.writeFault), "\(error)")
        }
        // RefreshDriveLayout(): the last close of the written whole disk makes macOS re-read the table
        dev.close()
        if !toBasic { for (k, v) in plan.settings { e.setting(k, v) } }
        guard let n = plan.mountPartition else { return }
        let part = "\(disk)s\(n)"
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: "/dev/\(part)") { usleep(250_000) }
        _ = try? Shell.run("/usr/sbin/diskutil", ["mount", part], allowFailure: true)
    }
}
