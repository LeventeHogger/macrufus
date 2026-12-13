#if DEBUG
import Foundation
import RufusCore

/// MACRUFUS_DEBUG_VOLTRACE=<dir> (debug builds): records every VolumeWriter call of a FAT, exFAT, UDF or NTFS volume, in order,
/// to <dir>/trace.txt, and the written file contents to <dir>/payload.bin. A Windows program replays the trace with
/// the Win32 calls Rufus makes, so that fastfat/exfat.sys/udfs.sys/ntfs.sys can be compared with MacRufus' own writers.
///
/// trace.txt, one operation per line, tab separated:
///   D path | F path size payloadOffset | W bytes | C | T path c m a | H path 0|1 | A path attrs | X path |
///   R from to | Q path | S path target isDir | E
/// Files over 64 MB are recorded without their contents (payload offset -1: the replay writes zeros).
final class TracingVolumeWriter: VolumeWriter {
    let inner: VolumeWriter
    private let trace: FileHandle
    private let payload: FileHandle
    private var payloadOffset: UInt64 = 0

    static func wrap(_ w: VolumeWriter) -> VolumeWriter {
        guard let dir = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_VOLTRACE"], getuid() != 0 else { return w }
        let t = dir + "/trace.txt", p = dir + "/payload.bin"
        for f in [t, p] where !FileManager.default.fileExists(atPath: f) { FileManager.default.createFile(atPath: f, contents: nil) }
        guard let th = FileHandle(forWritingAtPath: t), let ph = FileHandle(forWritingAtPath: p) else { return w }
        return TracingVolumeWriter(w, th, ph)
    }

    private init(_ inner: VolumeWriter, _ t: FileHandle, _ p: FileHandle) {
        self.inner = inner
        trace = t; payload = p
        trace.seekToEndOfFile()
        payloadOffset = payload.seekToEndOfFile()
        log("O")
    }

    private func log(_ f: String...) { trace.write(Data((f.joined(separator: "\t") + "\n").utf8)) }

    final class Sink: FileSink {
        let inner: FileSink
        unowned let t: TracingVolumeWriter
        let keep: Bool
        init(_ i: FileSink, _ t: TracingVolumeWriter, keep: Bool) { inner = i; self.t = t; self.keep = keep }
        func write(_ data: UnsafeRawBufferPointer) throws {
            try inner.write(data)
            if keep {
                t.payload.write(Data(data))
                t.payloadOffset += UInt64(data.count)
            }
            t.log("W", "\(data.count)")
        }
        func close() throws { try inner.close(); t.log("C") }
    }

    func makeDirectory(_ rel: String) throws { try inner.makeDirectory(rel); log("D", rel) }
    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        let s = try inner.createFile(rel, size: size)
        let keep = size <= 64 << 20
        // "n": created without a size, written call by call (CreateFile() + WriteFile())
        log("F", rel, "\(size)", keep ? "\(payloadOffset)" : "-1", size == 0 ? "n" : "p")
        return Sink(s, self, keep: keep)
    }
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws {
        try inner.setTimes(rel, created: created, modified: modified, accessed: accessed)
        func s(_ d: Date?) -> String { d.map { "\(Int64($0.timeIntervalSince1970))" } ?? "-" }
        log("T", rel, s(created), s(modified), s(accessed))
    }
    func setHidden(_ rel: String, _ hidden: Bool) throws { try inner.setHidden(rel, hidden); log("H", rel, hidden ? "1" : "0") }
    func exists(_ rel: String) -> Bool { inner.exists(rel) }
    func remove(_ rel: String) throws { try inner.remove(rel); log("X", rel) }
    func rename(_ from: String, _ to: String) throws { try inner.rename(from, to); log("R", from, to) }
    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        let r = try inner.read(rel, body: body)
        if r { log("Q", rel) }
        return r
    }
    func finish() throws { try inner.finish(); log("E") }
}

extension TracingVolumeWriter: DOSAttributesVolume {
    var storesDOSAttributes: Bool { (inner as? DOSAttributesVolume)?.storesDOSAttributes ?? false }
    func setDOSAttributes(_ rel: String, _ attributes: UInt8) throws {
        guard let a = inner as? DOSAttributesVolume else { return }
        try a.setDOSAttributes(rel, attributes)
        log("A", rel, "\(attributes)")
    }
}

extension TracingVolumeWriter: SymlinkCapableVolume {
    func createSymlink(_ rel: String, target: String, isDirectory: Bool) throws {
        guard let s = inner as? SymlinkCapableVolume else { throw ISOTargetError("Symbolic links are not supported by this volume writer") }
        try s.createSymlink(rel, target: target, isDirectory: isDirectory)
        log("S", rel, target, isDirectory ? "1" : "0")
    }
}

/// MACRUFUS_DEBUG_CLOCK=<unix time>[,<step>] (debug builds): the FAT and exFAT writers' clock starts at that time and
/// moves on by `step` seconds (default 1) at every reading, so that a replayed trace writes the same bytes every time.
enum DebugClock {
    static func apply(_ w: VolumeWriter) -> VolumeWriter {
        guard let v = ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_CLOCK"] else { return w }
        let p = v.split(separator: ",").compactMap { Double($0) }
        guard let start = p.first else { return w }
        let step = p.count > 1 ? p[1] : 1
        var k = 0.0
        let clock: () -> Date = { defer { k += 1 }; return Date(timeIntervalSince1970: start + k * step) }
        if let f = w as? FATVolumeWriter { f.now = clock } else if let x = w as? ExFATVolumeWriter { x.now = clock }
        return w
    }
}
#endif
