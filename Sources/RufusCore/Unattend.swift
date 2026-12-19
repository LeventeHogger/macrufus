import Foundation

/// Regional settings copied from the user's Mac (Rufus UNATTEND_DUPLICATE_LOCALE).
public struct LocaleInfo: Codable, Sendable {
    public var timeZone: String?      // Windows time zone key name, e.g. "Central Europe Standard Time"
    public var inputLocale: String    // e.g. "0000040e"
    public var systemLocale: String   // e.g. "hu-HU"
    public var userLocale: String
    public var uiLanguage: String
    public var uiLanguageFallback: String
    public init(timeZone: String?, inputLocale: String, systemLocale: String, userLocale: String,
                uiLanguage: String, uiLanguageFallback: String) {
        self.timeZone = timeZone; self.inputLocale = inputLocale; self.systemLocale = systemLocale
        self.userLocale = userLocale; self.uiLanguage = uiLanguage; self.uiLanguageFallback = uiLanguageFallback
    }
}

/// Port of Rufus 4.16 CreateUnattendXml() (wue.c). Produces the same answer file, section by section.
/// As in Rufus, the LabConfig registry keys are also written as a windowsPE RunSynchronous section, which
/// ApplyWindowsCustomization() removes once it has created them in the offline SYSTEM hive.
public enum Unattend {
    static let unallowedAccountNames = ["Administrator", "Järjestelmänvalvoja", "Administrateur", "Rendszergazda",
                                        "Administrador", "Администратор", "Administratör", "Guest", "DefaultAccount",
                                        "WDAGUtilityAccount", "HelpAssistant", "KRBTGT", "Local", "NONE", "SYSTEM"]
    static let usernameInvalidChars = Set("/\\[]:;|=,+*?<>%@&\"")
    public static let bypassNames = ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck"]

