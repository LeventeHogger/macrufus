#if DEBUG
import Foundation
import RufusCore
import CWimlib
import CNTFS3G

/// Checks a Windows To Go volume against the image it was applied from:
///   --wimcompare <wim> <index> </dev/rdiskNsM> [path...]
/// The volume is scanned with wimlib's NTFS-3G capture (WIMLIB_ADD_FLAG_NTFS) into an in-memory WIM, which reads
/// the metadata only: no file data is copied. Every path of the source image is then compared with the volume:
/// security descriptor, attributes, DOS name and reparse tag. wimlib's NTFS-3G capture does not read extended
/// attributes, so those are counted through libntfs-3g. Paths given after the device are printed in detail.
enum WimDebug {
    static func run(_ args: [String]) -> Bool {
        switch args[1] {
        case "--wimcompare" where args.count >= 5: compare(Array(args.dropFirst(2)))
        default: return false
        }
        return true
    }

    struct Fail: Error { let code: Int32 }

    struct Entry: Equatable {
        var sd: Data
        var attributes: UInt32
        var dosName: String
        var reparseTag: UInt32
        var streams: Int
    }

    static func tree(_ wim: OpaquePointer, image: Int32) throws -> [String: Entry] {
        final class Box { var map: [String: Entry] = [:] }
        let box = Box()
        let r = wimlib_iterate_dir_tree(wim, image, "/", WIMLIB_ITERATE_DIR_TREE_FLAG_RECURSIVE, { d, ctx in
            guard let d, let ctx else { return 0 }
            let e = d.pointee
            let box = Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue()
            let sd = e.security_descriptor.map { Data(bytes: $0, count: e.security_descriptor_size) } ?? Data()
            box.map[String(cString: e.full_path)] = Entry(
                sd: sd, attributes: e.attributes, dosName: e.dos_name.map { String(cString: $0) } ?? "",
                reparseTag: e.reparse_tag, streams: Int(e.num_named_streams))
            return 0
        }, Unmanaged.passUnretained(box).toOpaque())
        guard r == 0 else { throw Fail(code: r) }
        return box.map
    }

    static func compare(_ a: [String]) {
        WimFile.errorLog = { FileHandle.standardError.write(Data("\($0)\n".utf8)) }
        do {
            _ = try WimFile(a[0])            // runs wimlib_global_init() and checks the file
            var w: OpaquePointer?
            var r = wimlib_open_wim(a[0], 0, &w)
            guard r == 0, let srcWim = w else { throw Fail(code: r) }
            defer { wimlib_free(srcWim) }
            var v: OpaquePointer?
            r = wimlib_create_new_wim(WIMLIB_COMPRESSION_TYPE_NONE, &v)
            guard r == 0, let vol = v else { throw Fail(code: r) }
            defer { wimlib_free(vol) }
            r = wimlib_add_image(vol, a[2], "volume", nil, WIMLIB_ADD_FLAG_NTFS)
            guard r == 0 else { throw Fail(code: r) }

            let s = try tree(srcWim, image: Int32(a[1])!), t = try tree(vol, image: 1)
            var missing: [String] = [], diff: [String: [String]] = [:]
            var withSD = 0
            for (p, e) in s {
                guard let x = t[p] else { missing.append(p); continue }
                if !x.sd.isEmpty { withSD += 1 }
                if x.sd != e.sd { diff["security descriptor", default: []].append(p) }
                if x.attributes != e.attributes { diff["attributes", default: []].append(p) }
                if x.dosName != e.dosName { diff["DOS name", default: []].append(p) }
                if x.reparseTag != e.reparseTag { diff["reparse tag", default: []].append(p) }
                if x.streams != e.streams { diff["named streams", default: []].append(p) }
            }
            print("source entries: \(s.count), volume entries: \(t.count), missing on the volume: \(missing.count)")
            print("volume entries of the image with a security descriptor: \(withSD)")
            for k in diff.keys.sorted() {
                let l = diff[k]!.sorted()
                print("different \(k): \(l.count)" + (l.isEmpty ? "" : ", e.g. " + l.prefix(5).joined(separator: ", ")))
            }
            for p in missing.sorted().prefix(10) { print("missing: \(p)") }
            // Extended attributes (wimlib warns "Ignoring extended attributes of N files" when it cannot apply them)
            guard let ntfs = mr_ntfs_mount(a[2], 1) else { throw Fail(code: -1) }
            defer { _ = mr_ntfs_umount(ntfs) }
            var eaFiles = 0
            for p in s.keys where mr_ntfs_get_ea(ntfs, p, nil, 0) > 0 { eaFiles += 1 }
            print("paths with extended attributes on the volume: \(eaFiles)")
            func eaNames(_ p: String) -> String {
                let n = Int(mr_ntfs_get_ea(ntfs, p, nil, 0))
                guard n > 0 else { return "none" }
                var b = [UInt8](repeating: 0, count: n)
                _ = mr_ntfs_get_ea(ntfs, p, &b, n)
                var names: [String] = [], o = 0
                while o + 8 <= n {          // EA_ATTR: next offset (4), flags, name length, value length (2), name
                    let next = Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
                    let nl = Int(b[o + 5]), vl = Int(b[o + 6]) | Int(b[o + 7]) << 8
                    names.append(String(decoding: b[(o + 8)..<min(n, o + 8 + nl)], as: UTF8.self) + " (\(vl) bytes)")
                    guard next > 0 else { break }
                    o += next
                }
                return names.joined(separator: ", ")
            }
            for p in a.dropFirst(3) {
                guard let x = t[p] else { print("\(p): not on the volume"); continue }
                print("\(p): attributes 0x\(String(x.attributes, radix: 16)), DOS name '\(x.dosName)', "
                      + "SD \(x.sd.count) bytes \(x.sd == s[p]?.sd ? "(same as the image)" : "(DIFFERENT)"), EAs: \(eaNames(p))")
            }
        } catch let f as Fail {
            let m = wimlib_get_error_string(wimlib_error_code(rawValue: UInt32(bitPattern: f.code))).map { String(cString: $0) }
            FileHandle.standardError.write(Data("\(m ?? "wimlib error \(f.code)")\n".utf8)); exit(1)
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1)
        }
    }
}
#endif
