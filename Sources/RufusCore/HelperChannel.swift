import Foundation

// Both ends of the GUI ↔ helper conversation (`macrufus-helper --pipe`), kept free of AppKit so that the tests can
// drive them over a socket pair.

/// The helper's message channel: HelperMessage lines written with write(2). The GUI going away (EPIPE, a reset
/// socket) never kills the helper: the first failed write latches `gone`, nothing is written after it, and
/// `onGone` runs once (the helper then takes Rufus' cancel path).
public final class HelperMessageWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var isGone = false
    private let onGone: () -> Void

    public init(fd: Int32, onGone: @escaping () -> Void = {}) {
        self.fd = fd
        self.onGone = onGone
    }

    public var gone: Bool { lock.lock(); defer { lock.unlock() }; return isGone }

    /// Writes one line (a line break is appended). False once the reader is gone.
    @discardableResult
    public func writeLine(_ d: Data) -> Bool {
        var line = d
        line.append(0x0A)
        lock.lock()
        guard !isGone else { lock.unlock(); return false }
        let ok = HelperMessageWriter.writeAll(fd, line)
        if !ok { isGone = true }
        lock.unlock()
        if !ok { onGone() }
        return ok
    }

    /// write(2) until every byte is out; false on any error but EINTR (SIGPIPE must be ignored or SO_NOSIGPIPE set).
    public static func writeAll(_ fd: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { p -> Bool in
            guard let base = p.baseAddress else { return true }
            var done = 0
            while done < p.count {
                let n = write(fd, base + done, p.count - done)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                done += n
            }
            return true
        }
    }
}

/// The GUI's commands, read from the helper's stdin: `cancel`, and `answer <word>` for a `.ask` message. With
/// `hangupCancels` (the --pipe entry on the GUI's socket), the end of stdin or of the message channel means the GUI
/// is gone, which cancels the job: Rufus' cancel path then cleans up and releases the drive.
public final class HelperControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancel = false
    private var hungUp = false
    private var answers: [String] = []
    /// Set before listen(): a hang-up also requests the cancellation.
    public var hangupCancels = false

    public init() {}

    public var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancel }
    /// The GUI is gone (stdin at EOF, or a message could not be written).
    public var guiGone: Bool { lock.lock(); defer { lock.unlock() }; return hungUp }

    public func requestCancel() { lock.lock(); cancel = true; lock.unlock() }

    /// The GUI went away.
    public func hangUp() {
        lock.lock()
        hungUp = true
        if hangupCancels { cancel = true }
        lock.unlock()
    }

    /// The next answer, if one has arrived.
    public func takeAnswer() -> String? {
        lock.lock(); defer { lock.unlock() }
        return answers.isEmpty ? nil : answers.removeFirst()
    }

    public func clearAnswers() { lock.lock(); answers.removeAll(); lock.unlock() }

    /// One command line.
    public func handle(_ line: String) {
        let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if l == "cancel" {
            requestCancel()
        } else if l.hasPrefix("answer ") {
            lock.lock(); answers.append(String(l.dropFirst(7))); lock.unlock()
        }
    }

    /// Reads command lines from `fd` until EOF (or a read error), on a thread of its own. `pending` holds bytes
    /// read past the job line. `eofIsHangup`: the end of `fd` means the GUI is gone.
    public func listen(fd: Int32, pending: Data = Data(), eofIsHangup: Bool = false) {
        let t = Thread { [self] in
            var buf = pending
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                while let nl = buf.firstIndex(of: 0x0A) {
                    handle(String(decoding: buf[buf.startIndex..<nl], as: UTF8.self))
                    buf.removeSubrange(buf.startIndex...nl)
                }
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                buf.append(contentsOf: chunk[0..<n])
            }
            if !buf.isEmpty { handle(String(decoding: buf, as: UTF8.self)) }
            if eofIsHangup { hangUp() }
        }
        t.start()
    }

    /// True when `fd` is a socket: the GUI talks to the helper over one (a socket pair, or the
    /// AuthorizationExecuteWithPrivileges pipe), scripts give it a file or a pipe whose end means nothing.
    public static func isSocket(_ fd: Int32) -> Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK
    }
}

