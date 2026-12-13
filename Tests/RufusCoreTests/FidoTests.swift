import Foundation
import Testing
@testable import RufusCore

/// Fido.ps1 port. The replies are recorded from Microsoft's endpoints (Windows 11 26H2, edition 3813/3816), cut down
/// and scrubbed: session IDs zeroed, the w token replaced, the download links' query strings removed.
@Suite struct FidoTests {
    static let session = "00000000-0000-0000-0000-000000000000"

    static let mdt = #"function SendBack(url,callback){callback(url)}window.dfp={url:"https://ov-df.microsoft.com/?session_id=00000000-0000-0000-0000-000000000000&CustomerId=560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175&PageId=si&w=0123456789ABCDE",sessionId:"00000000-0000-0000-0000-000000000000",customerId:"560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175",dc:"westeurope"};window.dfp.doFpt=function(doc){var start,frm,src;if(true){start=Date.now();frm=doc.createElement("IFRAME");src=window.dfp.url+"&mdt="+start+"&rticks="+1796908344352;}};"#

    static let skuX64 = #"{"ValidationContainer":{"Errors":[]},"Skus":[{"Id":"27122","Language":"Arabic","LocalizedProductDisplayName":"Windows 11 Client - Build 26300.9457 Arabic","LocalizedLanguage":"Arabic","ProductDisplayName":"Windows 11 Client - Build 26300.9457"},{"Id":"27131","Language":"English","LocalizedProductDisplayName":"Windows 11 Client - Build 26300.9457 English","LocalizedLanguage":"English (United States)","ProductDisplayName":"Windows 11 Client - Build 26300.9457"},{"Id":"27132","Language":"English (United Kingdom)","LocalizedProductDisplayName":"Windows 11 Client - Build 26300.9457 English International","LocalizedLanguage":"English International","ProductDisplayName":"Windows 11 Client - Build 26300.9457"},{"Id":"27140","Language":"Hungarian","LocalizedProductDisplayName":"Windows 11 Client - Build 26300.9457 Hungarian","LocalizedLanguage":"Hungarian","ProductDisplayName":"Windows 11 Client - Build 26300.9457"}]}"#
    static let skuARM64 = #"{"ValidationContainer":{"Errors":[]},"Skus":[{"Id":"27201","Language":"English","LocalizedProductDisplayName":"Windows 11 Client ARM64 - Build 26300.9457 English","LocalizedLanguage":"English (United States)","ProductDisplayName":"Windows 11 Client ARM64 - Build 26300.9457"},{"Id":"27209","Language":"Hungarian","LocalizedProductDisplayName":"Windows 11 Client ARM64 - Build 26300.9457 Hungarian","LocalizedLanguage":"Hungarian","ProductDisplayName":"Windows 11 Client ARM64 - Build 26300.9457"}]}"#
    static let linksX64 = #"{"ProductDownloadOptions":[{"Name":"Windows 11 Client - Build 26300.9457 English","Uri":"https://software.download.prss.microsoft.com/dbazure/Windows11_Client_x64_en-us_26300_9457.iso","ProductDisplayName":"Windows 11 Client - Build 26300.9457","Language":"English","LocalizedProductDisplayName":"Windows 11 Client - Build 26300.9457 English","LocalizedLanguage":"English (United States)","DownloadType":1}],"ProductDownload":{},"ValidationContainer":{"Errors":[]},"DownloadExpirationDatetime":"2026-12-11T12:00:00Z"}"#
    static let linksARM64 = #"{"ProductDownloadOptions":[{"Name":"Windows 11 Client ARM64 - Build 26300.9457 English","Uri":"https://software.download.prss.microsoft.com/dbazure/Windows11_Client_arm64_en-us_26300_9457.iso","DownloadType":2}],"ValidationContainer":{"Errors":[]}}"#
    /// The shape of the error replies Fido handles ($r.Errors); type 9 is the 715-123130 ban
    static let banned = #"{"Errors":[{"Key":"ErrorSettings.SentinelReject","Value":"Sentinel marked this request as rejected.","Type":9}],"ValidationContainer":{"Errors":[]}}"#

