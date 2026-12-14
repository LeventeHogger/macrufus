import Foundation
import Testing
@testable import RufusCore

@Suite struct Hashes {
    @Test func matchesSystemTools() throws {
        let path = NSTemporaryDirectory() + "rufushash-\(UUID().uuidString).bin"
        var d = Data("abc".utf8)
        d.append(Data((0..<(9 * 1024 * 1024 + 7)).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
        try d.write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        var calls = 0
        let r = try RufusHash.compute(path: path, extraHashes: true, progress: { _, _ in calls += 1 })
        func tool(_ args: [String]) throws -> String {
            let p = Process(); p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = Array(args.dropFirst()) + [path]
            let o = Pipe(); p.standardOutput = o; try p.run(); p.waitUntilExit()
            return String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ")[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(r.md5 == (try tool(["/sbin/md5", "-q"])))
        #expect(r.sha1 == (try tool(["/usr/bin/shasum", "-a", "1"])))
        #expect(r.sha256 == (try tool(["/usr/bin/shasum", "-a", "256"])))
        #expect(r.sha512 == (try tool(["/usr/bin/shasum", "-a", "512"])))
        #expect(r.logLines.count == 5 && r.logLines[4].hasPrefix("          "))
        #expect(calls >= 3)
    }

    /// GetMd5Entry(): only the line of exactly that path (Rufus c070e5a), with "./", text or binary mode and CRLF
    @Test func md5EntryMatchesWholePathOnly() {
        let h = String(repeating: "a", count: 32)
        let lines = ["\(h)  ./sources/setup.exe", "\(h)  ./setup.exe.mui", "\(h) */setup.exe\r", "\(h)  ./efi/boot/bootx64.efi"]
        let data = Array((lines.joined(separator: "\n") + "\n").utf8)
        func line(_ p: String) -> Int? {
            RufusHash.md5Entry(data, path: p).map { o in data[..<o].filter { $0 == 0x0A }.count }
        }
        #expect(line("/setup.exe") == 2)
        #expect(line("/sources/setup.exe") == 0)
        #expect(line("/setup.exe.mui") == 1)
        #expect(line("/efi/boot/bootx64.efi") == 3)
        #expect(line("/boot/bootx64.efi") == nil)
        #expect(line("/sources/setup") == nil)
        // A line with no hash in front, a missing mode character and the data after a NUL do not count
        #expect(RufusHash.md5Entry(Array("./setup.exe\n".utf8), path: "/setup.exe") == nil)
        #expect(RufusHash.md5Entry(Array("\(h)   ./setup.exe".utf8), path: "/setup.exe") == nil)
        #expect(RufusHash.md5Entry(Array("x\0\n\(h)  ./setup.exe".utf8), path: "/setup.exe") == nil)
        #expect(RufusHash.md5Entry(Array("\(h)  ./setup.exe".utf8), path: "/setup.exe") == 0)
    }

    /// HashThread()'s failures: ERROR_OPEN_FAILED and ERROR_READ_FAULT with their log lines, and the user's cancel.
    @Test func failures() throws {
        let missing = NSTemporaryDirectory() + "rufushash-missing-\(UUID().uuidString)"
        #expect(throws: RufusHash.Failure.openFailed("No such file or directory")) { try RufusHash.compute(path: missing, extraHashes: false) }
        #expect(RufusHash.Failure.openFailed("x").status == RufusError.rufus(RufusError.openFailed))
        #expect(RufusHash.Failure.openFailed("x").logLine == "Could not open file: x")
        // read() of a directory fails with EISDIR
        #expect(throws: RufusHash.Failure.readFault("Is a directory")) { try RufusHash.compute(path: NSTemporaryDirectory(), extraHashes: false) }
        #expect(RufusHash.Failure.readFault("x").status == RufusError.rufus(RufusError.readFault))
        #expect(RufusHash.Failure.readFault("x").logLine == "Read error: x")
        #expect(throws: RufusHash.Failure.cancelled) { try RufusHash.compute(path: "/dev/null", extraHashes: false, isCancelled: { true }) }
        #expect(RufusHash.Failure.cancelled.status == RufusError.rufus(RufusError.cancelled))
        #expect(RufusHash.Failure.cancelled.logLine == nil)
    }

    /// A cancel between two buffers, while the next read is in flight
    @Test func cancelMidway() throws {
        let path = NSTemporaryDirectory() + "rufushash-\(UUID().uuidString).bin"
        try Data(count: 20 * 1024 * 1024).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        var calls = 0
        #expect(throws: RufusHash.Failure.cancelled) {
            try RufusHash.compute(path: path, extraHashes: false, isCancelled: { calls >= 3 }) { _, _ in calls += 1 }
        }
        #expect(calls == 3)
    }
}
