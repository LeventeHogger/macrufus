import Foundation

public let KB: UInt64 = 1024
public let MB: UInt64 = 1024 * 1024
public let GB: UInt64 = 1024 * 1024 * 1024
public let TB: UInt64 = 1024 * GB

/// Identity of the target: the helper (TargetCheck) refuses a drive whose size, media name or IORegistry entry differ,
/// before any I/O.
public struct DeviceIdentity: Codable, Sendable, Hashable {
    public var bsdName: String        // "disk4"
    public var size: UInt64
    public var mediaName: String
    /// IORegistryEntryGetRegistryEntryID() of the whole disk's IOMedia when the device list was read: never reused
    /// until the Mac restarts, so a drive plugged in again (or another drive given the same diskN) has another one
    public var registryID: UInt64?
    public init(bsdName: String, size: UInt64, mediaName: String, registryID: UInt64? = nil) {
        self.bsdName = bsdName; self.size = size; self.mediaName = mediaName; self.registryID = registryID
    }
}

/// Windows User Experience flags, same bit values as rufus.h (4.16).
public struct WUE: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let secureBootTPMMinRAM   = WUE(rawValue: 0x00001)
    public static let noOnlineAccount       = WUE(rawValue: 0x00004)
    public static let noDataCollection      = WUE(rawValue: 0x00008)
    public static let offlineInternalDrives = WUE(rawValue: 0x00010)
    public static let duplicateLocale       = WUE(rawValue: 0x00020)
    public static let setUser               = WUE(rawValue: 0x00040)
    public static let disableBitLocker      = WUE(rawValue: 0x00080)
    public static let forceSMode            = WUE(rawValue: 0x00100)
    public static let useMS2023Bootloaders  = WUE(rawValue: 0x00200)
    public static let applySkuSiPolicy      = WUE(rawValue: 0x00400)
    public static let silentInstall         = WUE(rawValue: 0x00800)
    public static let qolEnhancements       = WUE(rawValue: 0x01000)

    public static let winPESetupMask: WUE = [.secureBootTPMMinRAM, .silentInstall]
    public static let specializeMask: WUE = [.noOnlineAccount, .qolEnhancements]
    public static let oobeShellSetupMask: WUE = [.noDataCollection, .setUser, .duplicateLocale, .silentInstall]
    public static let oobeInternationalMask: WUE = [.duplicateLocale]
    public static let oobeMask: WUE = [.noDataCollection, .setUser, .duplicateLocale, .silentInstall,
                                       .disableBitLocker, .useMS2023Bootloaders, .applySkuSiPolicy, .qolEnhancements]
    public static let offlineServicingMask: WUE = [.offlineInternalDrives, .forceSMode]
    /// Rufus UNATTEND_DEFAULT_SELECTION_MASK
    public static let defaultSelection: WUE = [.secureBootTPMMinRAM, .noOnlineAccount, .offlineInternalDrives]
}

/// Port of Rufus SizeToHumanReadable() (stdio.c). `units` = MSG_020…MSG_025 (bytes, KB, MB, GB, TB, PB); `dir` is
/// LEFT_TO_RIGHT_MARK in right-to-left mode (except for the log), around the number.
public func rufusSize(_ size: UInt64, fakeUnits: Bool, units: [String] = ["bytes", "KB", "MB", "GB", "TB", "PB"],
                      dir: String = "") -> String {
    var hr = Double(size)
    let divider = fakeUnits ? 1000.0 : 1024.0
    var suffix = 0
    while suffix < units.count - 1 {
        if hr < divider { break }
        hr /= divider
        suffix += 1
    }
    if suffix == 0 { return "\(dir)\(Int(hr))\(dir) \(units[0])" }
    if fakeUnits {
        if hr < 8 {
            let f = abs(hr * 10.0 - (floor(hr + 0.5) * 10.0)) < 0.5 ? "%0.0f%@" : "%0.1f%@"
            return String(format: f, hr, units[suffix])
        }
        // upo2: next power of two
        var t: UInt16 = 1
        let v = UInt16(clamping: Int(hr))
        while t < v && t != 0 { t <<= 1 }
        let i = abs(1.0 - (hr / Double(t))) < 0.05 ? Int(t) : Int(v)
        return "\(dir)\(i)\(dir) \(units[suffix])"
    }
    let f = (hr * 10.0 - floor(hr) * 10.0) < 0.5 ? "%@%0.0f%@ %@" : "%@%0.1f%@ %@"
    return String(format: f, dir, hr, dir, units[suffix])
}

