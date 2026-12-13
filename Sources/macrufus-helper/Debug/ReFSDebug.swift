#if DEBUG
import Foundation
import RufusCore

/// ReFS volumes in image files: read back and check them (ReFSVolume), dump their tables.
enum ReFSDebug {
    static func run(_ args: [String]) -> Bool {
        switch args[1] {
        case "--refscheck" where args.count >= 3: check(args)
        case "--refsdump" where args.count >= 3: dump(args)
        case "--refsformat" where args.count >= 7: format(args)
        case "--refsaddfile" where args.count >= 6: addFile(args)
        default: return false
        }
        return true
    }

    /// An image file or a raw node, at the given byte offset (default: the first ReFS partition, else 0)
    static func open(_ path: String, _ offset: String?) -> ReFSVolume {
        guard let fh = FileHandle(forReadingAtPath: path) else { fail("cannot open \(path)") }
        let fd = fh.fileDescriptor
        func pread(_ o: UInt64, _ n: Int) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: n)
            let r = b.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, n, off_t(o)) }
            return r == n ? b : []
        }
        var base: UInt64 = 0
        if let o = offset { base = UInt64(o.hasPrefix("0x") ? Int(o.dropFirst(2), radix: 16)! : Int(o)!) } else {
            base = findPartition(pread) ?? 0
        }
        do {
            return try ReFSVolume(read: { o, n in withExtendedLifetime(fh) { pread(base + o, n) } })
        } catch { fail("\(error)") }
    }

    static func findPartition(_ pread: (UInt64, Int) -> [UInt8]) -> UInt64? {
        let mbr = pread(0, 512), gpt = pread(512, 92)
        func isReFS(_ o: UInt64) -> Bool { Array(pread(o, 8).dropFirst(3)) == Array("ReFS\0".utf8) }
        if gpt.count == 92, Array(gpt[0..<8]) == Array("EFI PART".utf8) {
            let lba = ReFS.get64(gpt, 72), n = Int(ReFS.get32(gpt, 80)), sz = Int(ReFS.get32(gpt, 84))
            let e = pread(lba * 512, n * sz)
            for i in 0..<n where e.count >= (i + 1) * sz {
                let o = ReFS.get64(e, i * sz + 32) * 512
                if o != 0, isReFS(o) { return o }
            }
        }
        guard mbr.count == 512 else { return nil }
        for i in 0..<4 {
            let o = UInt64(ReFS.get32(mbr, 446 + 16 * i + 8)) * 512
            if mbr[446 + 16 * i + 4] != 0, isReFS(o) { return o }
        }
        return isReFS(0) ? 0 : nil
    }

    static func check(_ args: [String]) {
        let v = open(args[2], args.count > 3 ? args[3] : nil)
        print("ReFS \(v.boot[0x28]).\(v.boot[0x29]), \(v.clusters) clusters of \(v.clusterBytes), serial 0x\(String(v.serial, radix: 16))")
        let p = v.check()
        for s in p { print("PROBLEM: \(s)") }
        print(p.isEmpty ? "no problems found" : "\(p.count) problems")
        exit(p.isEmpty ? 0 : 1)
    }

    static func dump(_ args: [String]) {
        let v = open(args[2], args.count > 3 ? args[3] : nil)
        func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
        func show(_ name: String, _ t: ReFSVolume.Table) {
            print("== \(name): \(t.pages.count) pages, \(t.rows.count) rows")
            for p in t.pages {
                print("   page \(p.named.map { String($0, radix: 16) }) at \(String(p.lcns[0], radix: 16)) level \(p.node.level) flags \(String(p.node.flags, radix: 16)) rows \(p.node.rows.count) free \(p.node.freeBytes) clock \(String(ReFS.get64(p.bytes, 0x10), radix: 16))")
            }
            let d = t.root.bytes, n = Int(ReFS.get32(d, 0x50))
            print("   descriptor \(hex(Array(d[0x50..<(0x50 + min(n, 0x100))])))")
            for r in t.rows { print("   k=\(hex(r.key)) f=\(r.flags) v=\(hex(r.value))") }
        }
        do {
            for i in 0..<13 { show("root \(i) \(ReFSVolume.rootNames[i])", try v.table(root: i)) }
            for o in try v.objects() {
                if let t = try v.objectTable(o.id) { show("object 0x\(String(o.id, radix: 16))", t) }
            }
        } catch { fail("\(error)") }
    }

    /// FormatExReFS into a regular file (an image), at a byte offset: <image> <offset> <bytes> <cluster> <label> [sector]
    static func format(_ args: [String]) {
        func num(_ s: String) -> UInt64 { s.hasPrefix("0x") ? UInt64(s.dropFirst(2), radix: 16)! : UInt64(s)! }
        var st = stat()
        guard lstat(args[2], &st) == 0, st.st_mode & S_IFMT == S_IFREG else { fail("not a regular file: \(args[2])") }
        guard let fh = FileHandle(forUpdatingAtPath: args[2]) else { fail("cannot open \(args[2])") }
        let base = num(args[3])
        var o = FormatExReFS.Options(partitionBytes: num(args[4]), sectorBytes: args.count > 7 ? Int(args[7])! : 512,
                                     clusterBytes: Int(args[5])!, label: args[6], time: FormatExReFS.filetime(Date()))
        o.notContentIndexed = args.count > 8 && args[8] == "1"
        do {
            let v = try FormatExReFS.make(o)
            for w in v.writes {
                let r = w.bytes.withUnsafeBytes { Darwin.pwrite(fh.fileDescriptor, $0.baseAddress, w.bytes.count, off_t(base + w.offset)) }
                guard r == w.bytes.count else { fail("write failed at \(base + w.offset)") }
            }
            try fh.synchronize()
            print("ReFS: \(v.clusters) clusters, serial 0x\(String(v.serial, radix: 16)), \(v.writes.count) writes")
        } catch { fail("\(error)") }
    }

    /// A file into the root of a FormatExReFS volume in an image file, as SetAutorun() writes it:
    /// <image> <offset> <name> <source file> [unix time]
    static func addFile(_ args: [String]) {
        var st = stat()
        guard lstat(args[2], &st) == 0, st.st_mode & S_IFMT == S_IFREG else { fail("not a regular file: \(args[2])") }
        guard let fh = FileHandle(forUpdatingAtPath: args[2]), let data = FileManager.default.contents(atPath: args[5]) else { fail("cannot open") }
        let base = UInt64(args[3].hasPrefix("0x") ? Int(args[3].dropFirst(2), radix: 16)! : Int(args[3])!)
        let fd = fh.fileDescriptor
        let v: ReFSVolume
        do {
            v = try ReFSVolume(read: { o, n in
                var b = [UInt8](repeating: 0, count: n)
                let r = b.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, n, off_t(base + o)) }
                return r == n ? b : []
            })
        } catch { fail("\(error)") }
        var attributes: UInt32 = 0x20
        if let own = try? v.objectTable(0x600)?.rows.first(where: { $0.key == [0x10, 0, 0, 0] }), own.value.count >= 0x4C {
            attributes |= ReFS.get32(own.value, 0x48) & 0x2000
        }
        let time = args.count > 6 ? FormatExReFS.filetime(Date(timeIntervalSince1970: Double(args[6])!)) : FormatExReFS.filetime(Date())
        do {
            let writes = try ReFSFileWriter.addRootFile(v, name: args[4], data: [UInt8](data), attributes: attributes, time: time,
                                                        security: ReFS.fileSecurityDescriptor(machine: (0x1234_5678, 0x2345_6789, 0x3456_789A)))
            for w in writes {
                let r = w.bytes.withUnsafeBytes { Darwin.pwrite(fd, $0.baseAddress, w.bytes.count, off_t(base + w.offset)) }
                guard r == w.bytes.count else { fail("write failed at \(base + w.offset)") }
            }
            try fh.synchronize()
            print("\(args[4]): \(data.count) bytes, \(writes.count) writes")
        } catch { fail("\(error)") }
    }

    static func fail(_ s: String) -> Never {
        FileHandle.standardError.write(Data("\(s)\n".utf8))
        exit(1)
    }
}
#endif
