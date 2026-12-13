import Foundation

/// Rufus ErrorStatus values (rufus.h RUFUS_ERROR / APPERR, Windows error codes). The helper reports these in
/// `HelperMessage.code`; the GUI maps them to MSG_050… exactly like stdio.c StrError().
public enum RufusError {
    public static let severityError: UInt32 = 0xC000_0000
    public static let facilityStorage: UInt32 = 3 << 16
    public static let applicationErrorMask: UInt32 = 0x2000_0000

    /// RUFUS_ERROR(err)
    public static func rufus(_ err: UInt32) -> UInt32 { severityError | facilityStorage | err }
    /// RUFUS_ERROR(APPERR(err))
    public static func app(_ err: UInt32) -> UInt32 { rufus(applicationErrorMask | err) }
    /// SCODE_CODE(): the low 16 bits (plus the application mask) that StrError() switches on.
    public static func code(_ status: UInt32) -> UInt32 { status & 0x2000_FFFF }
    public static func isError(_ status: UInt32) -> Bool { (status & severityError) == severityError }

    // Windows codes used by Rufus
    public static let accessDenied: UInt32 = 5
    public static let invalidHandle: UInt32 = 6
    public static let notEnoughMemory: UInt32 = 8
    public static let writeProtect: UInt32 = 19
    public static let notReady: UInt32 = 21
    public static let writeFault: UInt32 = 29
    public static let readFault: UInt32 = 30
    public static let genFailure: UInt32 = 31
    public static let notSupported: UInt32 = 50
    public static let openFailed: UInt32 = 110
    public static let labelTooLong: UInt32 = 154
    public static let fileTooLarge: UInt32 = 223
    public static let cannotCopy: UInt32 = 266
    public static let partitionFailure: UInt32 = 1105
    public static let noMediaInDrive: UInt32 = 1112
    public static let cancelled: UInt32 = 1223
    public static let installFailure: UInt32 = 1603
    public static let deviceInUse: UInt32 = 2404
    /// ERROR_DEVICE_NOT_CONNECTED: what Windows gives WriteFile() once the drive is unplugged (LastWriteError)
    public static let deviceNotConnected: UInt32 = 1167
    public static let diskFull: UInt32 = 112
    // Rufus application errors (APPERR)
    public static let incompatibleFS: UInt32 = 0x1201
    public static let cantQuickFormat: UInt32 = 0x1202
    public static let invalidClusterSize: UInt32 = 0x1203
    public static let invalidVolumeSize: UInt32 = 0x1204
    public static let cantStartThread: UInt32 = 0x1205
    public static let badblocksFailure: UInt32 = 0x1206
    public static let isoScan: UInt32 = 0x1207
    public static let isoExtract: UInt32 = 0x1208
    public static let cantRemountVolume: UInt32 = 0x1209
    public static let cantPatch: UInt32 = 0x120A
    public static let cantAssignLetter: UInt32 = 0x120B
    public static let cantMountVolume: UInt32 = 0x120C
    public static let badSignature: UInt32 = 0x120D
    public static let cantDownload: UInt32 = 0x120E
}
