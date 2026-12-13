import Foundation
import DiskArbitration
import Security
import RufusCore

/// Starts macrufus-helper as root (one administrator prompt per operation) and follows its JSON-lines output.
///
/// Protocol (`macrufus-helper --pipe`): the helper prints its pid, reads the FormatJob JSON as one line of stdin, then
/// writes `HelperMessage` lines to stdout; the GUI sends `cancel` and `answer <word>` ("abort", "retry", "ignore",
/// "yes", "no", "ok", "cancel") lines on stdin. Nothing goes through files: the root helper must not read or write
/// paths another process of the user could swap (see macrufus-helper Flow/HelperIO.swift).
@MainActor
final class HelperRunner {
    let direct: Bool
    /// The target (diskN), unmounted after an abnormal helper exit
    let disk: String
    private let payload: Data
    var onMessage: (HelperMessage) -> Void = { _ in }
    /// Called once, when the helper is gone.
    var onExit: (HelperExit) -> Void = { _ in }
    private let link = HelperLink()
    private var process: Process?
    private var timer: Timer?
    private var stream = HelperMessageStream()
    private var doneCode: UInt32?

    init(job: FormatJob, direct: Bool) throws {
        self.direct = direct
        disk = job.device.bsdName
        var d = try JSONEncoder().encode(job)   // one line: JSONEncoder escapes control characters
        d.append(0x0A)
        payload = d
    }

    nonisolated static let helperName = "macrufus-helper"

    /// The helper of this app, where the app is now. MacRufus: the app may have been moved (dragged from the DMG's
    /// folder to /Applications…) since it was started, or replaced by another version (the self-update), whose
    /// helper must not get this version's job: AppLocation tells.
    static func helperPath() throws(AppLocation.Problem) -> String {
        try AppLocation.resolve(helperName).get()
    }

    func start(prompt: String) throws {
        HelperRunner.removeStaleJobDirectories()
        let helper = try Self.helperPath()
        if direct {
            // Test mode (user-owned disk image): no privileges needed. stderr joins stdout, read until EOF.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: helper)
            p.arguments = ["--pipe"]
            // stdin is a socket, like the privileged pipe, so a late command cannot raise SIGPIPE in the app
            var sv: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
            var on: Int32 = 1
            _ = setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let input = FileHandle(fileDescriptor: sv[0], closeOnDealloc: true)
            let childInput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: true)
            let output = Pipe()
            p.standardInput = childInput
            p.standardOutput = output
            p.standardError = output
            let ended = DispatchGroup()
            ended.enter(); ended.enter()
            p.terminationHandler = { _ in ended.leave() }
            try p.run()
            try childInput.close()
            process = p
            let link = self.link
            link.attach(input.fileDescriptor, payload: payload)
            let out = output.fileHandleForReading
            Thread {
                var head: Data? = Data()
                HelperLink.readUntil(out.fileDescriptor) { d in
                    // The pid line comes first, as on the privileged pipe
                    guard var h = head else { link.deliver(d); return true }
                    h.append(d)
                    if let nl = h.firstIndex(of: 0x0A) { link.deliver(Data(h[(nl + 1)...])); head = nil } else { head = h }
                    return true
                }
                link.detach()
                _ = input
                ended.leave()
            }.start()
            ended.notify(queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.exited(.failed(status: p.terminationStatus, stderr: "")) }
            }
        } else {
            let payload = self.payload, link = self.link
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let end = PrivilegedLauncher.run(helper: helper, prompt: prompt, payload: payload, link: link)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.exited(end) } }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer!, forMode: .common)   // also during modal dialogs, like SetTimer
    }

    private func poll() {
        let d = link.take()
        guard !d.isEmpty else { return }
        deliver(stream.feed(d))
    }

    private func deliver(_ messages: [HelperMessage]) {
        for m in messages {
            if m.t == .done { doneCode = m.code ?? 0 }
            onMessage(m)
        }
    }

    /// `end`: how the process ended (.failed, .authorizationCancelled, or .done(cancelled) when it never started); the
    /// `done` line, when there was one, wins.
    private func exited(_ end: HelperExit) {
        poll()
        deliver(stream.finish())
        timer?.invalidate()
        timer = nil
        // A helper that died (crash, kill) may leave the target's volumes mounted where it put them
        if doneCode == nil, case .failed = end, TargetPolicy.isDiskName(disk) {
            let disk = self.disk
            DispatchQueue.global(qos: .utility).async {
                _ = try? Process.run(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments: ["unmountDisk", "force", "/dev/" + disk])
            }
        }
        onExit(doneCode.map { .done($0) } ?? end)
    }

    /// Remembered when the helper is not running yet (the administrator prompt): it is then never started, or gets
    /// the `cancel` right after the job.
    func cancel() { link.cancel() }

    /// Answer to a `.ask` message.
    func answer(_ word: String) { link.send(Data("answer \(word)\n".utf8)) }

    /// Job directories of earlier versions (`$TMPDIR/macrufus-XXXXXXXX` holding job.json and log.jsonl), which were
    /// left behind when the GUI quit during an operation.
    nonisolated static func removeStaleJobDirectories() {
        let tmp = FileManager.default.temporaryDirectory
        let known: Set<String> = ["job.json", "log.jsonl", "cancel", "answer", "answer.tmp"]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
        where name.hasPrefix("macrufus-") && name.count == 17 && name.dropFirst(9).allSatisfy(\.isHexDigit) {
            let dir = tmp.appendingPathComponent(name)
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path), Set(items).isSubset(of: known) else { continue }
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

/// DiskArbitration appear/disappear notifications → device list refresh (WM_DEVICECHANGE + 1 s debounce).
final class DeviceMonitor {
    private let session: DASession?
    private let onChange: () -> Void
    private var pending = false

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        session = DASessionCreate(kCFAllocatorDefault)
        guard let s = session else { return }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let cb: DADiskAppearedCallback = { _, ctx in
            guard let ctx else { return }
            Unmanaged<DeviceMonitor>.fromOpaque(ctx).takeUnretainedValue().changed()
        }
        DARegisterDiskAppearedCallback(s, nil, cb, ctx)
        DARegisterDiskDisappearedCallback(s, nil, cb, ctx)
        let dcb: DADiskDescriptionChangedCallback = { _, _, ctx in
            guard let ctx else { return }
            Unmanaged<DeviceMonitor>.fromOpaque(ctx).takeUnretainedValue().changed()
        }
        DARegisterDiskDescriptionChangedCallback(s, nil, nil, dcb, ctx)
        DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    deinit {
        if let s = session { DASessionUnscheduleFromRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) }
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.pending = false
            self?.onChange()
        }
    }
}


