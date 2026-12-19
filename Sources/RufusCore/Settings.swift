import Foundation

/// Rufus' persisted settings (settings.h, rufus.ini / HKCU\Software\Akeo Consulting\Rufus), stored in
/// UserDefaults under the same key names, or in a portable rufus.ini. Loaded once at start like rufus.c:3672-3712.
public final class RufusSettings: @unchecked Sendable {
    public enum Key {
        public static let advancedModeDevice = "ShowAdvancedDriveProperties"
        public static let advancedModeFormat = "ShowAdvancedFormatOptions"
        public static let commCheck = "CommCheck64"
        public static let defaultThreadPriority = "DefaultThreadPriority"
        public static let darkMode = "DarkMode"
        public static let disableFakeDrivesCheck = "DisableFakeDrivesCheck"
        public static let disableRufusMBR = "DisableRufusMBR"
        public static let disableSecureBootNotice = "DisableSecureBootNotice"
        public static let disableVHDs = "DisableVHDs"
        public static let enableExtraHashes = "EnableExtraHashes"
        public static let enableFileIndexing = "EnableFileIndexing"
        public static let enableRuntimeValidation = "EnableRuntimeValidation"
        public static let enableUsbDebug = "EnableUsbDebug"
        public static let enableVmdkDetection = "EnableVmdkDetection"
        public static let enableWinDualEFIBIOS = "EnableWindowsDualUefiBiosMode"
        public static let expertMode = "ExpertMode"
        public static let forceLargeFAT32 = "ForceLargeFat32Formatting"
        public static let ignoreBootMarker = "IgnoreBootMarker"
        public static let includeBetas = "CheckForBetas"
        public static let lastUpdate = "LastUpdateCheck"
        public static let locale = "Locale"
        public static let updateInterval = "UpdateCheckInterval"
        public static let useProperSizeUnits = "UseProperSizeUnits"
        public static let useVDS = "UseVds"
        /// Hidden: ext2/3/4 for the persistence partition (format.c:1778-1780, 2…4, else 3)
        public static let useExtVersion = "UseExtVersion"
        /// Hidden: the UDF revision for IVdsVolumeMF3::FormatEx2() (format.c:516-517). Only the VDS path reads it;
        /// MacRufus formats as FormatNative() does (no VDS on macOS), which passes FormatEx' default revision.
        public static let useUdfVersion = "UseUdfVersion"
        public static let persistentLog = "PersistentLog"
        public static let preferredSaveImageType = "PreferredSaveImageType"
        public static let preserveTimestamps = "PreserveTimestamps"
        public static let verboseUpdates = "VerboseUpdateCheck"
        public static let wueOptions = "WindowsUserExperienceOptions"
        /// MacRufus addition: read-back verification after writing (Ctrl+Alt+V), default on
        public static let verifyAfterWrite = "MacRufusVerifyAfterWrite"

        static let all: Set<String> = Set(RufusDBX.efiArchName.dropFirst().map { RufusDBX.settingPrefix + $0 }).union(base)
            .union(EspToggle.settingKeys)
        static let base: Set<String> = [advancedModeDevice, advancedModeFormat, defaultThreadPriority, darkMode,
            disableFakeDrivesCheck, disableRufusMBR, disableSecureBootNotice, disableVHDs, enableExtraHashes,
            enableFileIndexing, enableRuntimeValidation, enableUsbDebug, enableVmdkDetection, enableWinDualEFIBIOS,
            expertMode, forceLargeFAT32, ignoreBootMarker, includeBetas, lastUpdate, locale, updateInterval,
            useProperSizeUnits, useVDS, useExtVersion, useUdfVersion, persistentLog, preferredSaveImageType, preserveTimestamps, wueOptions,
            verifyAfterWrite, commCheck, verboseUpdates]
    }

    public let defaults: UserDefaults
    /// settings.h ini_file: when set, every setting is read from and written to this rufus.ini (portable mode)
    /// instead of the defaults domain (Rufus: the registry).
    public let iniFile: String?
    /// uprintf() for the ini file errors parser.c logs
    public var log: (String) -> Void = { _ in }
    /// Non-nil for a test run: writes stay in this process (shared by every instance, so an in-process relaunch
    /// still sees them) and never reach the defaults domain.
    private let volatile: VolatileStore?

