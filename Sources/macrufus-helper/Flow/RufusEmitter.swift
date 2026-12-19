import Foundation
import RufusCore

/// Thrown when the user cancelled (`cancel` on stdin, or the cancel file of unprivileged runs). FormatThread maps it to RUFUS_ERROR(ERROR_CANCELLED).
struct OperationCancelled: Error {}

/// Error carrying a Rufus ErrorStatus code.
struct RufusFailure: Error, CustomStringConvertible {
    let status: UInt32
    let description: String
    init(_ status: UInt32, _ description: String) { self.status = status; self.description = description }
}

/// The helper side of `HelperMessage`: the Windows code's uprintf / PrintStatus / PrintInfo / UpdateProgress.
/// JSON lines on stdout (the GUI reads them from the pipe). Cancellation and answers to questions arrive on stdin
/// (HelperControl); unprivileged runs (tests, debug commands) also accept `<jobDir>/cancel` and `<jobDir>/answer`.
/// Once the GUI is gone nothing more is written (HelperMessageWriter), and with --pipe the job is cancelled.
final class RufusEmitter {
    private let enc = JSONEncoder()
    private let jobDir: String?
    let control: HelperControl
    private let out: HelperMessageWriter
    private var lastProgress = Date.distantPast
    /// The job's `sizeUnits`: SizeToHumanReadable(size, FALSE, FALSE) in the selected language
    var sizeUnits = SizeUnits.english

    func size(_ n: UInt64) -> String { sizeUnits.format(n) }

    /// The emitter of this run (the last one created): uprintf() and ErrorStatus for the code that has none at hand,
    /// such as RawDevice's WriteFileWithRetry()
    nonisolated(unsafe) static weak var current: RufusEmitter?

    /// `fd`: where the messages go (with --pipe, the GUI's socket, kept apart from the libraries' stdout/stderr)
    init(control: HelperControl = HelperControl(), jobDir: String?, fd: Int32 = STDOUT_FILENO) {
        self.control = control
        out = HelperMessageWriter(fd: fd) { [control] in control.hangUp() }
        // Root never looks at files in a directory another process can write to
        self.jobDir = getuid() == 0 || geteuid() == 0 ? nil : jobDir
        RufusEmitter.current = self
    }

    convenience init(jobDir: String) { self.init(jobDir: Optional(jobDir)) }

    private func send(_ m: HelperMessage) {
        guard let d = try? enc.encode(m) else { return }
        out.writeLine(d)
    }

    /// uprintf(): English log line.
    func log(_ s: String) {
        var m = HelperMessage(t: .log); m.msg = s; send(m)
    }

    /// A localized log line (a MacRufusStrings key "macrufus:…"), for notes Rufus has no message for
    func logLocalized(_ id: String, _ args: [String] = []) {
        var m = HelperMessage(t: .log); m.id = id; m.args = args; send(m)
    }

    /// uprintfs(): log text without a line break (progress '+' markers). Sent as a log message with id "raw".
    func logRaw(_ s: String) {
        var m = HelperMessage(t: .log); m.id = "raw"; m.msg = s; send(m)
    }

    /// PrintStatus(timeout, msg_id, args…)
    func status(_ id: String, _ args: [String] = [], timeoutMs: Int = 0) {
        var m = HelperMessage(t: .status); m.id = id; m.args = args; m.timeoutMs = timeoutMs; send(m)
    }

    /// PrintInfo(timeout, msg_id, args…): text inside the progress bar.
    func info(_ id: String, _ args: [String] = [], timeoutMs: Int = 0) {
        var m = HelperMessage(t: .info); m.id = id; m.args = args; m.timeoutMs = timeoutMs; send(m)
    }

    /// PrintInfoDebug(timeout, msg_id, args…): as info(), and the English text in the log
    func infoDebug(_ id: String, _ args: [String] = [], timeoutMs: Int = 0) {
        var m = HelperMessage(t: .info); m.id = id; m.args = args; m.timeoutMs = timeoutMs; m.debug = true; send(m)
    }

    /// UpdateProgress(op, percent); percent < 0 advances one slot. Throttled like ui.c (bar redraw every 25 ms).
    func progress(_ op: RufusOp, _ percent: Double) {
        let now = Date()
        if percent >= 0 && percent < 100 && now.timeIntervalSince(lastProgress) < 0.025 { return }
        lastProgress = now
        var m = HelperMessage(t: .progress); m.op = op.rawValue; m.percent = percent; send(m)
    }

    /// UpdateProgressWithInfo(op, msg, processed, total): the GUI renders percent / speed / ETA (Alt cycling).
    func progressInfo(_ op: RufusOp, _ id: String, _ processed: UInt64, _ total: UInt64, force: Bool = false) {
        let now = Date()
        if !force && processed < total && now.timeIntervalSince(lastProgress) < 0.025 { return }
        lastProgress = now
        var m = HelperMessage(t: .progressInfo); m.op = op.rawValue; m.id = id; m.processed = processed; m.total = total
        send(m)
    }

    /// Ask the GUI a question (e.g. Notification(MB_ABORTRETRYIGNORE, …)) and wait for its answer
    /// ("abort" / "retry" / "ignore" / "yes" / "no" / "ok" / "cancel"). Nobody can answer once the GUI is gone:
    /// "abort" then, as if the user had chosen it.
    func ask(_ kind: String, titleID: String, textID: String, args: [String]) throws -> String {
        let answer = jobDir.map { $0 + "/answer" }
        if let a = answer { try? FileManager.default.removeItem(atPath: a) }
        control.clearAnswers()
        var m = HelperMessage(t: .ask); m.id = textID; m.args = [kind, titleID] + args; send(m)
        while true {
            if control.guiGone || out.gone { return "abort" }
            try checkCancel()
            if let s = control.takeAnswer() { return s }
            if let a = answer, let s = try? String(contentsOfFile: a, encoding: .utf8) {
                try? FileManager.default.removeItem(atPath: a)
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            usleep(100_000)
        }
    }

    func label(_ s: String) { var m = HelperMessage(t: .label); m.msg = s; send(m) }

    /// WriteSettingStr(key, value), done by the GUI
    func setting(_ key: String, _ value: String) { var m = HelperMessage(t: .setting); m.id = key; m.msg = value; send(m) }

    /// macOS' privacy protection refused `path`: the GUI explains what to allow when the job fails
    func privacy(_ area: PrivacyArea, _ path: String) { var m = HelperMessage(t: .privacy); m.id = area.rawValue; m.msg = path; send(m) }

    func done(_ code: UInt32) { var m = HelperMessage(t: .done); m.code = code; send(m) }

    var cancelled: Bool {
        control.cancelled || (jobDir.map { FileManager.default.fileExists(atPath: $0 + "/cancel") } ?? false)
    }
    func checkCancel() throws { if cancelled { throw OperationCancelled() } }
}
