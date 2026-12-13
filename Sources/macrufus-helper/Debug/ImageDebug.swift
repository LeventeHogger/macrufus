#if DEBUG
import Foundation
import RufusCore

/// Image scan dumps and job files, without the GUI:
///   --scan <image> [--no-joliet] [--no-rockridge] [--ignore-boot-marker]
///   --makejob <image> <job.json> [--fs fat32|exfat|ntfs] [--target bios|uefi] [--gpt] [--persistence BYTES]
///             [--validate] [--timestamps] [--unattend FILE --flags N] [--zip FILE] [--usb-label L] [--wtg INDEX]
/// The job has a placeholder device; the test script fills in the attached image's `device` and `allowVirtual`.
enum ImageDebug {
    static func run(_ args: [String]) -> Bool {
        switch args[1] {
        case "--scan" where args.count >= 3: scan(Array(args.dropFirst(2)))
        case "--makejob" where args.count >= 4: makeJob(Array(args.dropFirst(2)))
        default: return false
        }
        return true
    }

    static func printJSON<T: Encodable>(_ v: T) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try! enc.encode(v), as: UTF8.self))
    }

    static func scan(_ a: [String]) {
        var o = ScanOptions()
        if a.contains("--no-joliet") { o.enableJoliet = false }
        if a.contains("--no-rockridge") { o.enableRockRidge = false }
        if a.contains("--ignore-boot-marker") { o.ignoreBootMarker = true }
        RufusImageScan.log = { print("LOG \($0)") }
        do { printJSON(try RufusImageScan.scan(path: a[0], options: o)) } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1)
        }
    }

    static func makeJob(_ a: [String]) {
        func opt(_ n: String) -> String? { a.firstIndex(of: n).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
        RufusImageScan.log = { FileHandle.standardError.write(Data("\($0)\n".utf8)) }
        do {
            let r = try RufusImageScan.scan(path: a[0])
            var j = FormatJob(device: DeviceIdentity(bsdName: "disk0", size: 0, mediaName: "test"))
            j.imagePath = a[0]
            j.imgReport = r
            j.bootType = .image
            j.fileSystem = ["fat32": .fat32, "exfat": .exfat, "ntfs": .ntfs][opt("--fs") ?? "fat32"] ?? .fat32
            j.targetType = opt("--target") == "uefi" ? .uefi : .bios
            j.partitionStyle = a.contains("--gpt") ? .gpt : .mbr
            j.persistenceSize = UInt64(opt("--persistence") ?? "0") ?? 0
            j.uefiMediaValidation = a.contains("--validate")
            j.preserveTimestamps = a.contains("--timestamps")
            if let u = opt("--unattend") {
                j.unattendXML = try String(contentsOfFile: u, encoding: .utf8)
                j.unattendFlags = Int(opt("--flags") ?? "0") ?? 0
            }
            if let w = opt("--wtg") { j.imageOption = .winToGo; j.winToGoIndex = Int(w) ?? 1 }   // Windows To Go, image index
            j.archivePath = opt("--zip")
            j.label = opt("--usb-label") ?? r.label   // the GUI starts from the image label too
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(j).write(to: URL(fileURLWithPath: a[1]))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1)
        }
    }
}
#endif
