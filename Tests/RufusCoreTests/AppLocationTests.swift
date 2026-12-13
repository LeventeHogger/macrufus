import Foundation
import Testing
@testable import RufusCore

/// AppLocation: the helper is started from where the app is now, and never from another copy put in its place.
@Suite struct AppLocationTests {
    let fm = FileManager.default

    /// <tmp>/<name>/X.app/Contents/MacOS with the GUI and the helper
    func makeApp(_ name: String) throws -> (root: URL, macOS: URL) {
        let root = fm.temporaryDirectory.appendingPathComponent("applocation-\(name)-\(getpid())")
        try? fm.removeItem(at: root)
        let macOS = root.appendingPathComponent("X.app/Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data("gui".utf8).write(to: macOS.appendingPathComponent("MacRufus"))
        try Data("helper".utf8).write(to: macOS.appendingPathComponent("macrufus-helper"))
        return (root, macOS)
    }

    /// realpath(3), as F_GETPATH reports it (resolvingSymlinksInPath() drops /private)
    func real(_ u: URL) -> String {
        guard let r = realpath(u.path, nil) else { return u.path }
        defer { free(r) }
        return String(cString: r)
    }

    @Test func followsAMove() throws {
        let (root, macOS) = try makeApp("move")
        defer { try? fm.removeItem(at: root) }
        let l = AppLocation(directory: real(macOS), names: ["macrufus-helper"])
        #expect(try l.resolve("macrufus-helper").get() == real(macOS) + "/macrufus-helper")
        #expect(l.bundle?.path == real(root) + "/X.app")
        // Dragged elsewhere and renamed while running
        try fm.createDirectory(at: root.appendingPathComponent("Applications"), withIntermediateDirectories: true)
        try fm.moveItem(at: root.appendingPathComponent("X.app"), to: root.appendingPathComponent("Applications/MacRufus.app"))
        let moved = real(root) + "/Applications/MacRufus.app"
        #expect(try l.resolve("macrufus-helper").get() == moved + "/Contents/MacOS/macrufus-helper")
        #expect(l.directory == moved + "/Contents/MacOS")
        #expect(l.bundle?.path == moved)
        // A file that was not there at launch: whatever is there now
        #expect(throws: AppLocation.Problem.self) { try l.resolve("other").get() }
    }

    /// The self-update's swap (RENAME_SWAP, then the old bundle deleted): the new version's helper is refused
    @Test func refusesAReplacement() throws {
        let (root, macOS) = try makeApp("swap")
        defer { try? fm.removeItem(at: root) }
        let l = AppLocation(directory: real(macOS), names: ["macrufus-helper"])
        let app = root.appendingPathComponent("X.app").path, tmp = root.appendingPathComponent(".X.app.update").path
        try fm.copyItem(atPath: app, toPath: tmp)
        #expect(renamex_np(tmp, app, UInt32(RENAME_SWAP)) == 0)
        // Before the old copy is deleted, it is still found at its temporary name
        #expect(try l.resolve("macrufus-helper").get() == real(URL(fileURLWithPath: tmp)) + "/Contents/MacOS/macrufus-helper")
        try fm.removeItem(atPath: tmp)
        let r = l.resolve("macrufus-helper")
        #expect(r == .failure(.replaced(real(macOS) + "/macrufus-helper")), "\(r)")
        #expect(l.bundle == nil)
        // Only the helper replaced inside the bundle
        let (root2, macOS2) = try makeApp("helper")
        defer { try? fm.removeItem(at: root2) }
        let l2 = AppLocation(directory: real(macOS2), names: ["macrufus-helper"])
        let h = macOS2.appendingPathComponent("macrufus-helper")
        try fm.removeItem(at: h)
        try Data("other".utf8).write(to: h)
        guard case .failure(.replaced) = l2.resolve("macrufus-helper") else { Issue.record("not refused"); return }
    }

    @Test func reportsADeletion() throws {
        let (root, macOS) = try makeApp("delete")
        let dir = real(macOS)
        let l = AppLocation(directory: dir, names: ["macrufus-helper"])
        try fm.removeItem(at: root)
        #expect(l.resolve("macrufus-helper") == .failure(.gone(dir + "/macrufus-helper")))
        #expect(l.bundle == nil && l.directory == dir)
    }

    /// Nothing pinned (tests, debug tools): the directory of argv[0]
    @Test func unpinnedProcess() {
        #expect(!AppLocation.executableDir.isEmpty)
        #expect(Paths.executableDir.path == AppLocation.executableDir)
    }
}