    /// parser.c trim(): removes leading and trailing white space. isspaceU() tests bytes, so only the ASCII white
    /// space counts (tab to carriage return, and space); a no-break or ideographic space stays.
    static func trim(_ s: String) -> String {
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || (0x09...0x0D).contains(c) }
        var b = Array(s.utf8)
        while let l = b.last, isSpace(l) { b.removeLast() }
        b.removeFirst(b.prefix(while: isSpace).count)
        return String(decoding: b, as: UTF8.self)
    }

    /// wue.c CreateUnattendXml(): trim(unattend_username), then nil when the name is not allowed (Rufus then
    /// ignores the option with a warning), "" when it is empty (ignored silently), otherwise the name with
    /// filter_chars(USERNAME_INVALID_CHARS, '_') applied.
    public static func sanitizeUsername(_ s: String) -> String? {
        let t = trim(s)
        // stricmp() on the UTF-8 bytes (wue.c:348): only ASCII letters match in either case
        func fold(_ x: String) -> [UInt8] { x.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 } }
        let name = fold(t)
        if unallowedAccountNames.contains(where: { fold($0) == name }) { return nil }
        return String(t.prefix(127).map { usernameInvalidChars.contains($0) ? "_" : $0 })
    }

    /// rufus.c:1627 `arch = _log2(img_report.has_efi >> 1)`: the ARCH_* value CreateUnattendXml() takes
    /// (1 x86, 2 x64, 3 ARM, 4 ARM64; anything else gets no answer file).
    public static func efiArch(_ hasEFI: UInt16) -> Int {
        var v = Int(hasEFI >> 1), r = 0
        while v > 1 { v >>= 1; r += 1 }
        return r
    }

    /// wue.c GetUILanguage(): the first <LANGUAGE> of the second <IMAGE> of the image's sources/boot.wim
    /// (Windows Setup), "en-US" if there is none.
    public static func uiLanguage(imagePath: String, log: (String) -> Void) -> String {
        switch WimReader.info(image: imagePath, path: "/sources/boot.wim", mask: ISOExtension.all) {
        case .failure(let e):
            log("Could not open WIM: Error \(e.code)")
            return "en-US"
        case .success(let w):
            guard let x = WimXML(w.xml), x.images.count > 1, let l = x.images[1].languages.first else { return "en-US" }
            return l
        }
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The windowsPE RunSynchronous commands that create the LabConfig keys (wue.c removable_section).
    public static var bypassSection: String {
        var x = "      <RunSynchronous>\n"
        for (i, n) in bypassNames.enumerated() {
            x += "        <RunSynchronousCommand wcm:action=\"add\">\n"
            x += "          <Order>\(i + 1)</Order>\n"
            x += "          <Path>reg add HKLM\\SYSTEM\\Setup\\LabConfig /v \(n) /t REG_DWORD /d 1 /f</Path>\n"
            x += "        </RunSynchronousCommand>\n"
        }
        return x + "      </RunSynchronous>\n"
    }

    /// What `dism /Image:<drive>\ /Apply-Unattend:<unattend.xml>` does with the offlineServicing pass (wue.c
    /// SetupWinToGo()), written straight into the offline SYSTEM hive of the applied Windows: the
    /// Microsoft-Windows-PartitionManager SanPolicy (Services\partmgr\Parameters\SanPolicy, 4 = offline internal)
    /// and the Microsoft-Windows-CodeIntegrity SkuPolicyRequired (Control\CI\Policy) settings, in the control set
    /// that Select\Current names. Returns what was set, for the log.
    public static func applyOfflineServicing(_ hive: RegistryHive, flags: WUE) throws -> [String] {
        guard let sel = hive.key("Select"), let cur = hive.value(sel, "Current")?.dword, cur > 0 else {
            throw RegistryHive.Error("No current control set in the SYSTEM hive")
        }
        let cs = String(format: "ControlSet%03u", cur)
        var done: [String] = []
        if flags.contains(.offlineInternalDrives) {
            try hive.setDWORD(try hive.createKey(path: cs + "\\Services\\partmgr\\Parameters"), "SanPolicy", 4)
            done.append("HKLM\\SYSTEM\\" + cs + "\\Services\\partmgr\\Parameters\\SanPolicy = 4")
        }
        if flags.contains(.forceSMode) {
            try hive.setDWORD(try hive.createKey(path: cs + "\\Control\\CI\\Policy"), "SkuPolicyRequired", 1)
            done.append("HKLM\\SYSTEM\\" + cs + "\\Control\\CI\\Policy\\SkuPolicyRequired = 1")
        }
        return done
    }

    /// wue.c: drop removable_section (the bypass commands) from the answer file, or nil when it is not there
    /// ("Failed to remove 'WindowsPE' section from unattend.xml").
    public static func removingBypassSection(_ xml: String) -> String? {
        guard let r = xml.range(of: bypassSection) else { return nil }
        return xml.replacingCharacters(in: r, with: "")
    }

    /// parser.c replace_in_token_data(): on every line that starts (after spaces and tabs) with `token`,
    /// case-insensitively, followed by at least one space or tab, replace up to 4 occurrences of `src` in the rest
    /// of the line with `rep`. Returns nil when nothing was replaced.
    public static func replaceInTokenData(_ text: String, token: String, src: String, rep: String) -> String? {
        guard !token.isEmpty, !src.isEmpty, src != rep else { return nil }
        var replaced = false
        var out = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            var l = Substring(line)
            let lead = l.prefix { $0 == " " || $0 == "\t" }
            l = l.dropFirst(lead.count)
            guard l.lowercased().hasPrefix(token.lowercased()) else { out += line + "\n"; continue }
            let afterToken = l.dropFirst(token.count)
            let ws = afterToken.prefix { $0 == " " || $0 == "\t" }
            guard !ws.isEmpty else { out += line + "\n"; continue }
            var rest = String(afterToken.dropFirst(ws.count))
            var head = String(lead) + l.prefix(token.count) + ws
            var n = 0
            while n < 4, let r = rest.range(of: src) {
                head += rest[..<r.lowerBound] + rep
                rest = String(rest[r.upperBound...])
                n += 1
            }
            if n > 0 { replaced = true }
            out += head + rest + "\n"
        }
        out.removeLast()            // the line break added after the last split element
        return replaced ? out : nil
    }

    /// `arch` is Rufus' ARCH_* value (efiArch()); `uiLanguage` is GetUILanguage(), called for a silent install.
    public static func create(arch: Int, flags: WUE, username: String, editionIndex: Int,
                              uiLanguage: () -> String, locale: LocaleInfo?, log: (String) -> Void = { _ in }) -> String? {
        let xmlArchNames = ["x86", "amd64", "arm", "arm64"]
        guard (1...4).contains(arch), !flags.isEmpty else {
            log("Note: No Windows User Experience options selected")
            return nil
        }
        let arch = xmlArchNames[arch - 1]
        log("Selected Windows User Experience options:")
        let comp = { (name: String) -> String in
            "    <component name=\"\(name)\" processorArchitecture=\"\(arch)\" language=\"neutral\" " +
            "xmlns:wcm=\"http://schemas.microsoft.com/WMIConfig/2002/State\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" " +
            "publicKeyToken=\"31bf3856ad364e35\" versionScope=\"nonSxS\">\n"
        }
        var x = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        x += "<unattend xmlns=\"urn:schemas-microsoft-com:unattend\">\n"
        var commands: [String] = []

        if !flags.isDisjoint(with: .winPESetupMask) {
            x += "  <settings pass=\"windowsPE\">\n"
            x += comp("Microsoft-Windows-Setup")
            x += "      <UserData>\n        <AcceptEula>true</AcceptEula>\n        <ProductKey>\n          <Key />\n        </ProductKey>\n      </UserData>\n"
            if flags.contains(.silentInstall) {
                log("• ⚠Silent Install⚠")
                x += "      <DiskConfiguration>\n"
                x += "        <WillShowUI>OnError</WillShowUI>\n"
                if flags.contains(.disableBitLocker) {
                    x += "        <DisableEncryptedDiskProvisioning>true</DisableEncryptedDiskProvisioning>\n"
                }
                x += """
                        <Disk wcm:action="modify">
                          <DiskID>1</DiskID>\u{20}
                          <ModifyPartitions>
                            <ModifyPartition wcm:action="modify">
                              <Order>1</Order>
                              <PartitionID>2</PartitionID>
                              <Label>RUFUS_BOOT</Label>
                            </ModifyPartition>
                          </ModifyPartitions>
                        </Disk>
                        <Disk wcm:action="add">
                          <DiskID>0</DiskID>\u{20}
                          <WillWipeDisk>true</WillWipeDisk>\u{20}
                          <CreatePartitions>
                            <CreatePartition wcm:action="add">
                              <Order>1</Order>
                              <Type>EFI</Type>
                              <Size>260</Size>
                            </CreatePartition>
                            <CreatePartition wcm:action="add">
                              <Order>2</Order>
                              <Type>MSR</Type>
                              <Size>16</Size>
                            </CreatePartition>
                            <CreatePartition wcm:action="add">
                              <Order>3</Order>
                              <Type>Primary</Type>
                              <Extend>true</Extend>
                            </CreatePartition>
                          </CreatePartitions>
                          <ModifyPartitions>
                            <ModifyPartition wcm:action="add">
                              <Order>1</Order>
                              <PartitionID>1</PartitionID>
                              <Label>EFI</Label>
                              <Format>FAT32</Format>
                            </ModifyPartition>
                            <ModifyPartition wcm:action="add">
                              <Order>2</Order>
                              <PartitionID>3</PartitionID>
                              <Label>Windows</Label>
                              <Letter>C</Letter>
                              <Format>NTFS</Format>
                            </ModifyPartition>
                          </ModifyPartitions>
                        </Disk>
                      </DiskConfiguration>
                      <ImageInstall>
                        <OSImage>
                          <WillShowUI>OnError</WillShowUI>
                          <InstallFrom>
                            <MetaData wcm:action="add">
                              <Key>/IMAGE/INDEX</Key>
                              <Value>\(editionIndex)</Value>
                            </MetaData>
                          </InstallFrom>
                          <InstallTo>
                            <DiskID>0</DiskID>
                            <PartitionID>3</PartitionID>
                          </InstallTo>
                        </OSImage>
                      </ImageInstall>

                """
            }
            if flags.contains(.secureBootTPMMinRAM) {
                log("• Bypass SB/TPM/RAM")
                x += bypassSection          // removable_section[0] … removable_section[1]
            }
            x += "    </component>\n"
            if flags.contains(.silentInstall) {
                x += comp("Microsoft-Windows-International-Core-WinPE")
                x += "      <UILanguage>\(uiLanguage())</UILanguage>\n"
                x += "    </component>\n"
            }
            x += "  </settings>\n"
        }

        if !flags.isDisjoint(with: .specializeMask) {
            x += "  <settings pass=\"specialize\">\n"
            x += comp("Microsoft-Windows-Deployment")
            if flags.contains(.noOnlineAccount) {
                commands.append("reg add \"HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\OOBE\" /v BypassNRO /t REG_DWORD /d 1 /f")
                log("• Bypass online account requirement")
            }
            if flags.contains(.qolEnhancements) {
                log("• QoL: Disable OneDrive and Outlook by default")
                commands.append("reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\OneDrive\" /v DisableFileSyncNGSC /t REG_DWORD /d 1 /f")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                    "\"Remove-Item -Path $env:SystemRoot\\System32\\OneDriveSetup.exe -Force -Confirm:$false; " +
                    "Remove-Item -Path $env:SystemRoot\\SysWOW64\\OneDriveSetup.exe -Force -Confirm:$false;\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                    "\"Get-AppxProvisionedPackage -Online | Where-Object {$_.PackageName -like '*Outlook*'} |" +
                    " Remove-AppxProvisionedPackage -Online\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                    "\"Get-AppxPackage -AllUsers *Outlook* | Remove-AppxPackage -AllUsers\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                    "\"Get-AppxProvisionedPackage -Online | Where-Object {$_.PackageName -like '*Teams*'} |" +
                    " Remove-AppxProvisionedPackage -Online\"")
                commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                    "\"Get-AppxPackage -AllUsers *Teams* | Remove-AppxPackage -AllUsers\"")
            }
            if !commands.isEmpty {
                x += "      <RunSynchronous>\n"
                for (i, c) in commands.enumerated() {
                    x += "        <RunSynchronousCommand wcm:action=\"add\">\n"
                    x += "          <Order>\(i + 1)</Order>\n"
                    x += "          <Path>\(c)</Path>\n"
                    x += "        </RunSynchronousCommand>\n"
                }
                x += "      </RunSynchronous>\n"
            }
            x += "    </component>\n"
            x += "  </settings>\n"
            commands.removeAll()
        }

        if !flags.isDisjoint(with: .oobeMask) {
            x += "  <settings pass=\"oobeSystem\">\n"
            if !flags.isDisjoint(with: .oobeShellSetupMask) {
                x += comp("Microsoft-Windows-Shell-Setup")
                if !flags.isDisjoint(with: [.noDataCollection, .silentInstall]) {
                    log("• Disable data collection")
                    x += "      <OOBE>\n        <HideEULAPage>true</HideEULAPage>\n        <ProtectYourPC>3</ProtectYourPC>\n"
                    if flags.contains(.silentInstall) {
                        x += "        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>\n"
                        x += "        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>\n"
                    }
                    x += "      </OOBE>\n"
                }
                if flags.contains(.duplicateLocale) {
                    if let tz = locale?.timeZone {
                        x += "      <TimeZone>\(tz)</TimeZone>\n"
                    } else {
                        log("WARNING: Could not retrieve current timezone")
                    }
                }
                if flags.contains(.setUser) {
                    let trimmed = trim(username)
                    if let u = sanitizeUsername(username), !u.isEmpty {
                        log("• Use '\(u)' for local account name")
                        if u != trimmed {
                            log("WARNING: Local account name '\(trimmed)' contained unallowed characters and has been sanitized")
                        }
                        let e = xmlEscape(u)
                        x += """
                              <UserAccounts>
                                <LocalAccounts>
                                  <LocalAccount wcm:action="add">
                                    <Name>\(e)</Name>
                                    <DisplayName>\(e)</DisplayName>
                                    <Group>Administrators;Power Users</Group>
                                    <Password>
                                      <Value>UABhAHMAcwB3AG8AcgBkAA==</Value>
                                      <PlainText>false</PlainText>
                                    </Password>
                                  </LocalAccount>
                                </LocalAccounts>
                              </UserAccounts>

                        """
                        commands.append("net user \"\(e)\" /logonpasswordchg:yes")
                        commands.append("net accounts /maxpwage:unlimited")
                    } else if sanitizeUsername(username) == nil {
                        log("WARNING: '\(trimmed)' is not allowed as local account name - Option ignored")
                    }
                }
                if flags.contains(.applySkuSiPolicy) {
                    log("• Apply SkuSiPolicy.p7b")
                    commands.append("cmd /c mountvol S: /S &amp;&amp; " +
                        "copy %WINDIR%\\system32\\SecureBootUpdates\\SkuSiPolicy.p7b S:\\EFI\\Microsoft\\Boot &amp;&amp; " +
                        "mountvol S: /D")
                }
                if flags.contains(.qolEnhancements) {
                    log("• QoL: Disable Fast Startup, Copilot, Recommendations, News and Teams by default")
                    commands += [
                        "reg add \"HKLM\\System\\CurrentControlSet\\Control\\Session Manager\\Power\" /v HiberbootEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\" /v ShowCopilotButton /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\WindowsCopilot\" /v TurnOffWindowsCopilot /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search\" /v SearchboxTaskbarMode /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Search\" /v SearchboxTaskbarModeCache /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\CloudContent\" /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f",
                        "reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\ContentDeliveryManager\" /v SystemPaneSuggestionsEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKCU\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Search\" /v BingSearchEnabled /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\Device Metadata\" /v PreventDeviceMetadataFromNetwork /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Dsh\" /v AllowNewsAndInterests /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\Windows Feeds\" /v EnableFeeds /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Communications\" /v ConfigureChatAutoInstall /t REG_DWORD /d 0 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Windows\\CloudContent\" /v DisableCloudOptimizedContent /t REG_DWORD /d 1 /f",
                        "reg add \"HKLM\\Software\\Policies\\Microsoft\\Edge\" /v HideFirstRunExperience /t REG_DWORD /d 1 /f",
                    ]
                    log("• QoL: More pins for the Start Menu and enable useful shortcuts")
                    commands.append("reg add \"HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\" /v Start_Layout /t REG_DWORD /d 1 /f")
                    commands.append("PowerShell -NonInteractive -WindowStyle Hidden -Command " +
                        "\"Set-ItemProperty -Path 'Registry::HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Start' " +
                        "-Name 'VisiblePlaces' -Value $([convert]::FromBase64String('ztU0LVr6Q0WC8iLm6vd3PC+zZ+PeiVVDv85h83sYqTe8JIo" +
                        "UDNaJQqCAbtm7okiCRIF1/g0IrkKL2jTtl7ZjlEqwvXRK+WhPi9ZDmAcdqLyGCHNSqlFDQp97J3ZYRlnU')) -Type 'Binary'\"")
                    log("• QoL: Restore classic context menu")
                    commands.append("reg add \"HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32\" /ve /t REG_SZ /d \"\" /f")
                }
                if !commands.isEmpty {
                    x += "      <FirstLogonCommands>\n"
                    for (i, c) in commands.enumerated() {
                        x += "        <SynchronousCommand wcm:action=\"add\">\n"
                        x += "          <Order>\(i + 1)</Order>\n"
                        x += "          <CommandLine>\(c)</CommandLine>\n"
                        x += "        </SynchronousCommand>\n"
                    }
                    x += "      </FirstLogonCommands>\n"
                }
                x += "    </component>\n"
                commands.removeAll()
            }
            if !flags.isDisjoint(with: .oobeInternationalMask), let l = locale {
                log("• Use the same regional options as this user's")
                x += comp("Microsoft-Windows-International-Core")
                x += "      <InputLocale>\(l.inputLocale)</InputLocale>\n"
                x += "      <SystemLocale>\(l.systemLocale)</SystemLocale>\n"
                x += "      <UserLocale>\(l.userLocale)</UserLocale>\n"
                x += "      <UILanguage>\(l.uiLanguage)</UILanguage>\n"
                x += "      <UILanguageFallback>\(l.uiLanguageFallback)</UILanguageFallback>\n"
                x += "    </component>\n"
            }
            if flags.contains(.disableBitLocker) {
                log("• Disable BitLocker")
                x += comp("Microsoft-Windows-SecureStartup-FilterDriver")
                x += "      <PreventDeviceEncryption>true</PreventDeviceEncryption>\n"
                x += "    </component>\n"
                x += comp("Microsoft-Windows-EnhancedStorage-Adm")
                x += "      <TCGSecurityActivationDisabled>1</TCGSecurityActivationDisabled>\n"
                x += "    </component>\n"
            }
            x += "  </settings>\n"
        }

        if !flags.isDisjoint(with: .offlineServicingMask) {
            x += "  <settings pass=\"offlineServicing\">\n"
            if flags.contains(.offlineInternalDrives) {
                log("• Set internal drives offline")
                x += comp("Microsoft-Windows-PartitionManager")
                x += "      <SanPolicy>4</SanPolicy>\n"
                x += "    </component>\n"
            }
            if flags.contains(.forceSMode) {
                log("• Enforce S Mode")
                x += comp("Microsoft-Windows-CodeIntegrity")
                x += "      <SkuPolicyRequired>1</SkuPolicyRequired>\n"
                x += "    </component>\n"
            }
            x += "  </settings>\n"
        }
        if flags.contains(.useMS2023Bootloaders) { log("• Use 'Windows CA 2023' signed bootloaders") }
        x += "</unattend>\n"
        return x
    }
}

