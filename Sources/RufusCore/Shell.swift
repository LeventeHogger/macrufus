import Foundation

public struct ShellError: Error, CustomStringConvertible {
    public let command: String
    public let status: Int32
    public let output: String
    public var description: String { "\(command) → \(status): \(output.trimmingCharacters(in: .whitespacesAndNewlines))" }
}

public enum Shell {
    /// Runs a tool, returns stdout. stderr is merged into the error on failure.
    @discardableResult
    public static func run(_ tool: String, _ args: [String], allowFailure: Bool = false) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        // Read both pipes concurrently so a chatty tool can't deadlock us.
        var errData = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        g.wait()
        p.waitUntilExit()
        let o = String(decoding: outData, as: UTF8.self)
        if p.terminationStatus != 0 && !allowFailure {
            throw ShellError(command: ([tool] + args).joined(separator: " "), status: p.terminationStatus,
                             output: o + String(decoding: errData, as: UTF8.self))
        }
        return o
    }

    /// Runs a tool, delivering combined output line by line (also on \r, for progress meters).
    public static func stream(_ tool: String, _ args: [String], onLine: @escaping (String) -> Void,
                              shouldCancel: () -> Bool = { false }) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        var pending = Data()
        var all = ""
        // Bytes are split into lines only at a line break, so a character cut between two reads stays whole;
        // `final` delivers the last line, which may have no line break.
        func feed(_ d: Data, final: Bool) {
            pending += d
            while true {
                let r = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D })
                guard r != nil || (final && !pending.isEmpty) else { break }
                let line = String(decoding: pending[pending.startIndex..<(r ?? pending.endIndex)], as: UTF8.self)
                pending = r.map { Data(pending[($0 + 1)...]) } ?? Data()
                if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    all += line + "\n"
                    if all.count > 20000 { all = String(all.suffix(10000)) }
                    onLine(line)
                }
            }
        }
        // Read on this thread, without blocking: after the exit, what is left in the pipe is read too, and a child
        // the tool left running with the pipe open cannot hold us up
        let fd = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var buf = [UInt8](repeating: 0, count: 65536)
        func drain() {
            while true {
                let n = read(fd, &buf, buf.count)
                if n > 0 { feed(Data(buf[0..<n]), final: false) } else if n < 0 && errno == EINTR { continue } else { return }
            }
        }
        try p.run()
        while p.isRunning {
            if shouldCancel() { p.terminate() }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&pfd, 1, 100)
            drain()
        }
        p.waitUntilExit()
        drain()
        feed(Data(), final: true)
        if p.terminationStatus != 0 {
            throw ShellError(command: ([tool] + args).joined(separator: " "), status: p.terminationStatus, output: all)
        }
    }

    public static func plist(_ tool: String, _ args: [String]) throws -> [String: Any] {
        let s = try run(tool, args)
        guard let obj = try PropertyListSerialization.propertyList(from: Data(s.utf8), format: nil) as? [String: Any] else {
            throw ShellError(command: tool, status: -1, output: "not a plist")
        }
        return obj
    }
}

/// Where bundled resources and tools live. Works for the .app bundle (Contents/MacOS → Contents/Resources)
/// and for `swift run` during development (falls back to the repo's Resources directory).
public enum Paths {
    /// Where the executable is now, also after the app was moved while it ran (AppLocation)
    public static var executableDir: URL { URL(fileURLWithPath: AppLocation.executableDir) }

    public static var resources: URL {
        let bundled = executableDir.deletingLastPathComponent().appendingPathComponent("Resources")
        if FileManager.default.fileExists(atPath: bundled.appendingPathComponent("uefi-ntfs.img").path) { return bundled }
        // Development: walk up to the repo root
        var dir = executableDir
        for _ in 0..<6 {
            let cand = dir.appendingPathComponent("Resources")
            if FileManager.default.fileExists(atPath: cand.appendingPathComponent("uefi-ntfs.img").path) { return cand }
            dir = dir.deletingLastPathComponent()
        }
        return bundled
    }

    public static func resource(_ name: String) -> URL { resources.appendingPathComponent(name) }
}
