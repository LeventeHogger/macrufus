import Foundation

// StrError() (stdio.c:528-597): Rufus ErrorStatus → localized message.

extension Localization {
    /// The MSG id for a storage-facility Rufus error, nil when StrError() falls back to WindowsErrorString().
    public static func errorMessageID(_ status: UInt32) -> Int? {
        if status == 0 { return 50 }
        guard (status >> 16) & 0x1FFF == 3 else { return nil }      // FACILITY_STORAGE only
        switch RufusError.code(status) {
        case RufusError.genFailure: return 51
        case RufusError.incompatibleFS | RufusError.applicationErrorMask: return 52
        case RufusError.accessDenied: return 53
        case RufusError.writeProtect: return 54
        case RufusError.deviceInUse: return 55
        case RufusError.cantQuickFormat | RufusError.applicationErrorMask: return 56
        case RufusError.labelTooLong: return 57
        case RufusError.invalidHandle: return 58
        case RufusError.invalidClusterSize | RufusError.applicationErrorMask: return 59
        case RufusError.invalidVolumeSize | RufusError.applicationErrorMask: return 60
        case RufusError.noMediaInDrive: return 61
        case RufusError.notSupported: return 62
        case RufusError.notEnoughMemory: return 63
        case RufusError.readFault: return 64
        case RufusError.writeFault: return 65
        case RufusError.installFailure: return 66
        case RufusError.openFailed: return 67
        case RufusError.partitionFailure: return 68
        case RufusError.cannotCopy: return 69
        case RufusError.cancelled: return 70
        case RufusError.cantStartThread | RufusError.applicationErrorMask: return 71
        case RufusError.badblocksFailure | RufusError.applicationErrorMask: return 72
        case RufusError.isoScan | RufusError.applicationErrorMask: return 73
        case RufusError.isoExtract | RufusError.applicationErrorMask: return 74
        case RufusError.cantRemountVolume | RufusError.applicationErrorMask: return 75
        case RufusError.cantPatch | RufusError.applicationErrorMask: return 76
        case RufusError.cantAssignLetter | RufusError.applicationErrorMask: return 77
        case RufusError.cantMountVolume | RufusError.applicationErrorMask: return 78
        case RufusError.notReady: return 79
        case RufusError.badSignature | RufusError.applicationErrorMask: return 172
        case RufusError.cantDownload | RufusError.applicationErrorMask: return 242
        default: return nil
        }
    }

    /// StrError(status, use_default_locale = FALSE)
    public func strError(_ status: UInt32) -> String {
        if let id = Self.errorMessageID(status) { return msg(id) }
        return String(format: "[0x%08X] ", status) + Self.windowsErrorText(status & 0xFFFF)
    }

    /// WindowsErrorString() for a GetLastError() code: "[0x00000057] The parameter is incorrect."
    public static func windowsErrorString(_ code: UInt32) -> String {
        String(format: "[0x%08X] ", code) + windowsErrorText(code & 0xFFFF)
    }

    public static func windowsErrorText(_ code: UInt32) -> String {
        switch code {
        case 1: return "Incorrect function."                                                // ERROR_INVALID_FUNCTION
        case 13: return "The data is invalid."                                              // ERROR_INVALID_DATA
        case 50: return "The request is not supported."                                     // ERROR_NOT_SUPPORTED
        case 87: return "The parameter is incorrect."                                       // ERROR_INVALID_PARAMETER
        case 0x5B4: return "This operation returned because the timeout period expired."   // ERROR_TIMEOUT
        case 112: return "There is not enough space on the disk."                           // ERROR_DISK_FULL
        case 183: return "Cannot create a file when that file already exists."              // ERROR_ALREADY_EXISTS
        case 223: return "The file size exceeds the limit allowed and cannot be saved."
        case 1167: return "The device is not connected."                                    // ERROR_DEVICE_NOT_CONNECTED
        case 1168: return "Element not found."
        case 0x1F: return "A device attached to the system is not functioning."
        default: return "Unknown error."
        }
    }

    /// The MacRufus-only completion text for a helper that ended without a Rufus error code (err_helper_crash):
    /// its exit status and standard error, passed as arguments so that the text is never read as a format.
    public func helperCrash(status: Int32, stderr: String) -> String {
        extra("err_helper_crash", .i(Int64(status)), .s(stderr.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// True when the status means "cancelled by the user" (ERROR_CANCELLED in any facility).
    public static func isCancelled(_ status: UInt32) -> Bool { status & 0xFFFF == RufusError.cancelled }
}
