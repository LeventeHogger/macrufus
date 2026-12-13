import Foundation
import Testing
@testable import RufusCore

@Suite struct MachineIdentityTests {
    /// One machine SID per Mac: the same from the same platform UUID (whatever its case), another from another, and
    /// nothing of the UUID in it.
    @Test func machineSIDIsStablePerMac() {
        let u = "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"
        let a = MachineIdentity.machineSID(platformUUID: u)
        #expect(a.count == 3)
        #expect(a == MachineIdentity.machineSID(platformUUID: u.lowercased()))
        #expect(a != MachineIdentity.machineSID(platformUUID: "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8FA"))
        let raw = Data(u.utf8)
        let sidBytes = Data(a.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } })
        #expect(raw.range(of: sidBytes.prefix(4)) == nil)
        // This Mac's: read twice, the same
        #expect(MachineIdentity.machineSID == MachineIdentity.machineSID)
        #expect(MachineIdentity.machineSID.count == 3)
    }

    /// The node of the GUIDs: a unicast network address of this Mac, or a random multicast one.
    @Test func nodeIsTheMacsAddress() {
        let n = MachineIdentity.node
        #expect(n.count == 6)
        if let mac = MachineIdentity.primaryMAC() {
            #expect(n == mac)
            #expect(mac[0] & 1 == 0)
        } else {
            #expect(n[0] & 1 == 1)
        }
        #expect(MachineIdentity.clockSequence <= 0x3FFF)
    }

    /// $UpCase:$Info as desktop Windows 11 (build 26300) writes it: size, the table's CRC-64, no Windows version.
    @Test func upcaseInfo() {
        #expect(FormatExNTFS.upcaseInfo.count == 32)
        #expect(FormatExNTFS.upcaseInfo == FormatExNTFS.hex("20000000000000000c691b6b777edcda00000000000000000000000000000000"))
    }

    /// New ReFS files get the Mac's machine SID as their group, the same on every volume (as new NTFS files do)
    @Test func refsFilesHaveTheMacsGroup() {
        let d = ReFS.machineFileSecurityDescriptor
        let m = MachineIdentity.machineSID
        let subs: [UInt32] = [21] + m + [513]
        let group: [UInt8] = [1, 5, 0, 0, 0, 0, 0, 5] + subs.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
        #expect(Array(d.suffix(group.count)) == group)
        #expect(ReFS.machineFileSecurityDescriptor == d)
    }
}