    @Test func dataAndReleaseNames() {
        let v = RufusFido.windowsVersions
        #expect(v.map(\.name) == ["Windows 11", "Windows 10", "UEFI Shell 2.2", "UEFI Shell 2.0"])
        #expect(RufusFido.releases(v[0]) == ["\u{200E}26H2 (Build 26300.9457 - 2026.09)\u{200E}"])
        #expect(v[2].releases.count == 13 && v[2].isUEFIShell && !v[0].isUEFIShell)
        // China editions only with a Chinese locale
        #expect(RufusFido.editions(v[0].releases[0], locale: "hu-HU").map(\.ids) == [[3813, 3816]])
        #expect(RufusFido.editions(v[0].releases[0], locale: "zh-CN").count == 3)
    }

    @Test func translation() {
        #expect(RufusFido.english.count == RufusFido.locMessages.count + 1)
        #expect(RufusFido.localized(["en-US", "x"]) == nil)
        let l = RufusFido.localized(["hu-HU", "Verzió", "Kiadás"])
        #expect(l?.count == RufusFido.english.count)
        #expect(RufusFido.translate("Release", l) == "Kiadás")
        #expect(RufusFido.translate("Edition", l) == "Edition")      // missing → English
        #expect(RufusFido.translate("Release", nil) == "Release")
        #expect(RufusFido.translate("Nope", l) == "(Untranslated)")
    }

