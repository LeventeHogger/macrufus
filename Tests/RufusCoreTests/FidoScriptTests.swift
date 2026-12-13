import Foundation
import Security
import Testing
@testable import RufusCore

/// The Fido script Rufus downloads for each session (net.c:883-918) and the data the port takes from it.
@Suite struct FidoScriptTests {
    /// A synthetic script with the structure of Fido.ps1 1.72 (the parts FidoScript reads, comments and the
    /// PowerShell quirks included: the missing comma between two version entries, a comment inside a release).
    static let script = #"""
    # Fido v1.72 - ISO Downloader, for Microsoft Windows and UEFI Shell
    # Copyright notice

    #region Parameters
    param(
    	[string]$Locale = "en-US"
    )
    #endregion

    try {
    #region Data
    $WindowsVersions = @(
    	@(
    		@("Windows 11", "windows11"),
    		@(
    			"26H2 (Build 26300.9457 - 2026.09)",
    			# Thanks to Microsoft's hare-brained decision not to treat ARM64 as a CPU arch,
    			# like they did for x86 and x64, we have to handle multiple IDs for each release...
    			@("Windows 11 Home/Pro/Edu", @(3813, 3816)),
    			@("Windows 11 Home China ", @(3814, 3817)),
    			@("Windows 11 Pro China ", @(3815, 3818))
    		)
    	),
    	@(
    		@("Windows 10", "Windows10ISO"),
    		@(
    			"22H2 v1 (Build 19045.2965 - 2023.05)",
    			@("Windows 10 Home/Pro/Edu", 2618),
    			@("Windows 10 Home China ", 2378)
    		)
    	)
    	@(
    		@("UEFI Shell 2.2", "UEFI_SHELL 2.2"),
    %UEFI22%
    	),
    	@(
    		@("UEFI Shell 2.0", "UEFI_SHELL 2.0"),
    		@(
    			"4.632 [20100426]",
    			@("Release", 0)
    		)
    	)
    )
    #endregion

    #region Functions
    function Check-Locale
    {
    	try {
    		$url = "https://www.microsoft.com/" + $QueryLocale + "/software-download/windows11"
    		Invoke-WebRequest -UseBasicParsing -TimeoutSec $DefaultTimeout -MaximumRedirection 0 $url | Out-Null
    	} catch {
    		$script:QueryLocale = "en-US"
    	}
    }

    function Get-Windows-Languages([int]$SelectedVersion, [object]$SelectedEdition)
    {
    	$langs = @()
    	if ($WindowsVersions[$SelectedVersion][0][1].StartsWith("UEFI_SHELL")) {
    		$langs += @(New-Object PsObject -Property @{ DisplayName = "English (US)"; Name = "en-us"; Data = @($null) })
    	} else {
    		foreach ($EditionId in $SelectedEdition) {
    			$SessionId[$SessionIndex] = [guid]::NewGuid()
    			$url = "https://vlscppe.microsoft.com/tags"
    			$url += "?org_id=" + $OrgId
    			$url += "&session_id=" + $SessionId[$SessionIndex]
    			$url = "https://ov-df.microsoft.com/mdt.js"
    			$url += "?instanceId=" + $InstanceId
    			$url += "&PageId=si"
    			$url += "&session_id=" + $SessionId[$SessionIndex]
    			try {
    				$r = Invoke-RestMethod -UseBasicParsing -TimeoutSec $DefaultTimeout -MaximumRedirection 0 $url
    				if ($r -match '[?&]w=([A-F0-9]+)') {
    					$w = $matches[1]
    				}
    				if ($r -match 'rticks\=\"\+?(\d+)') {
    					$rticks = $matches[1]
    				}
    			} catch {
    				return @()
    			}
    			$url = "https://ov-df.microsoft.com/"
    			$url += "?session_id=" + $SessionId[$SessionIndex]
    			$url += "&CustomerId=" + $InstanceId
    			$url += "&PageId=si"
    			$url += "&w=" + $w
    			$url += "&mdt=" + [DateTimeOffset]::Now.ToUnixTimeMilliSeconds()
    			$url += "&rticks=" + $rticks
    			$url = "https://www.microsoft.com/software-download-connector/api/getskuinformationbyproductedition"
    			$url += "?profile=" + $ProfileId
    			$url += "&productEditionId=" + $EditionId
    			$url += "&SKU=undefined"
    			$url += "&friendlyFileName=undefined"
    			$url += "&Locale=" + $QueryLocale
    			$url += "&sessionID=" + $SessionId[$SessionIndex]
    		}
    	}
    	return $langs
    }

    function Get-Windows-Download-Links([int]$SelectedVersion, [int]$SelectedRelease, [object]$SelectedEdition)
    {
    	$links = @()
    	if ($WindowsVersions[$SelectedVersion][0][1].StartsWith("UEFI_SHELL")) {
    		$tag = $WindowsVersions[$SelectedVersion][$SelectedRelease][0].Split(' ')[0]
    		$url = "https://github.com/pbatard/UEFI-Shell/releases/download/" + $tag
    		$link = $url + "/UEFI-Shell-" + $shell_version + "-" + $tag
    		$url += "/Version.xml"
    	} else {
    		foreach ($Entry in $SelectedLanguage.Data) {
    			$url = "https://www.microsoft.com/software-download-connector/api/GetProductDownloadLinksBySku"
    			$url += "?profile=" + $ProfileId
    			$url += "&productEditionId=undefined"
    			$url += "&SKU=" + $Entry.SkuId
    			$url += "&friendlyFileName=undefined"
    			$url += "&Locale=" + $QueryLocale
    			$url += "&sessionID=" + $SessionId[$Entry.SessionIndex]
    			try {
    				# Must add a referer for this request, else Microsoft's servers may deny it
    				$ref = "https://www.microsoft.com/software-download/windows11"
    				if ($r.Errors) {
    					if ( $r.Errors[0].Type -eq 9) {
    						throw $msg
    					}
    				}
    			} catch {
    				return @()
    			}
    		}
    	}
    	return $links
    }
    #endregion

    #region Globals
    $ErrorActionPreference = "Stop"
    $DefaultTimeout = 30
    $ltrm = "x"
    $OrgId = "y6jn8c31"
    $ProfileId = "606624d44113"
    $InstanceId = "560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175"
    #endregion
    } catch {
    	exit 0
    }

