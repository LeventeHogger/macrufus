import Foundation

/// Rufus' command line (rufus.c:3375-3640 getopt_long "ghxf:i:l:w:z:", PrintUsage()), for MacRufus' own argv
/// (`open -a MacRufus --args -i image.iso`, or `MacRufus.app/Contents/MacOS/MacRufus -l de-DE`).
public struct RufusCommandLine: Equatable, Sendable {
    /// -x, --extra-devs: enable_HDDs
    public var extraDevices = false
    /// -g, --gui: disables the console hogger, which macOS has no use for
    public var gui = false
    /// -h, --help
    public var help = false
    /// -i, --iso: the full path of an existing file (img_provided); nil when not given or not found
    public var imagePath: String?
    /// -i given with a path that does not exist or is a directory ("Could not find image '%s'")
    public var missingImage: String?
    /// -l, --locale: a name (locale_name), or a number (lcid, strtol base 0)
    public var localeName: String?
    public var lcid: Int?
    /// -f, --filesystem: preselected_fs (FS_UNKNOWN when not given or invalid)
    public var preselectedFS = RufusConst.fsUnknown
    /// -w, --wait (and "/W" = 150): tenths of a second to wait for another instance to quit
    public var waitForMutex = 0
    /// -z: forced_windows_version (hex). MacRufus deviation: there is no host Windows version to force, so it is
    /// parsed and not used.
    public var forcedWindowsVersion = 0
    /// An option getopt_long did not recognise: Rufus then logs every argument ("Command line arguments:")
    public var listParams = false
    /// The arguments as given (argv[1…])
    public var arguments: [String] = []

    public init() {}

    static let longOptions: [String: (Character, Bool)] = [
        "extra-devs": ("x", false), "gui": ("g", false), "help": ("h", false), "iso": ("i", true),
        "locale": ("l", true), "filesystem": ("f", true), "wait": ("w", true),
    ]
    static let shortOptions: [Character: Bool] = ["g": false, "h": false, "x": false, "f": true, "i": true, "l": true,
                                                  "w": true, "z": true]

    /// PrintUsage(), with Rufus' text and MacRufus' name
    public static func usage(appName: String = "MacRufus") -> String {
        """

        Usage: \(appName) [-x] [-g] [-h] [-f FILESYSTEM] [-i PATH] [-l LOCALE] [-w TIMEOUT]
          -x, --extra-devs
             List extra devices, such as USB HDDs
          -g, --gui
             Start in GUI mode (disable the 'rufus.com' commandline hogger)
          -i PATH, --iso=PATH
             Select the ISO image pointed by PATH to be used on startup
          -l LOCALE, --locale=LOCALE
             Select the locale to be used on startup
          -f FILESYSTEM, --filesystem=FILESYSTEM
             Preselect the file system to be preferred when formatting
          -w TIMEOUT, --wait=TIMEOUT
             Wait TIMEOUT tens of seconds for the global application mutex to be released.
             Used when launching a newer version of MacRufus from a running application.
          -h, --help
             This usage guide.

        """
    }

    /// MacRufus deviation: arguments that macOS and Cocoa add or read themselves are left to them, and not seen as
    /// Rufus options: `-psn_…` (old LaunchServices), `-NS…`/`-Apple…` pairs and `-<Setting> <value>` pairs
    /// (NSArgumentDomain; MacRufus' tests override settings that way), which getopt would otherwise read as clusters
    /// of short options ("-Locale" holds an "-l").
    static func isCocoaArgument(_ a: String) -> (Bool, takesValue: Bool) {
        guard a.count > 2, a.hasPrefix("-"), !a.hasPrefix("--") else { return (false, false) }
        let k = String(a.dropFirst())
        if k.hasPrefix("psn_") { return (true, false) }
        if k.hasPrefix("NS") || k.hasPrefix("Apple") || k.hasPrefix("com.apple.") || RufusSettings.Key.all.contains(k) {
            return (true, true)
        }
        return (false, false)
    }