    @Test func urls() {
        let s = Self.session
        #expect(FidoScriptData.builtIn.tagsURL(session: s) == "https://vlscppe.microsoft.com/tags?org_id=y6jn8c31&session_id=\(s)")
        #expect(FidoScriptData.builtIn.mdtURL(session: s) ==
                "https://ov-df.microsoft.com/mdt.js?instanceId=560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175&PageId=si&session_id=\(s)")
        #expect(FidoScriptData.builtIn.ovdfReplyURL(session: s, w: "ABC", mdt: 1700000000000, rticks: "42") ==
                "https://ov-df.microsoft.com/?session_id=\(s)&CustomerId=560dc9f3-1aa5-4a2f-b63c-9e18f8d0e175&PageId=si&w=ABC&mdt=1700000000000&rticks=42")
        #expect(FidoScriptData.builtIn.skuInfoURL(edition: 3813, locale: "en-US", session: s) ==
                "https://www.microsoft.com/software-download-connector/api/getskuinformationbyproductedition?profile=606624d44113&productEditionId=3813&SKU=undefined&friendlyFileName=undefined&Locale=en-US&sessionID=\(s)")
        #expect(FidoScriptData.builtIn.downloadLinksURL(sku: "27131", locale: "en-US", session: s) ==
                "https://www.microsoft.com/software-download-connector/api/GetProductDownloadLinksBySku?profile=606624d44113&productEditionId=undefined&SKU=27131&friendlyFileName=undefined&Locale=en-US&sessionID=\(s)")
    }

    @Test func mdtParsing() {
        let r = FidoScriptData.builtIn.parseMdt(Self.mdt)
        #expect(r?.w == "0123456789ABCDE")
        #expect(r?.rticks == "1796908344352")
        #expect(FidoScriptData.builtIn.parseMdt("window.dfp={}") == nil)
    }

    @Test func languagesFromTwoEditions() throws {
        let x64 = try #require(RufusFido.parseSkuInfo(Data(Self.skuX64.utf8)))
        let arm = try #require(RufusFido.parseSkuInfo(Data(Self.skuARM64.utf8)))
        #expect(x64.errors.isEmpty && x64.skus.count == 4)
        var langs: [RufusFido.Language] = []
        RufusFido.merge(x64.skus, session: 0, into: &langs)
        RufusFido.merge(arm.skus, session: 1, into: &langs)
        #expect(langs.map(\.name) == ["Arabic", "English", "English (United Kingdom)", "Hungarian"])
        #expect(langs[1].displayName == "English (United States)")
        #expect(langs[1].data.map(\.session) == [0, 1] && langs[1].data.map(\.sku) == ["27131", "27201"])
        #expect(langs[0].data.count == 1)
        // Select-Language
        #expect(RufusFido.defaultLanguage(langs, sysLocale: "hu-HU", locale: "hu-HU") == 3)
        // Fido keeps the last match: on en-US, "English (United Kingdom)" also matches the en* rule
        #expect(RufusFido.defaultLanguage(Array(langs.prefix(2)), sysLocale: "en-US", locale: "en-US") == 1)
        #expect(RufusFido.defaultLanguage(langs, sysLocale: "en-US", locale: "en-US") == 2)
        #expect(RufusFido.defaultLanguage(langs, sysLocale: "en-GB", locale: "en-US") == 2)
        #expect(RufusFido.defaultLanguage(langs, sysLocale: "xx-XX", locale: "en-US") == 0)
        #expect(RufusFido.parseSkuInfo(Data("<html>".utf8)) == nil)
    }

    @Test func downloadLinks() throws {
        let a = try #require(RufusFido.parseDownloadLinks(Data(Self.linksX64.utf8)))
        let b = try #require(RufusFido.parseDownloadLinks(Data(Self.linksARM64.utf8)))
        let links = (a.options + b.options).map { RufusFido.Link(arch: RufusFido.archName($0.type), url: $0.uri) }
        #expect(links.map(\.arch) == ["x64", "ARM64"])
        #expect(links[1].url.hasSuffix("Windows11_Client_arm64_en-us_26300_9457.iso"))
        #expect(RufusFido.defaultLink(links, platformArch: "ARM64") == 1)
        #expect(RufusFido.defaultLink(links, platformArch: "x64") == 0)
        let e = try #require(RufusFido.parseDownloadLinks(Data(Self.banned.utf8)))
        #expect(e.errors == [RufusFido.APIError(type: 9, value: "Sentinel marked this request as rejected.")])
        #expect(e.options.isEmpty)
    }

    @Test func banMessage() {
        let page = "<html>\n<input id=\"msg-01\" type=\"hidden\" value=\"We are unable to complete your request at this time. &lt;a href='x'>Message Code: 715-123130&lt;/a>   Transaction\"/>\n</html>"
        #expect(RufusFido.parse715Message(page) == "We are unable to complete your request at this time. Message Code: 715-123130 Transaction")
        #expect(RufusFido.parse715Message("<input id=\"msg-01\" type=\"hidden\" value=\"Other\"/>") == nil)
        #expect(RufusFido.banMessage.hasSuffix("session ID "))
    }

    @Test func uefiShell() throws {
        let v = RufusFido.windowsVersions[2]
        let r = RufusFido.uefiShell(v, release: 4, edition: 0)
        #expect(r.iso == "https://github.com/pbatard/UEFI-Shell/releases/download/24H2/UEFI-Shell-2.2-24H2-RELEASE.iso")
        #expect(r.versionXML == "https://github.com/pbatard/UEFI-Shell/releases/download/24H2/Version.xml")
        #expect(RufusFido.uefiShell(RufusFido.windowsVersions[3], release: 0, edition: 1).iso ==
                "https://github.com/pbatard/UEFI-Shell/releases/download/4.632/UEFI-Shell-2.0-4.632-DEBUG.iso")
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><release><name>24H2 (edk2-stable202411)</name><shell_version>2.2</shell_version><supported_archs><arch>X64</arch><arch>IA32</arch><arch>AARCH64</arch></supported_archs></release>"
        #expect(RufusFido.parseSupportedArchs(Data(xml.utf8)) == "X64, IA32, AARCH64")
        #expect(RufusFido.parseSupportedArchs(Data("not xml <".utf8)) == nil)
    }

    /// Invoke-WebRequest's errors; a 200 whose body was cut short (transport error, or over the cap) is one too.
    @Test func webRequestErrors() {
        #expect(RufusFido.webRequestError(status: 200, error: nil, tooLarge: false, redirects: true) == nil)
        #expect(RufusFido.webRequestError(status: 0, error: "The request timed out.", tooLarge: false, redirects: true) == "The operation has timed out.")
        #expect(RufusFido.webRequestError(status: 0, error: "x", tooLarge: false, redirects: true) == "Unable to connect to the remote server: x")
        // Offline (Fido 1.72 in Windows 11 without a network, at the vlscppe request)
        #expect(RufusFido.webRequestError(status: 0, error: "A server with the specified hostname could not be found.", code: -1003,
                                          host: "vlscppe.microsoft.com", tooLarge: false, redirects: true)
                == "The remote name could not be resolved: 'vlscppe.microsoft.com'")
        #expect(RufusFido.webRequestError(status: 302, error: nil, tooLarge: false, redirects: false)?.hasPrefix("The maximum redirection") == true)
        #expect(RufusFido.webRequestError(status: 404, error: nil, tooLarge: false, redirects: true) == "The remote server returned an error: (404) Not Found.")
        #expect(RufusFido.webRequestError(status: 200, error: "The network connection was lost.", tooLarge: false, redirects: true)
                == "Unable to read data from the transport connection: The network connection was lost.")
        #expect(RufusFido.webRequestError(status: 200, error: nil, tooLarge: true, redirects: true)?.hasPrefix("Unable to read data") == true)
    }
}
