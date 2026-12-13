import Foundation
import RufusCore

// macrufus-helper --pipe: the production entry. The GUI starts it as root through AuthorizationExecuteWithPrivileges
// (or, for a disk image in debug builds, as a plain child). It prints its pid, reads the FormatJob JSON as the first
// line of stdin, then writes HelperMessage JSON lines to stdout; later stdin lines are the GUI's commands (`cancel`,
// `answer <word>`). The exit status is 0 or 1, the `done` message carries the Rufus error code.
// macrufus-helper <job.json>: the same, with the job in a file (tests and scripts; see JobInput.readFile).

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IONBF, 0)
Invoker.capture()
// The bundled resources are found next to this executable, also when the app is moved while the job runs
AppLocation.pin()
// Every way out (the debug commands' too) lets a signal's cleanup finish, and removes the helper's private
// directory (finish() does it first)
atexit {
    VolumeCleanup.waitForSignalCleanup()
    HelperTemp.cleanup()
}
// SIGTERM/SIGINT/SIGHUP unmount the target (and restore UDF descriptors) before the helper dies
VolumeCleanup.installSignalHandlers()

let args = CommandLine.arguments
let pipeMode = args.count == 2 && args[1] == "--pipe"
if pipeMode {
    // AuthorizationExecuteWithPrivileges only sets the effective uid: become fully root, report our pid on the pipe
    if geteuid() == 0 { _ = setuid(0) }
    print(getpid())
    fflush(stdout)
}
#if DEBUG
// Developer commands (Debug/DebugCommands.swift); release builds only accept a job
if !pipeMode && DebugCommands.run(args) { exit(0) }
#endif
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: macrufus-helper --pipe | <job.json>\n".utf8))
    exit(2)
}

let control = HelperControl()
// With --pipe on the GUI's socket, the GUI going away (EOF on stdin, a failed message write) cancels the job, so that
// it ends through Rufus' cancel path (unmount, claim released) instead of running on unseen or dying of EPIPE
let fromGUI = pipeMode && HelperControl.isSocket(STDIN_FILENO)
control.hangupCancels = pipeMode
// Messages go to a private copy of stdout; what the C libraries print on stdout or stderr becomes log lines
let messageFD = pipeMode ? LibraryOutput.redirect() : STDOUT_FILENO
let e = RufusEmitter(control: control, jobDir: pipeMode ? nil : (args[1] as NSString).deletingLastPathComponent,
                     fd: messageFD)
if pipeMode { LibraryOutput.start { e.log($0) } }
var jobData = Data()
var jobError: Error?
if pipeMode {
    do {
        let (d, rest) = try JobInput.readLine(fd: STDIN_FILENO)
        jobData = d
        control.listen(fd: STDIN_FILENO, pending: rest, eofIsHangup: fromGUI)
    } catch { jobError = error }
} else {
    do { jobData = try JobInput.readFile(args[1]) } catch { jobError = error }
    control.listen(fd: STDIN_FILENO)
}
// wimlib_set_print_errors(TRUE): wimlib's own error and warning lines go to the log
WimFile.errorLog = { e.log($0) }

func finish(_ code: UInt32) -> Never {
    HelperTemp.cleanup()
    LibraryOutput.drain()
    e.done(code)
    exit(code == 0 ? 0 : 1)
}

do {
    if let err = jobError { throw err }
    let job = try JSONDecoder().decode(FormatJob.self, from: jobData)
    e.sizeUnits = job.sizeUnits ?? .english
    if let cp = job.fatCodePages, cp.count == 2 { FATNames.CodePages.current = FATNames.CodePages(oem: cp[0], ansi: cp[1]) }
    _ = try HelperTemp.directory()
    // The image and the archive are opened with the user's permissions (UserInput), regular files only; this first
    // open also records which file the job uses
    let owner = Invoker.owner(job)
    let inputs = (job.bootType == .image && job.saveImagePath == nil ? [job.imagePath] : []) + [job.archivePath]
    for p in inputs.compactMap({ $0 }) {
        do { _ = try UserInput(p, owner: owner) } catch {
            e.log("\(error)")   // "Could not open '…': …"
            throw RufusFailure(RufusError.rufus(RufusError.openFailed), p)
        }
    }
    if job.espToggle != nil {
        // Alt-P: ToggleEsp() only
        try TargetCheck(job: job, e: e).validate()
        try EspToggler(job: job, e: e, disk: job.device.bsdName).run()
    } else if job.saveImagePath != nil {
        // vhd.c SaveImage(): only reads the drive
        try TargetCheck(job: job, e: e, forWriting: false).validate()
        VolumeCleanup.recover(disk: job.device.bsdName, log: e.log)
        try DriveImageSaver(job: job, e: e, disk: job.device.bsdName).run()
    } else {
        // FormatThread (format.c) with the ported components; the exit code is the Rufus ErrorStatus
        try TargetCheck(job: job, e: e).validate()
        // A helper killed earlier may have left the target mounted, or its UDF volume claimed for writing
        VolumeCleanup.recover(disk: job.device.bsdName, log: e.log)
        let boot = RufusBoot()
        let fs = RufusFileSystems(boot: boot)
        boot.fs = fs
        try FormatThread(job: job, e: e, c: Components(fs: fs, boot: boot, image: RufusImage()),
                         resources: Paths.resources).run()
    }
    finish(0)
} catch where TargetIdentity.gone {
    // The drive was unplugged: Rufus' write fails with ERROR_DEVICE_NOT_CONNECTED (LastWriteError), even when the
    // removal cancelled a step first
    e.log("The target drive was removed")
    finish(RufusError.rufus(RufusError.deviceNotConnected))
} catch is OperationCancelled {
    finish(RufusError.rufus(RufusError.cancelled))
} catch where e.cancelled {
    // Cancelling sets ErrorStatus to RUFUS_ERROR(ERROR_CANCELLED) first, and the failure that follows (an
    // OperationCancelled wrapped by a step, or the I/O the cancellation broke) never replaces it (!IS_ERROR())
    finish(RufusError.rufus(RufusError.cancelled))
} catch let f as RufusFailure {
    e.log("\(f)")
    finish(f.status)
} catch {
    e.log("\(error)")
    finish(RufusError.rufus(RufusError.genFailure))
}