// MARK: - ICU helpers (libicucore ships with macOS)

private typealias GetWinTZ = @convention(c) (UnsafePointer<UInt16>, Int32, UnsafeMutablePointer<UInt16>, Int32,
                                              UnsafeMutablePointer<Int32>) -> Int32
private typealias GetLCID = @convention(c) (UnsafePointer<CChar>) -> UInt32
private typealias GetLocaleForLCID = @convention(c) (UInt32, UnsafeMutablePointer<CChar>, Int32, UnsafeMutablePointer<Int32>) -> Int32

private let icu: UnsafeMutableRawPointer? = dlopen("/usr/lib/libicucore.A.dylib", RTLD_NOW)

public enum WindowsLocale {
    /// IANA → Windows time zone key name (via ICU/CLDR windowsZones).
    public static func windowsTimeZone(_ iana: String) -> String? {
        guard let icu, let sym = dlsym(icu, "ucal_getWindowsTimeZoneID") else { return nil }
        let f = unsafeBitCast(sym, to: GetWinTZ.self)
        let src = Array(iana.utf16)
        var dst = [UInt16](repeating: 0, count: 128)
        var status: Int32 = 0
        let n = src.withUnsafeBufferPointer { s in
            dst.withUnsafeMutableBufferPointer { d in
                f(s.baseAddress!, Int32(s.count), d.baseAddress!, Int32(d.count), &status)
            }
        }
        guard status <= 0, n > 0 else { return nil }
        return String(decoding: dst.prefix(Int(n)), as: UTF16.self)
    }