/// The units SizeToHumanReadable() (stdio.c:475-507) picks: MSG_020…MSG_025 of the selected language, with LRM
/// around the number in right-to-left mode, for copy_to_log = FALSE (most uprintf() size lines too); `english`
/// for copy_to_log = TRUE. The GUI hands its `Localization.sizeUnits` to the scan and to the helper (FormatJob).
public struct SizeUnits: Codable, Sendable, Equatable {
    public var units: [String]   // MSG_020…MSG_025
    public var rtl: Bool         // right_to_left_mode
    public init(units: [String], rtl: Bool) { self.units = units; self.rtl = rtl }

    public static let english = SizeUnits(units: ["bytes", "KB", "MB", "GB", "TB", "PB"], rtl: false)

    /// SizeToHumanReadable(size, copy_to_log, fake_units) with these units
    public func format(_ size: UInt64, fakeUnits: Bool = false) -> String {
        rufusSize(size, fakeUnits: fakeUnits, units: units.count == 6 ? units : Self.english.units,
                  dir: rtl ? "\u{200E}" : "")
    }
}

/// format.c:1796-1799, FormatThread()'s label: GetWindowTextU(hLabel, label, sizeof(label)) into
/// char[UTF16_TO_UTF8_SIZE(MAX_LABEL_SIZE)] (GetWindowTextW() copies at most 96 UTF-16 units, and their UTF-8 must
/// fit the buffer), then static_strcat(label, " (SILENT)") for silent installation media, which appends what fits.
public func formatThreadLabel(_ text: String, appendSilent: Bool) -> String {
    let size = RufusConst.labelBufferSize
    var label = RufusParser.truncated(String(decoding: Array(text.utf16.prefix(size - 1)), as: UTF16.self), size: size)
    if appendSilent && !label.contains(" (SILENT)") { label = RufusParser.truncated(label + " (SILENT)", size: size) }
    return label
}

/// ToValidLabel()'s wLabel (format.c:271-273): utf8_to_wchar_no_alloc(Label, wLabel, MAX_LABEL_SIZE) keeps the first
/// MAX_LABEL_SIZE UTF-16 units of the label (a surrogate pair is kept whole or not at all).
private func validLabelUnits(_ s: String) -> [UInt16] {
    var u = Array(s.utf16.prefix(RufusConst.maxLabelSize))
    if let last = u.last, (0xD800...0xDBFF).contains(last) { u.removeLast() }
    return u
}

/// Port of Rufus ToValidLabel(Label, bFAT=TRUE) (format.c), used for FAT32 *and* exFAT.
public func sanitizedFATLabel(_ s: String, diskSize: UInt64 = 0, log: ((String) -> Void)? = nil) -> String {
    // Rufus walks UTF-16 code units (WCHAR): an astral character becomes two underscores
    let unauthorized = Set("*?,;:/\\|+=<>[]\"".utf16)
    var out: [UInt16] = []
    for u in validLabelUnits(s) {
        if unauthorized.contains(u) { continue }
        if u >= 0x80 { out.append(0x5F); continue }   // A FAT label that contains extended chars will be rejected
        if u == 0x09 || u == 0x2E { out.append(0x5F); continue }
        out.append((0x61...0x7A).contains(u) ? u - 0x20 : u)   // toupper() on ASCII
    }
    if out.count > 11 { out = Array(out[0..<11]) }
    let underscores = out.filter { $0 == 0x5F }.count
    if out.count < 2 * underscores {
        // Mostly underscores: English size label, dot converted ("7_9 GB")
        let l = rufusSize(diskSize, fakeUnits: false).replacingOccurrences(of: ".", with: "_")
        log?("FAT label is mostly underscores. Using '\(l)' label instead.")
        return l
    }
    return String(decoding: out, as: UTF16.self)
}

/// ToValidLabel(Label, bFAT=FALSE) for NTFS/UDF/ReFS: tab and '.' become '_', at most MAX_LABEL_SIZE UTF-16 units.
public func sanitizedNTFSLabel(_ s: String) -> String {
    String(decoding: validLabelUnits(s).map { ($0 == 0x09 || $0 == 0x2E) ? UInt16(0x5F) : $0 }, as: UTF16.self)
}