    # SIG # Begin signature block
    # MIIkWAYJKoZIhvcNAQcCoIIkSTCCJEUCAQExDzANBglghkgBZQMEAgEFADB5Bgor
    # SIG # End signature block
    """#

    static var uefi22: String {
        ["26H2 (edk2-stable202608)", "26H1 (edk2-stable202602)", "25H2 (edk2-stable202511)", "25H1 (edk2-stable202505)",
         "24H2 (edk2-stable202411)", "24H1 (edk2-stable202405)", "23H2 (edk2-stable202311)", "23H1 (edk2-stable202305)",
         "22H2 (edk2-stable202211)", "22H1 (edk2-stable202205)", "21H2 (edk2-stable202108)", "21H1 (edk2-stable202105)",
         "20H2 (edk2-stable202011)"].map {
            "\t\t@(\n\t\t\t\"\($0)\",\n\t\t\t@(\"Release\", 0),\n\t\t\t@(\"Debug\", 1)\n\t\t)"
        }.joined(separator: ",\n")
    }

    static func make(_ edit: (String) -> String = { $0 }) -> Data {
        Data(("\u{FEFF}" + edit(script.replacingOccurrences(of: "%UEFI22%", with: uefi22))).utf8)
    }

    /// A comparable form of the version table
    static func flat(_ v: [RufusFido.WindowsVersion]) -> [String] {
        v.flatMap { w in
            ["\(w.name)|\(w.pageType)"] + w.releases.flatMap { r in
                ["  \(r.name)"] + r.editions.map { "    \($0.name)=\($0.ids)" }
            }
        }
    }

    static func same(_ a: FidoScriptData, _ b: FidoScriptData) -> Bool {
        flat(a.windowsVersions) == flat(b.windowsVersions) && a.localePage == b.localePage && a.tags == b.tags
            && a.mdt == b.mdt && a.ovdfReply == b.ovdfReply && a.skuInfo == b.skuInfo && a.downloadLinks == b.downloadLinks
            && a.referer == b.referer && a.mdtWPattern == b.mdtWPattern && a.mdtRticksPattern == b.mdtRticksPattern
            && a.banErrorType == b.banErrorType
    }

    /// The 1.72 structure gives exactly the built-in data
    @Test func parsesTheFido172Structure() throws {
        let d = try FidoScript.parse(Self.make())
        #expect(d.version == "1.72")
        #expect(d.windowsVersions.map(\.name) == ["Windows 11", "Windows 10", "UEFI Shell 2.2", "UEFI Shell 2.0"])
        #expect(Self.flat(d.windowsVersions) == Self.flat(FidoScriptData.builtIn.windowsVersions))
        #expect(Self.same(d, .builtIn))
        let s = FidoTests.session
        #expect(d.skuInfoURL(edition: 3813, locale: "hu-HU", session: s)
                == FidoScriptData.builtIn.skuInfoURL(edition: 3813, locale: "hu-HU", session: s))
        #expect(d.parseMdt(FidoTests.mdt)?.rticks == "1796908344352")
    }

    /// What a newer script changes reaches the requests: a new release, other IDs, another query parameter.
    @Test func newerScriptsAreFollowed() throws {
        let d = try FidoScript.parse(Self.make {
            $0.replacingOccurrences(of: "# Fido v1.72", with: "# Fido v1.80")
                .replacingOccurrences(of: "\t\t@(\n\t\t\t\"26H2 (Build 26300.9457 - 2026.09)\",",
                                      with: "\t\t@(\n\t\t\t\"27H1 (Build 26500.1000 - 2027.03)\",\n"
                                        + "\t\t\t@(\"Windows 11 Home/Pro/Edu\", @(4001, 4002))\n\t\t),\n"
                                        + "\t\t@(\n\t\t\t\"26H2 (Build 26300.9457 - 2026.09)\",")
                .replacingOccurrences(of: #"$ProfileId = "606624d44113""#, with: #"$ProfileId = "abcdef012345""#)
                .replacingOccurrences(of: #"$url += "&SKU=" + $Entry.SkuId"#,
                                      with: "$url += \"&SKU=\" + $Entry.SkuId\n\t\t\t$url += '&new=1'")
        })
        #expect(d.version == "1.80")
        let w11 = d.windowsVersions[0]
        #expect(w11.releases.map(\.name) == ["27H1 (Build 26500.1000 - 2027.03)", "26H2 (Build 26300.9457 - 2026.09)"])
        #expect(w11.releases[0].editions == [RufusFido.Edition(name: "Windows 11 Home/Pro/Edu", ids: [4001, 4002])])
        #expect(d.skuInfoURL(edition: 4001, locale: "en-US", session: "S").contains("profile=abcdef012345&productEditionId=4001&"))
        #expect(d.downloadLinksURL(sku: "9", locale: "en-US", session: "S")
                == "https://www.microsoft.com/software-download-connector/api/GetProductDownloadLinksBySku?profile=abcdef012345"
                + "&productEditionId=undefined&SKU=9&new=1&friendlyFileName=undefined&Locale=en-US&sessionID=S")
    }

    /// A script whose requests no longer have the port's shape is not used (the built-in data is)
    @Test func scriptsThePortCannotFollowAreRefused() {
        func refused(_ edit: @escaping (String) -> String) -> String? {
            do { _ = try FidoScript.parse(Self.make(edit)); return nil } catch { return "\(error)" }
        }
        #expect(refused { $0.replacingOccurrences(of: "# Fido v1.72", with: "# Something") }?.contains("not a Fido script") == true)
        #expect(refused { $0.replacingOccurrences(of: "$WindowsVersions = @(", with: "$Versions = @(") }?.contains("not found") == true)
        // A request this port does not make
        #expect(refused {
            $0.replacingOccurrences(of: "\t\t\t$url = \"https://ov-df.microsoft.com/\"\n",
                                    with: "\t\t\t$url = \"https://example.com/x\"\n\t\t\t$url = \"https://ov-df.microsoft.com/\"\n")
        }?.contains("5 requests") == true)
        // A value the port does not know how to fill in
        #expect(refused { $0.replacingOccurrences(of: "\"&PageId=si\"\n\t\t\t$url += \"&w=\"", with: "\"&PageId=\" + $Page\n\t\t\t$url += \"&w=\"") }?
                .contains("$Page") == true)
        // A value in the wrong request
        #expect(refused { $0.replacingOccurrences(of: "$url += \"?org_id=\" + $OrgId", with: "$url += \"?org_id=\" + $Entry.SkuId") }?
                .contains("tags") == true)
        // Expanding strings and code in the table
        #expect(refused { $0.replacingOccurrences(of: #""Windows 10 Home/Pro/Edu""#, with: #""Windows $x""#) } != nil)
        #expect(refused { $0.replacingOccurrences(of: "@(\"Windows 10 Home/Pro/Edu\", 2618)", with: "@(\"W\", (Get-Id))") } != nil)
        #expect(refused { $0.replacingOccurrences(of: "rticks = $matches[1]", with: "ticks = $matches[1]") }?.contains("mdt.js") == true)
        #expect(refused { $0.replacingOccurrences(of: "$ref = ", with: "$referer = ") }?.contains("Referer") == true)
    }

    /// @() unrolls each statement's value, as PowerShell does
    @Test func powerShellArrays() throws {
        func parse(_ s: String) throws -> [PSValue] {
            var p = PSArrayParser(Array(s.unicodeScalars))
            return try p.parseArrayBody()
        }
        #expect(try parse("@(1,2)\n@(3,4))").count == 4)
        #expect(try parse("@(1,2), @(3,4))").count == 2)
        #expect(try parse("@(1,\n  # c\n  2); 'it''s', \"a`tb\")") == [.int(1), .int(2), .string("it's"), .string("a\tb")])
        #expect(try parse("<# block #> @(@(1)))") == [.int(1)])
        #expect(throws: FidoScript.Failure.self) { try parse("@(1,2)") }
        #expect(throws: FidoScript.Failure.self) { try parse("$a)") }
    }

    // MARK: The signed download

    /// "# Fido v9.99 - synthetic test script\n$OrgId = \"test\"\n", LZMA (xz --format=lzma), with its size in the header
    static let lzma = Data(base64Encoded: "XQAAAAQ1AAAAAAAAAAARiAVIYZYUYSiFNsMUB7qd52OiPFF05ODNy7uo3k1PcBsw9jnI56mNvtnUJMANLYLtR7XlinJ01l/8M8AA")!

    static func testKey() throws -> (SecKey, SecKey) {
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let priv = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, nil))
        return (priv, try #require(SecKeyCopyPublicKey(priv)))
    }

    static func sign(_ d: Data, _ key: SecKey) throws -> Data {
        try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, d as CFData, nil) as Data?)
    }

    @Test func signedLZMAScript() throws {
        let (priv, pub) = try Self.testKey()
        let sig = try Self.sign(Self.lzma, priv)
        var log: [String] = []
        let script = FidoScript.unpack(Self.lzma, signature: sig, key: pub) { log.append($0) }
        #expect(script.map { String(decoding: $0, as: UTF8.self) } == "# Fido v9.99 - synthetic test script\n$OrgId = \"test\"\n")
        #expect(log == ["Download signature is valid ✓"])
        // Another file, a bad or short signature, Rufus' key (the test key signed it)
        var tampered = Self.lzma; tampered[20] ^= 1
        for (data, s, k) in [(tampered, sig, Optional(pub)), (Self.lzma, Data(sig.prefix(255)), pub), (Self.lzma, sig, nil)] {
            log = []
            #expect(FidoScript.unpack(data, signature: s, key: k) { log.append($0) } == nil)
            #expect(log == ["FATAL: Download signature is invalid ✗"])
        }
        // A size header that does not match what comes out, or over 1 MB
        for size: UInt64 in [54, 1 << 20] {
            var d = Self.lzma
            withUnsafeBytes(of: size.littleEndian) { d.replaceSubrange(5..<13, with: $0) }
            log = []
            #expect(FidoScript.unpack(d, signature: try Self.sign(d, priv), key: pub) { log.append($0) } == nil)
            #expect(log.last == "FATAL: Could not uncompressed download script")
        }
    }

    /// Manual check against the real script: MACRUFUS_TEST_FIDO_LZMA=<Fido.ps1.lzma, its .sig next to it>, as
    /// downloaded from the URL of Fido.ver. It must be signed with Rufus' key and give the built-in data (1.72) or
    /// a newer table.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACRUFUS_TEST_FIDO_LZMA"] != nil))
    func realScript() throws {
        let path = ProcessInfo.processInfo.environment["MACRUFUS_TEST_FIDO_LZMA"]!
        let lzma = try Data(contentsOf: URL(fileURLWithPath: path))
        let sig = try Data(contentsOf: URL(fileURLWithPath: path + ".sig"))
        let script = try #require(FidoScript.unpack(lzma, signature: sig) { print($0) })
        let d = try FidoScript.parse(script)
        print("Fido \(d.version): " + Self.flat(d.windowsVersions).joined(separator: "\n"))
        if d.version == RufusFido.version { #expect(Self.same(d, .builtIn)) }
    }
}
