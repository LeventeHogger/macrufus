import Foundation
import RufusCore

/// The ReFS volume after the format. Rufus offers ReFS for non-bootable drives only, so the format thread opens it
/// for the remount and for SetAutorun() alone: files go into the root directory (ReFSFileWriter), each committed when
/// it is closed, as refs.sys commits them. Directories, renames and the like are not needed and not supported.
final class ReFSVolumeWriter: VolumeWriter {
    private let dev: RawDevice
    private var volume: ReFSVolume
    private let e: RufusEmitter?
    private let readOnly: Bool

    init(device: String, readOnly: Bool, e: RufusEmitter?) throws {
        let dev = try RawDevice(device, write: !readOnly)
        self.dev = dev
        do { volume = try ReFSVolume(read: Self.reader(dev)) } catch { dev.close(); throw error }
        self.e = e
        self.readOnly = readOnly
    }

    /// Reads in whole sectors
    private static func reader(_ dev: RawDevice) -> ReFSVolume.Reader {
        { o, n in
            let ss = UInt64(dev.sectorSize), a = o / ss * ss, end = (o + UInt64(n) + ss - 1) / ss * ss
            let d = [UInt8](try dev.read(at: a, count: Int(end - a)))
            return Array(d[Int(o - a)..<(Int(o - a) + n)])
        }
    }

    /// The label (object 0x500, row 0x510)
    static func label(device: String) throws -> String {
        let dev = try RawDevice(device, write: false)
        defer { dev.close() }
        let v = try ReFSVolume(read: reader(dev))
        guard let row = try v.objectTable(0x500)?.rows.first(where: { ReFS.get64($0.key, 0) == 0x510 }) else { return "" }
        return String(decoding: stride(from: 0, to: row.value.count - 1, by: 2).map { UInt16(ReFS.get16(row.value, $0)) }, as: UTF16.self)
    }

    private struct Unsupported: Error, CustomStringConvertible {
        let what: String
        var description: String { "MacRufus cannot do this on ReFS (\(what))" }
    }

    private func record(_ rel: String) -> ReFS.FileRecord? {
        guard !rel.contains("/") else { return nil }
        let name = rel.uppercased()
        return (try? volume.rootFiles())?.first { $0.name.uppercased() == name }?.record
    }

    func exists(_ rel: String) -> Bool {
        // Root directory rows: 0x30 0x00 0x01 0x00 (file) or 0x02 0x00 (directory), then the UTF-16 name
        guard !rel.contains("/"), let root = try? volume.objectTable(0x600) else { return false }
        let name = rel.uppercased()
        return root.rows.contains { r in
            r.key.count > 4 && r.key[0] == 0x30 &&
                String(decoding: stride(from: 4, to: r.key.count - 1, by: 2).map { UInt16(ReFS.get16(r.key, $0)) }, as: UTF16.self).uppercased() == name
        }
    }

    /// CreateFile(): the file exists when its sink is closed, with the data written
    final class Sink: FileSink {
        let close_: ([UInt8]) throws -> Void
        var data: [UInt8] = []
        init(_ close: @escaping ([UInt8]) throws -> Void) { close_ = close }
        func write(_ d: UnsafeRawBufferPointer) throws { data += d }
        func close() throws { try close_(data) }
    }

    func createFile(_ rel: String, size: UInt64) throws -> FileSink {
        guard !readOnly, !rel.contains("/") else { throw Unsupported(what: rel) }
        return Sink { [self] data in try add(rel, data) }
    }

    private func add(_ name: String, _ data: [UInt8]) throws {
        // New files get FILE_ATTRIBUTE_ARCHIVE, and the root's FILE_ATTRIBUTE_NOT_CONTENT_INDEXED (format.c:1863)
        var attributes: UInt32 = 0x20
        if let own = try volume.objectTable(0x600)?.rows.first(where: { $0.key == [0x10, 0, 0, 0] }), own.value.count >= 0x4C {
            attributes |= ReFS.get32(own.value, 0x48) & 0x2000
        }
        let writes = try ReFSFileWriter.addRootFile(volume, name: name, data: data, attributes: attributes,
                                                    time: FormatExReFS.filetime(Date()),
                                                    security: ReFS.machineFileSecurityDescriptor)
        for w in writes { try dev.writeOnce(Data(w.bytes), at: w.offset) }
        dev.sync()
        volume = try ReFSVolume(read: Self.reader(dev))
    }

    func read(_ rel: String, body: (UnsafeRawBufferPointer) throws -> Void) throws -> Bool {
        guard let r = record(rel) else { return false }
        let d = try volume.data(of: r)
        try d.withUnsafeBytes { try body($0) }
        return true
    }

    func makeDirectory(_ rel: String) throws { throw Unsupported(what: rel) }
    func setTimes(_ rel: String, created: Date?, modified: Date?, accessed: Date?) throws { throw Unsupported(what: rel) }
    func setHidden(_ rel: String, _ hidden: Bool) throws { throw Unsupported(what: rel) }
    func remove(_ rel: String) throws { throw Unsupported(what: rel) }
    func rename(_ from: String, _ to: String) throws { throw Unsupported(what: from) }
    func finish() throws { dev.close() }
}