    /// "hu-HU" → 0x040E
    public static func lcid(_ tag: String) -> UInt32? {
        guard let icu, let sym = dlsym(icu, "uloc_getLCID") else { return nil }
        let f = unsafeBitCast(sym, to: GetLCID.self)
        let v = tag.replacingOccurrences(of: "-", with: "_").withCString { f($0) }
        return v == 0 ? nil : v
    }

    /// 0x0404 → "zh_Hant_TW" (ICU's name of an LCID)
    static func icuName(lcid: UInt32) -> String? {
        guard let icu, let sym = dlsym(icu, "uloc_getLocaleForLCID") else { return nil }
        let f = unsafeBitCast(sym, to: GetLocaleForLCID.self)
        var buf = [CChar](repeating: 0, count: 96)
        var status: Int32 = 0
        let n = f(lcid, &buf, Int32(buf.count - 1), &status)
        guard status <= 0, n > 0 else { return nil }
        return String(cString: buf)
    }

    /// An LCID of a language in a region (0x0414 nb-NO), not a neutral one (0x7C14 nb, 0x0009 en)
    static func hasRegion(lcid: UInt32) -> Bool {
        guard let p = icuName(lcid: lcid)?.split(separator: "_"), p.count > 1, let r = p.last else { return false }
        return (r.count == 2 && r.allSatisfy(\.isUppercase)) || (r.count == 3 && r.allSatisfy(\.isNumber))
    }

    /// LCIDToLocaleName: 0x040E → "hu-HU", 0x241A → "sr-Latn-RS"; Chinese keeps Windows' names without the script
    /// (0x0404 → "zh-TW", 0x1004 → "zh-SG").
    public static func localeName(lcid: UInt32) -> String? {
        guard var p = icuName(lcid: lcid)?.split(separator: "_").map(String.init) else { return nil }
        if p.count == 3 && p[0] == "zh" { p.remove(at: 1) }
        return p.joined(separator: "-")
    }

    /// The InputLocale Rufus writes: the KLID in HKCU\Keyboard Layout\Preload\1 (wue.c), "0000040e" for Hungarian.
    /// MacRufus deviation: macOS has no such key; the KLID is the default layout of the current input source's
    /// language (KLID = LCID).
    public static func inputLocale(_ tag: String) -> String {
        guard let l = lcid(tag) else { return tag }
        return String(format: "%08x", l)
    }

    /// "hu_HU" / "en-US@rg=..." → "hu-HU"
    public static func windowsTag(_ id: String) -> String {
        var s = id.split(separator: "@").first.map(String.init) ?? id
        s = s.replacingOccurrences(of: "_", with: "-")
        return s
    }
}