    final class VolatileStore: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: Any] = [:]
        static let shared = VolatileStore()
        func get(_ k: String) -> Any? { lock.lock(); defer { lock.unlock() }; return values[k] }
        func set(_ k: String, _ v: Any) { lock.lock(); values[k] = v; lock.unlock() }
    }

    public init(defaults: UserDefaults = .standard, volatile: Bool = false, iniFile: String? = nil) {
        self.defaults = defaults
        self.volatile = volatile ? VolatileStore() : nil
        self.iniFile = iniFile
    }
    private init(defaults: UserDefaults, store: VolatileStore?, iniFile: String?) {
        self.defaults = defaults; self.volatile = store; self.iniFile = iniFile
    }

    /// The settings of the app. MacRufus deviation: a run that overrides a setting on the command line
    /// (`-Locale de-DE`, `-DarkMode 1`…) or uses the debug hooks (`MACRUFUS_DEBUG_*`) is a test run, and its
    /// settings are volatile, so that it never changes what the user chose (Rufus would save them, e.g. the locale
    /// on every launch).
    public static func forApp(arguments: [String] = CommandLine.arguments,
                              environment: [String: String] = ProcessInfo.processInfo.environment,
                              debugHooks: Bool, iniFile: String? = nil) -> RufusSettings {
        let test = hasCommandLineOverride(arguments) || (debugHooks && environment.keys.contains { $0.hasPrefix("MACRUFUS_DEBUG_") })
        return RufusSettings(defaults: .standard, store: test ? .shared : nil, iniFile: iniFile)
    }

    /// rufus.c:3547-3554, 3648-3669: the rufus.ini of a portable MacRufus, next to the app (`appURL`: MacRufus.app,
    /// or the executable outside a bundle). An app whose name holds a 'p' (or a 'P' not followed by 'H', for
    /// "ALPHA"), such as "MacRufus Portable.app", creates it when `create`; otherwise it must exist. nil: settings
    /// in the defaults domain.
    public static func portableIniFile(appURL: URL, create: Bool) -> String? {
        let name = appURL.deletingPathExtension().lastPathComponent     // "rufus.exe" has no p, ".app" has one
        let ini = appURL.deletingLastPathComponent().appendingPathComponent("rufus.ini").path
        let portable = name.contains("p") || name.indices.contains { name[$0] == "P" && name[name.index(after: $0)...].first != "H" }
        // fopenU(ini_path, "rb" or "ab"): a directory, or a file the user cannot read, does not count
        if create && portable && !FileManager.default.fileExists(atPath: ini) {
            FileManager.default.createFile(atPath: ini, contents: nil, attributes: [.posixPermissions: 0o644])
        }
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: ini, isDirectory: &dir), !dir.boolValue,
              FileManager.default.isReadableFile(atPath: ini) else { return nil }
        return ini
    }

    /// `-Key value` pairs (NSArgumentDomain) naming a setting key.
    static func hasCommandLineOverride(_ args: [String]) -> Bool {
        args.dropFirst().contains { $0.count > 1 && $0.hasPrefix("-") && Key.all.contains(String($0.dropFirst())) }
    }
    public var isVolatile: Bool { volatile != nil }

    public func object(_ k: String) -> Any? {
        if let v = volatile?.get(k) { return v }
        if iniFile != nil { return iniValue(k) }
        return defaults.object(forKey: k)
    }
    /// `v` as WriteIniKey*() formats it: "%d"/"%" PRIi64 for numbers, 1/0 for booleans
    private func put(_ k: String, _ v: Any) {
        if let volatile { volatile.set(k, v); return }
        guard let ini = iniFile else { defaults.set(v, forKey: k); return }
        let text: String
        switch v {
        case let b as Bool: text = b ? "1" : "0"
        default: text = "\(v)"
        }
        writeIni(ini, k, text)
    }

    /// get_token_data_file(key, ini_file), the file read on every call as Rufus does
    private func iniValue(_ k: String) -> String? {
        guard let ini = iniFile, let data = FileManager.default.contents(atPath: ini) else { return nil }
        return RufusParser.getTokenDataFile(k, data)
    }
    /// set_token_data_file(key, val, ini_file). MacRufus deviation: written in place, without Rufus' "rufus.ini~"
    /// temporary copy.
    private func writeIni(_ ini: String, _ k: String, _ v: String) {
        guard let data = FileManager.default.contents(atPath: ini) else { log("Could not open file '\(ini)'"); return }
        guard let out = RufusParser.setTokenDataFile(k, v, data) else { return }
        guard let h = FileHandle(forWritingAtPath: ini) else {
            log("Could not write '\(ini)' - original file has been left unmodified"); return
        }
        defer { try? h.close() }
        do { try h.write(contentsOf: out); try h.truncate(atOffset: UInt64(out.count)) } catch {
            log("Could not write '\(ini)' - original file has been left unmodified")
        }
    }
    /// ReadIniKey32(): strtol(str, NULL, 0) with Windows' 32-bit long
    private func iniInt32(_ k: String) -> Int32 {
        guard let s = iniValue(k) else { return 0 }
        return Int32(clamping: strtol(s, nil, 0))
    }

    /// Alt-R (rufus.c:4150): DeleteRegistryKey(HKCU\Software\Akeo Consulting\Rufus). The registry's counterpart is
    /// the user defaults domain; a rufus.ini is left alone, as by Rufus.
    public func removeUserDefaults() -> Bool {
        guard volatile == nil, let id = Bundle.main.bundleIdentifier ?? Optional(ProcessInfo.processInfo.processName) else { return false }
        defaults.removePersistentDomain(forName: id)
        return defaults.persistentDomain(forName: id) == nil
    }

    public func bool(_ k: String) -> Bool {
        guard let v = volatile?.get(k) else { return iniFile != nil ? iniInt32(k) != 0 : defaults.bool(forKey: k) }
        return (v as? Bool) ?? false
    }
    public func set(_ k: String, _ v: Bool) { put(k, v) }
    public func int32(_ k: String) -> Int32 {
        guard let v = volatile?.get(k) else {
            return iniFile != nil ? iniInt32(k) : Int32(truncatingIfNeeded: defaults.integer(forKey: k))
        }
        return Int32(truncatingIfNeeded: (v as? Int) ?? 0)
    }
    public func set(_ k: String, _ v: Int32) { put(k, Int(v)) }
    public func set(_ k: String, _ v: Int64) { put(k, Int(v)) }
    /// ReadSetting64()
    public func int64(_ k: String) -> Int64 {
        guard let v = volatile?.get(k) else {
            // ReadIniKey64(): _strtoi64(str, NULL, 0)
            if iniFile != nil { return iniValue(k).map { strtoll($0, nil, 0) } ?? 0 }
            // A command-line value (`-LastUpdateCheck 13441377971`) is a string, which integer(forKey:) clamps to 32 bits
            if let s = defaults.object(forKey: k) as? String { return Int64(s.trimmingCharacters(in: .whitespaces)) ?? 0 }
            return Int64(defaults.integer(forKey: k))
        }
        return Int64((v as? Int) ?? 0)
    }
    public func string(_ k: String) -> String {
        guard let v = volatile?.get(k) else { return iniFile != nil ? iniValue(k) ?? "" : defaults.string(forKey: k) ?? "" }
        return (v as? String) ?? ""
    }
    public func set(_ k: String, _ v: String) { put(k, v) }

    /// Verify-after-write defaults to ON (MacRufus).
    public var verifyAfterWrite: Bool {
        get {
            if volatile?.get(Key.verifyAfterWrite) == nil, iniFile != nil {
                return iniValue(Key.verifyAfterWrite) == nil ? true : bool(Key.verifyAfterWrite)
            }
            return object(Key.verifyAfterWrite) as? Bool ?? true
        }
        set { put(Key.verifyAfterWrite, newValue) }
    }

    /// WUE mask restore (rufus.c:3703-3708): `(UNATTEND_DEFAULT_MASK << 16) | mask` is stored; only the bits of
    /// the high half are restored, so FORCE_S_MODE (0x100) and SILENT_INSTALL (0x800) never survive a restart.
    public static let unattendDefaultMask: UInt32 = 0x016FF
    public static let unattendDefaultSelectionMask: UInt32 = 0x0001 | 0x0004 | 0x0010

    public func restoredWUEMask() -> UInt32 {
        var mask = RufusSettings.unattendDefaultSelectionMask
        let stored = UInt32(bitPattern: int32(Key.wueOptions))
        let m = stored >> 16
        if m != 0 {
            mask &= ~m
            mask |= stored & m
        }
        return mask
    }

    public func saveWUEMask(_ mask: UInt32) {
        set(Key.wueOptions, Int32(bitPattern: (RufusSettings.unattendDefaultMask << 16) | (mask & 0xFFFF)))
    }

    /// default_thread_priority: the setting is stored offset by THREAD_PRIORITY_ABOVE_NORMAL (rufus.c:3710)
    public static let threadPriorityAboveNormal: Int32 = 1, threadPriorityLowest: Int32 = -2, threadPriorityHighest: Int32 = 2

    public func defaultThreadPriority() -> Int32 { int32(Key.defaultThreadPriority) + RufusSettings.threadPriorityAboveNormal }

    /// Alt +/- (rufus.c:3965-3975): one step within THREAD_PRIORITY_LOWEST…HIGHEST, saved; returns the new priority
    /// (unchanged at either end), which MSG_318 shows.
    public func stepThreadPriority(_ p: Int32, up: Bool) -> Int32 {
        guard up ? p < RufusSettings.threadPriorityHighest : p > RufusSettings.threadPriorityLowest else { return p }
        let n = p + (up ? 1 : -1)
        set(Key.defaultThreadPriority, n - RufusSettings.threadPriorityAboveNormal)
        return n
    }
}
