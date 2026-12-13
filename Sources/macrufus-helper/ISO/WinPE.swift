import Foundation
import RufusCore

/// wue.c SetupWinPE(): XP/2003 WinPE (i386/amd64/minint) BIOS boot fixup.
enum WinPE {
    static let winpeI386: UInt16 = 0x0007, winpeAMD64: UInt16 = 0x0023, winpeMinint: UInt16 = 0x01C0

    static func setup(_ t: VolumeTarget, report: ImgReport, log: (String) -> Void) throws -> Bool {
        let basedir = ["i386", "amd64", "minint"]
        let patchOrg = ["\\minint\\txtsetup.sif", "\\minint\\system32\\"]
        let patchRep = [["\\i386\\txtsetup.sif", "\\i386\\system32\\"], ["\\amd64\\txtsetup.sif", "\\amd64\\system32\\"]]
        let setupsrcdev = "SetupSourceDevice = \"\\device\\harddisk1\\partition1\""
        let winNtBt = "$win_nt$.~bt", rdiskZero = "rdisk(0)"
        let root = t.displayRoot
        var index = 0
        if (report.winpe & winpeAMD64) == winpeAMD64 { index = 1 } else if (report.winpe & winpeMinint) == winpeMinint { index = 2 }

        // Copy of ntdetect.com in root (CopyFileA(..., TRUE): never overwrite)
        _ = try? t.copyFile("\(basedir[2 * (index / 2)])/ntdetect.com", "ntdetect.com", failIfExists: true)
        if !report.usesMinint {
            let src = "\(basedir[index])/txtsetup.sif"
            if (try? t.copyFile(src, "txtsetup.sif", failIfExists: true)) != true {
                log("Did not copy \(root)/\(src) as \(root)/txtsetup.sif")
            }
            guard let d = try t.readFile("txtsetup.sif"),
                  let n = RufusParser.insertSectionData(d, section: "[SetupData]", insert: setupsrcdev, dos2unix: false) else {
                log("Failed to add SetupSourceDevice in \(root)/txtsetup.sif")
                return false
            }
            try t.writeFile("txtsetup.sif", n)
            log("Successfully added '\(setupsrcdev)' to \(root)/txtsetup.sif")
        }
        let ldr = "\(basedir[2 * (index / 2)])/setupldr.bin"
        if (try? t.copyFile(ldr, "BOOTMGR", failIfExists: true)) != true {
            log("Did not copy \(root)/\(ldr) as \(root)/BOOTMGR")
        }
        if report.winpe & winpeMinint != 0 {
            if report.usesMinint {
                log("Detected \\minint directory with /minint option: nothing to patch")
                return true
            } else if report.winpe & (winpeI386 | winpeAMD64) == 0 {
                log("Detected \\minint directory only but no /minint option: not sure what to do")
            }
            return false
        }
        guard let data = try t.readFile("BOOTMGR") else {
            log("Could not open \(root)/BOOTMGR for patching")
            return false
        }
        guard data.count >= 64 else {
            log("File \(root)/BOOTMGR is too small to patch")
            return false
        }
        var b = [UInt8](data) + [0]
        let size = data.count
        func cstr(_ i: Int) -> String {
            var e = i
            while e < b.count && b[e] != 0 { e += 1 }
            return String(decoding: b[i..<e], as: UTF8.self)
        }
        func strnicmp(_ i: Int, _ s: String, _ n: Int) -> Bool {
            let a = Array(s.utf8)
            for k in 0..<n {
                guard i + k < b.count else { return false }
                let x = b[i + k], y = a[k]
                let lx = (x >= 0x41 && x <= 0x5A) ? x + 0x20 : x, ly = (y >= 0x41 && y <= 0x5A) ? y + 0x20 : y
                if lx != ly { return false }
                if x == 0 { return true }
            }
            return true
        }
        func strcpy(_ i: Int, _ s: String) {
            for (k, c) in s.utf8.enumerated() where i + k < b.count { b[i + k] = c }
            if i + s.utf8.count < b.count { b[i + s.utf8.count] = 0 }
        }
        log("Patching file \(root)/BOOTMGR")
        if size > 0x2061 && b[0x2060] == 0x74 && b[0x2061] == 0x03 {
            b[0x2060] = 0xEB; b[0x2061] = 0x1A
            log("  0x00002060: 0x74 0x03 -> 0xEB 0x1A (disable Win2k3 CRC check)")
        }
        var i = 1
        while i < size - 32 {
            for j in 0..<patchOrg.count where strnicmp(i, patchOrg[j], patchOrg[j].utf8.count - 1) {
                let rep = patchRep[index][j]
                log(String(format: "  0x%08X: '%@' -> '%@'", i, cstr(i), rep))
                strcpy(i, rep)
                i += max(patchOrg[j].utf8.count, rep.utf8.count)
            }
            i += 1
        }
        if !report.usesMinint {
            for i in 0..<(size - 32) {
                if strnicmp(i, rdiskZero, rdiskZero.utf8.count - 1) {
                    b[i + 6] = 0x31
                    log(String(format: "  0x%08X: '%@' -> 'rdisk(%c)'", i, rdiskZero, Int32(b[i + 6])))
                }
                if strnicmp(i, winNtBt, winNtBt.utf8.count - 1) {
                    let tail = cstr(i + winNtBt.utf8.count)
                    log(String(format: "  0x%08X: '%@' -> '%@%@'", i, cstr(i), basedir[index], tail))
                    let keep = b[i + winNtBt.utf8.count]
                    strcpy(i, basedir[index])
                    b[i + basedir[index].utf8.count] = keep
                    b[i + basedir[index].utf8.count + 1] = 0
                }
            }
        }
        // Written in place (the size does not change)
        try t.writeFile("BOOTMGR", Data(b[0..<size]))
        return true
    }
}
