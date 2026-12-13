import AppKit
import RufusCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: AppController?
    /// An image opened from Finder before the window exists (Rufus' `-i <image>` command line option)
    var pendingImage: String?
    func applicationDidFinishLaunching(_ n: Notification) {
        if !InstanceLock.acquire(waitTenths: AppController.commandLine.waitForMutex) {
            InstanceLock.reportOtherInstance()
            NSApp.terminate(nil)
            return
        }
        // -i: img_provided, the same as an image opened from Finder (IDC_SELECT once the dialog is up)
        if pendingImage == nil { pendingImage = AppController.commandLine.imagePath }
        let c = AppController()
        controller = c
        c.start()
        if let p = pendingImage {
            pendingImage = nil
            DispatchQueue.main.async { _ = AppController.shared?.dropped(p) }
        }
    }
    /// "Open With" or a drop on the Dock icon: the same as dropping the image on the window
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let u = urls.first(where: \.isFileURL) else { return }
        if let c = AppController.shared {
            if !c.dropped(u.path) { NSSound.beep() }
        } else {
            pendingImage = u.path
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Shutdown requests are ignored while an operation runs (rufus.c:3038-3051)
        if let c = AppController.shared, c.opInProgress { return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ n: Notification) {
        // Save or append the current log to rufus.log (rufus.c:2371-2388), whichever way the app is quit
        AppController.shared?.saveLogOnExit()
    }
}

/// MacRufus deviation: Rufus has no menu bar. Its items are system UI, so like the open and save panels they follow
/// the macOS language (Info.plist CFBundleLocalizations), with the titles macOS gives the standard main menu
/// (SwiftUI's MainMenu table); English where the system has none.
func systemMenuTitle(_ key: String) -> String {
    Bundle(path: "/System/Library/Frameworks/SwiftUI.framework")?.localizedString(forKey: key, value: key, table: "MainMenu") ?? key
}

// Minimal menu: application menu with Quit, Edit menu for copy/select all in text fields.
@MainActor
func buildMenu() {
    let main = NSMenu()
    let appItem = NSMenuItem(); main.addItem(appItem)
    let app = NSMenu()
    app.addItem(withTitle: String(format: systemMenuTitle("Quit %@"), "MacRufus"),
                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = app
    let editItem = NSMenuItem(); main.addItem(editItem)
    let edit = NSMenu(title: systemMenuTitle("Edit"))
    edit.addItem(withTitle: systemMenuTitle("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: systemMenuTitle("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: systemMenuTitle("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: systemMenuTitle("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = edit
    NSApp.mainMenu = main
}

/// Rufus' "Global/Rufus" mutex (rufus.c:3794-3812): one MacRufus at a time; `-w` (or "/W") waits for the previous one
/// to quit. MacRufus deviation: an exclusive flock() on a file in the user's MacRufus folder, so per user rather
/// than global; test runs (volatile settings, docs/TESTING.md) take no lock.
enum InstanceLock {
    nonisolated(unsafe) static var fd: Int32 = -1

    static func acquire(waitTenths: Int) -> Bool {
        if AppController.appSettings().isVolatile { return true }
        let dir = NSHomeDirectory() + "/Library/Application Support/MacRufus"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        fd = open(dir + "/MacRufus.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return true }          // CreateMutex() failing is not another instance
        var wait = waitTenths
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, wait > 0 else { return errno != EWOULDBLOCK }
            wait -= 1
            usleep(100_000)
        }
        return true
    }

    /// MSG_002 / MSG_001 in the start-up locale, then exit
    @MainActor static func reportOtherInstance() {
        let file = Localization.loadFile()
        let settings = AppController.appSettings()
        let cl = AppController.commandLine
        let code = Localization.initialLocale(file: file, saved: settings.string(RufusSettings.Key.locale),
                                              commandLineName: cl.localeName, commandLineLCID: cl.lcid)
        let loc = Localization(file: file, code: code)
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = loc.msg(1)
        a.informativeText = loc.msg(2)
        a.runModal()
    }
}

// Where the app's files are, also after the app is moved while it runs (the helper is started from there)
AppLocation.pin(names: [HelperRunner.helperName])

MainActor.assumeIsolated {
    // rufus.c:3524-3640: the command line, before anything else
    AppController.commandLine = RufusCommandLine.parse(CommandLine.arguments)
    if AppController.commandLine.help {
        print(RufusCommandLine.usage(), terminator: "")
        exit(0)
    }
    if let p = AppController.commandLine.missingImage { print("Could not find image '\(p)'") }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    buildMenu()
    withExtendedLifetime(delegate) { app.run() }
}
