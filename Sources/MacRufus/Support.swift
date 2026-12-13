import Foundation
import Carbon
import RufusCore

/// The user's regional settings, translated to what Windows setup expects (WindowsRegional).
enum LocaleDetector {
    static func current() -> LocaleInfo {
        var sourceID = "com.apple.keylayout.US", languages: [String] = []
        // The current keyboard input source stands in for Preload\1, the user's first keyboard on Windows
        if let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
            if let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) {
                sourceID = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
            }
            if let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) {
                languages = Unmanaged<CFArray>.fromOpaque(p).takeUnretainedValue() as? [String] ?? []
            }
        }
        return WindowsRegional.localeInfo(.init(preferredLanguages: Locale.preferredLanguages,
                                                localeIdentifier: Locale.current.identifier, inputSourceID: sourceID,
                                                inputSourceLanguages: languages, timeZone: TimeZone.current.identifier))
    }
}
