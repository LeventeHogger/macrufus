#if DEBUG
import AppKit
import ObjectiveC

/// MACRUFUS_DEBUG_FOCUSLOG=1 also prints `[beep] <window title>: <key>` when a key event reaches no responder, where
/// AppKit plays the alert sound (NSWindow -noResponderFor:), so that the keys that beep can be compared with the
/// MessageBeep of Windows' dialog manager without listening.
@MainActor
enum BeepLog {
    private static var installed = false

    static func install() {
        guard !installed, ProcessInfo.processInfo.environment["MACRUFUS_DEBUG_FOCUSLOG"] == "1" else { return }
        installed = true
        let sel = #selector(NSWindow.noResponder(for:))
        guard let m = class_getInstanceMethod(NSWindow.self, sel) else { return }
        typealias Imp = @convention(c) (NSWindow, Selector, Selector) -> Void
        let original = unsafeBitCast(method_getImplementation(m), to: Imp.self)
        let block: @convention(block) (NSWindow, Selector) -> Void = { w, event in
            if event == #selector(NSResponder.keyDown(with:)), let e = NSApp.currentEvent, e.type == .keyDown {
                let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
                print("[beep] \(w.title): \(mods.contains(.option) ? "alt-" : "")\(e.charactersIgnoringModifiers ?? "") (key \(e.keyCode))")
                fflush(stdout)
            }
            original(w, sel, event)
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
    }
}
#endif