    /// getopt_long() over argv[1…], with `fileExists(path) -> isDirectory?` (nil: missing) for -i and `cwd` for
    /// GetFullPathNameU().
    public static func parse(_ argv: [String], cwd: String = FileManager.default.currentDirectoryPath,
                             fileExists: (String) -> Bool? = { p in
                                 var dir: ObjCBool = false
                                 return FileManager.default.fileExists(atPath: p, isDirectory: &dir) ? dir.boolValue : nil
                             }) -> RufusCommandLine {
        var c = RufusCommandLine()
        let args = Array(argv.dropFirst())
        c.arguments = args
        // Non getopt parameter checks (rufus.c:3529-3546)
        for a in args {
            if a == "/W" { c.waitForMutex = 150 }
            if a == "-g" || a == "--gui" { c.gui = true }
        }
        func apply(_ opt: Character, _ arg: String?) {
            let arg = arg ?? ""
            switch opt {
            case "x": c.extraDevices = true
            case "g": break
            case "h": c.help = true
            case "i":
                let full = arg.hasPrefix("/") ? arg : (cwd as NSString).appendingPathComponent(arg)
                let path = URL(fileURLWithPath: full).standardizedFileURL.path
                // FILE_ATTRIBUTE_DIRECTORY is set for both dir and access error
                if fileExists(path) != false { c.imagePath = nil; c.missingImage = path } else { c.imagePath = path; c.missingImage = nil }
            case "l":
                if let f = arg.unicodeScalars.first, ("0"..."9").contains(f) { c.lcid = strtol(arg) } else { c.localeName = arg }
            case "f":
                var fs = RufusConst.fsUnknown
                if let f = arg.unicodeScalars.first, ("0"..."9").contains(f) {
                    fs = strtol(arg)
                } else if let i = RufusConst.fileSystemLabel.firstIndex(where: { $0.caseInsensitiveCompare(arg) == .orderedSame }) {
                    fs = i
                }
                if fs < RufusConst.fsUnknown || fs >= RufusConst.fileSystemLabel.count { fs = RufusConst.fsUnknown }
                c.preselectedFS = fs
            case "w": c.waitForMutex = Int(atoi(arg))
            case "z": c.forcedWindowsVersion = Int(Foundation.strtol(arg, nil, 16))
            default: c.listParams = true
            }
        }
        var i = 0
        var operands = false
        while i < args.count {
            let a = args[i]
            i += 1
            if operands || a == "-" || !a.hasPrefix("-") { continue }       // GNU getopt permutes non-options away
            if a == "--" { operands = true; continue }
            let cocoa = isCocoaArgument(a)
            if cocoa.0 { if cocoa.takesValue && i < args.count { i += 1 }; continue }
            if a.hasPrefix("--") {
                let body = a.dropFirst(2)
                let name = String(body.split(separator: "=", maxSplits: 1)[0])
                let inline = body.contains("=") ? String(body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[1]) : nil
                // getopt_long accepts an unambiguous prefix of a long option
                let matches = longOptions.keys.filter { $0 == name } .isEmpty
                    ? longOptions.keys.filter { $0.hasPrefix(name) } : [name]
                guard matches.count == 1, let (opt, hasArg) = longOptions[matches[0]] else { c.listParams = true; continue }
                if hasArg {
                    if let v = inline { apply(opt, v) }
                    else if i < args.count { apply(opt, args[i]); i += 1 }
                    else { c.listParams = true }
                } else if inline != nil {
                    c.listParams = true
                } else {
                    apply(opt, nil)
                }
                continue
            }
            // A cluster of short options; an option with an argument takes the rest, or the next argument
            var chars = Array(a.dropFirst())
            while !chars.isEmpty {
                let ch = chars.removeFirst()
                guard let hasArg = shortOptions[ch] else { c.listParams = true; continue }
                if hasArg {
                    if !chars.isEmpty { apply(ch, String(chars)); chars = [] }
                    else if i < args.count { apply(ch, args[i]); i += 1 }
                    else { c.listParams = true }
                } else {
                    apply(ch, nil)
                }
            }
        }
        return c
    }

    /// strtol(s, NULL, 0): decimal, 0x hex or 0 octal prefix, up to the first invalid character
    static func strtol(_ s: String) -> Int { Int(Foundation.strtol(s, nil, 0)) }
}