/// Runs the helper as root through the Security framework's privileged launcher (security_authtrampoline).
///
/// MacRufus deviation: unlike `osascript … with administrator privileges`, the helper stays in the user's audit session
/// and remains attributed to MacRufus, so macOS can ask for (and remember) the per-user "Removable Volumes" privacy
/// permission that raw access to USB drives needs. AuthorizationExecuteWithPrivileges is deprecated but still the only
/// public way to do this without an installed privileged helper (which needs a Developer ID signature).
enum PrivilegedLauncher {
    private typealias AEWP = @convention(c) (AuthorizationRef, UnsafePointer<CChar>, AuthorizationFlags,
                                             UnsafePointer<UnsafeMutablePointer<CChar>?>,
                                             UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?) -> OSStatus

    /// Blocks until the helper exits. Its pipe (a socket connected to the helper's stdin and stdout) carries the pid,
    /// the job, the messages (into `link`) and the commands. Returns `.authorizationCancelled` when the user cancels
    /// the administrator prompt, `.done(cancelled)` when the user cancelled while it was up (the helper never starts),
    /// otherwise `.failed` with the exit status (HelperRunner prefers the `done` code).
    nonisolated static func run(helper: String, prompt: String, payload: Data, link: HelperLink) -> HelperExit {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else {
            return .failed(status: 1, stderr: "AuthorizationExecuteWithPrivileges is not available")
        }
        let aewp = unsafeBitCast(sym, to: AEWP.self)

        var auth: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else {
            return .failed(status: 1, stderr: "AuthorizationCreate failed")
        }
        defer { AuthorizationFree(auth, [.destroyRights]) }
        // Every C string the items point to lives until AuthorizationCopyRights returns
        let status: OSStatus = kAuthorizationRightExecute.withCString { right in
            kAuthorizationEnvironmentPrompt.withCString { promptKey in
                prompt.withCString { promptPtr in
                    var item = AuthorizationItem(name: right, valueLength: 0, value: nil, flags: 0)
                    var envItem = AuthorizationItem(name: promptKey, valueLength: strlen(promptPtr),
                                                    value: UnsafeMutableRawPointer(mutating: promptPtr), flags: 0)
                    return withUnsafeMutablePointer(to: &item) { ip in
                        withUnsafeMutablePointer(to: &envItem) { ep in
                            var rights = AuthorizationRights(count: 1, items: ip)
                            var env = AuthorizationEnvironment(count: 1, items: ep)
                            return AuthorizationCopyRights(auth, &rights, &env,
                                                           [.interactionAllowed, .extendRights, .preAuthorize], nil)
                        }
                    }
                }
            }
        }
        if status == errAuthorizationCanceled { return .authorizationCancelled }
        guard status == errAuthorizationSuccess else { return .failed(status: 1, stderr: "authorization failed (\(status))") }
        // Cancelled while the prompt was up: like a cancel during Rufus' preliminary checks, nothing starts
        if link.cancelRequested { return .done(RufusError.rufus(RufusError.cancelled)) }

        let args: [UnsafeMutablePointer<CChar>?] = [strdup("--pipe"), nil]
        defer { args.forEach { free($0) } }
        var pipe: UnsafeMutablePointer<FILE>?
        let rc = args.withUnsafeBufferPointer { aewp(auth, helper, [], $0.baseAddress!, &pipe) }
        guard rc == errAuthorizationSuccess, let pipe else { return .failed(status: 1, stderr: "could not start the helper (\(rc))") }
        // Raw descriptor I/O only (no stdio buffering); a write after the helper is gone must not raise SIGPIPE
        let fd = dup(fileno(pipe))
        fclose(pipe)
        guard fd >= 0 else { return .failed(status: 1, stderr: "the helper did not start") }
        defer { close(fd) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        // The pid line, then the job
        var head = Data()
        var pid: pid_t?
        HelperLink.readUntil(fd) { d in
            head.append(d)
            guard let nl = head.firstIndex(of: 0x0A) else { return true }
            pid = pid_t(String(decoding: head[head.startIndex..<nl], as: UTF8.self).trimmingCharacters(in: .whitespaces))
            link.deliver(Data(head[(nl + 1)...]))
            return false
        }
        guard let pid else { return .failed(status: 1, stderr: "the helper did not start") }
        link.attach(fd, payload: payload)
        HelperLink.readUntil(fd) { d in link.deliver(d); return true }
        link.detach()

        var st: Int32 = 0
        if waitpid(pid, &st, 0) == pid {
            return .failed(status: (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f), stderr: "")
        }
        // Not our direct child: wait until it is gone (kill(pid, 0) reports EPERM while a root process lives)
        while kill(pid, 0) == 0 || errno == EPERM { usleep(100_000) }
        return .failed(status: 0, stderr: "")
    }
}