/// The GUI's two ends of the helper conversation, shared by the main thread and the reading thread. Commands go out
/// only after the job line; a cancel that comes before the helper runs (during the administrator prompt) is kept:
/// the launcher checks `cancelRequested` before starting the helper, and attach() sends it right after the job.
public final class HelperLink: @unchecked Sendable {
    private let lock = NSLock()
    private var inbox = Data()
    private var fd: Int32 = -1
    private var pendingCancel = false

    public init() {}

    /// Output of the helper, collected for the main thread's poll().
    public func deliver(_ d: Data) { lock.lock(); inbox.append(d); lock.unlock() }

    public func take() -> Data {
        lock.lock(); defer { lock.unlock() }
        let d = inbox
        inbox = Data()
        return d
    }

    /// The user cancelled, at any time.
    public var cancelRequested: Bool { lock.lock(); defer { lock.unlock() }; return pendingCancel }

    /// The helper is running and reads `fd`: sends the job line, then a cancel that came earlier. Commands are
    /// written to `fd` until detach() (the helper is gone, the descriptor may be closed).
    public func attach(_ fd: Int32, payload: Data) {
        lock.lock(); defer { lock.unlock() }
        self.fd = fd
        write(payload)
        if pendingCancel { write(Data("cancel\n".utf8)) }
    }

    public func detach() { lock.lock(); fd = -1; lock.unlock() }

    /// `cancel`, now or once the helper runs.
    public func cancel() {
        lock.lock(); defer { lock.unlock() }
        pendingCancel = true
        write(Data("cancel\n".utf8))
    }

    /// A command line (`answer <word>`); dropped when the helper is not attached.
    public func send(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        write(d)
    }

    private func write(_ d: Data) {
        guard fd >= 0 else { return }
        _ = HelperMessageWriter.writeAll(fd, d)
    }

    /// Reads `fd` until EOF or until `body` returns false.
    public static func readUntil(_ fd: Int32, _ body: (Data) -> Bool) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 || !body(Data(chunk[0..<n])) { return }
        }
    }
}

/// The GUI's side: splits the helper's output into lines and decodes the messages. A line that is not a message
/// (anything a library printed) becomes a log line of its own and never costs the message that follows it, even
/// when it was printed without a line break just before a message.
public struct HelperMessageStream {
    private var pending = Data()
    private let decoder = JSONDecoder()
    private static let start = Data("{\"".utf8)

    public init() {}

    /// The messages of the complete lines in `d` (and the bytes kept from earlier calls).
    public mutating func feed(_ d: Data) -> [HelperMessage] {
        pending.append(d)
        var out: [HelperMessage] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = Data(pending[pending.startIndex..<nl])
            pending.removeSubrange(pending.startIndex...nl)
            out += decode(line)
        }
        return out
    }

    /// What is left without a line break (the helper ended): decoded as a last line.
    public mutating func finish() -> [HelperMessage] {
        let line = pending
        pending = Data()
        return decode(line)
    }

    private func decode(_ line: Data) -> [HelperMessage] {
        guard !line.isEmpty else { return [] }
        if let m = try? decoder.decode(HelperMessage.self, from: line) { return [m] }
        // Text glued in front of a message: the text is logged, the message kept
        var from = line.startIndex
        while let r = line[from...].range(of: Self.start) {
            if r.lowerBound > line.startIndex, let m = try? decoder.decode(HelperMessage.self, from: Data(line[r.lowerBound...])) {
                return [Self.text(Data(line[line.startIndex..<r.lowerBound])), m]
            }
            from = r.upperBound
        }
        return [Self.text(line)]
    }

    private static func text(_ d: Data) -> HelperMessage {
        var m = HelperMessage(t: .log)
        m.msg = String(decoding: d, as: UTF8.self)
        return m
    }
}
