import Foundation
import RufusCore

/// hash.c UpdateMD5Sum(): refresh the sums of the files Rufus modified and, for UEFI media validation, install
/// the uefi-md5sum bootloaders (Resources/md5/boot<arch>.efi) in front of the original ones.
enum MD5Sum {
    static func update(_ t: VolumeTarget, name: String, report: ImgReport, validate: Bool, modifiedFiles: [String],
                       totalBytes: UInt64, size: SizeUnits, log: (String) -> Void) {
        guard report.hasMD5sum != 0 || validate else { return }
        let root = t.displayRoot
        let mdPath = "\(root)/\(name)"
        guard let d0 = try? t.readFile(name), !d0.isEmpty, d0.count <= 64 << 20 else { return }
        var md5 = [UInt8](d0)
        var header = true
        func isHex(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46) }
        for f in modifiedFiles {
            // strstr(md5_data, "/path")
            let needle = Array(f.utf8)
            guard let found = RufusParser.firstIndex(of: needle, in: md5) else { continue }
            if header { log("Updating \(mdPath):"); header = false }
            log("● \(f)")
            var c = MD5Context()
            _ = try? t.v.read(String(f.dropFirst())) { c.update($0) }
            var pos = found
            while pos > 0 && md5[pos - 1] != 0x0A { pos -= 1 }
            var j = 0
            while j < 32 && pos + j < md5.count && isHex(md5[pos + j]) { j += 1 }
            if j < 32 {
                log("  Invalid MD5 sum entry - Ignored")
                continue
            }
            let hex = Array(c.finalHex().utf8)
            md5.replaceSubrange(pos..<(pos + 32), with: hex)
        }

        if validate {
            var out = [UInt8]()
            if totalBytes != 0 { out += Array(String(format: "# md5sum_totalbytes = 0x%llx\n", totalBytes).utf8) }
            // Install the MD5Sum bootloader(s)
            for a in RufusISO.efiArchname.dropFirst() {
                let p1 = "efi/boot/boot\(a).efi", p2 = "efi/boot/boot\(a)_original.efi"
                guard t.exists(p1) else { continue }
                let res = FileManager.default.contents(atPath: Paths.resource("md5/boot\(a).efi").path)
                guard let res, (try? t.rename(p1, p2)) != nil else {
                    log("Could not rename: \(root)/\(p1) → \(root)/\(p2)")
                    continue
                }
                log("Renamed: \(root)/\(p1) → \(root)/\(p2)")
                do {
                    let s = try t.createFile(p1, size: UInt64(res.count))
                    do {
                        try res.withUnsafeBytes { try s.write($0) }
                        try s.close()
                    } catch {
                        log("Could not write '\(root)/\(p1)': \(error).")
                        try? s.close()
                        try? t.remove(p1)
                        try? t.rename(p2, p1)
                        continue
                    }
                } catch {
                    log("Could not create '\(root)/\(p1)': \(error).")
                    try? t.rename(p2, p1)
                    continue
                }
                log("Created: \(root)/\(p1) (\(size.format(UInt64(res.count))))")   // hash.c:2572
            }
            // Rename the original bootloaders if present in md5sum.txt (case-insensitive " ./efi/boot/boot")
            let key = Array(" ./efi/boot/boot".utf8)
            var s = 0, p = 0
            func lowerEq(_ i: Int) -> Bool {
                guard i + key.count <= md5.count else { return false }
                for k in 0..<key.count {
                    let x = md5[i + k], y = key[k]
                    let lx = (x >= 0x41 && x <= 0x5A) ? x + 0x20 : x
                    if lx != y { return false }
                }
                return true
            }
            while p + key.count <= md5.count {
                guard lowerEq(p) else { p += 1; continue }
                for a in RufusISO.efiArchname.dropFirst() {
                    let bn = Array("boot\(a).efi".utf8)
                    let end = p + 12 + bn.count
                    guard end < md5.count, md5[end] == 0x0A else { continue }
                    let name = String(decoding: md5[(p + 12)..<end], as: UTF8.self)
                    if name.caseInsensitiveCompare("boot\(a).efi") == .orderedSame {
                        out += md5[s..<(end - 4)]
                        out += Array("_original.efi\n".utf8)
                        s = end + 1
                    }
                }
                p += 12
            }
            out += md5[s...]
            md5 = out
        }
        try? t.writeFile(name, Data(md5))
    }
}
