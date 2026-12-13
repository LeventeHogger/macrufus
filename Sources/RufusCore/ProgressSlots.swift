import Foundation

// Port of the progress-bar arithmetic of Rufus 4.16 (ui.c InitProgress/UpdateProgress, _UpdateProgressWithInfo
// with GNU wget's speed ring). The GUI owns these: the helper reports UpdateProgress(op, percent) and
// UpdateProgressWithInfo(op, msg, processed, total) calls; the bar position and the in-bar text are computed here.

public let maxProgress = 0xFFFF
public let opNoopWithTaskbar = -3
public let opNoop = -2

/// Inputs of InitProgress (globals and dialog state it reads).
public struct ProgressInit: Sendable {
    public var onlyFormat = false                // bOnlyFormat: zero drive, DD write, save image
    public var badBlocks = false                 // IsChecked(IDC_BAD_BLOCKS)
    public var bootType: BootType = .nonBootable
    public var selectionDefault: BootType = .nonBootable
    public var imgIsISO = false                  // img_report.is_iso || img_report.is_windows_img
    public var imgHasWindows = false
    public var hasUnattend = false               // unattend_xml_path != NULL
    public var imageOptionIsWinToGo = false
    public var fileSystem = 1                    // ComboBox_GetCurItemData(hFileSystem)
    public var quickFormat = true
    public var persistenceSize: UInt64 = 0
    public var diskSize: UInt64 = 0
    public var forceLargeFAT32 = false
    public var useVDS = false
    public var archive = false                   // archive_path != NULL
    public init() {}
}

public struct ProgressSlots: Sendable {
    /// nb_steps (rufus.c:150)
    public static let nbSteps = [5, 5, 12, 1, 10, 1, 1, 1, 1]
    public static let opMax = RufusOp.allCases.count

    public private(set) var nbSlots = [Int](repeating: 0, count: ProgressSlots.opMax)
    /// slot_end[op] … slot_end[op + 1] is the share of `op` (percent).
    public private(set) var slotEnd = [Float](repeating: 0, count: ProgressSlots.opMax + 1)
    private var previousEnd: Float = 0

    public init() {}

    public init(_ p: ProgressInit) {
        typealias O = RufusOp
        if p.onlyFormat {
            nbSlots[O.format.rawValue] = -1
        } else {
            nbSlots[O.analyzeMBR.rawValue] = 1
            if p.badBlocks { nbSlots[O.badBlocks.rawValue] = -1 }
            if p.bootType != .nonBootable {
                switch p.selectionDefault {
                case .msdos: nbSlots[O.fileCopy.rawValue] = 3 + 1
                case .freedos: nbSlots[O.fileCopy.rawValue] = 5 + 1
                case .image:
                    nbSlots[O.fileCopy.rawValue] = p.imgIsISO ? -1 : 0
                    if p.imgHasWindows && p.hasUnattend && !p.imageOptionIsWinToGo { nbSlots[O.patch.rawValue] = -1 }
                default: nbSlots[O.fileCopy.rawValue] = 2 + 1
                }
            }
            if p.selectionDefault == .image && !p.imgIsISO {
                nbSlots[O.format.rawValue] = -1
            } else {
                nbSlots[O.zeroMBR.rawValue] = 1
                nbSlots[O.partition.rawValue] = 1
                nbSlots[O.fixMBR.rawValue] = 1
                let fs = p.fileSystem
                nbSlots[O.createFS.rawValue] = p.useVDS ? 2 : (fs >= 0 && fs < 9 ? ProgressSlots.nbSteps[fs] : 1)
                let isExt = fs >= FileSystemType.ext2.rawValue && fs <= FileSystemType.ext4.rawValue
                if !p.quickFormat || p.persistenceSize != 0 || isExt
                    || (fs == FileSystemType.fat32.rawValue && (p.diskSize >= RufusConst.largeFAT32Size || p.forceLargeFAT32)) {
                    nbSlots[O.format.rawValue] = -1
                    nbSlots[O.createFS.rawValue] = 0
                }
                nbSlots[O.finalize.rawValue] = (p.selectionDefault == .image && fs == FileSystemType.ntfs.rawValue) ? 3 : 2
            }
        }
        if p.archive { nbSlots[O.extractZip.rawValue] = -1 }

        var discrete: Float = 0, analog: Float = 0
        for n in nbSlots {
            if n > 0 { discrete += Float(n) }
            if n < 0 { analog += Float(n) }
        }
        var lastEnd: Float = 0
        for i in 0..<ProgressSlots.opMax {
            let n = nbSlots[i]
            if n == 0 { slotEnd[i + 1] = lastEnd }
            else if n > 0 { slotEnd[i + 1] = lastEnd + Float(n) }
            else { slotEnd[i + 1] = lastEnd + ((100.0 - discrete) * Float(n)) / analog }
            lastEnd = slotEnd[i + 1]
        }
        if analog == 0 {
            for i in 0..<ProgressSlots.opMax { slotEnd[i + 1] *= 100.0 / discrete }
        }
    }

    /// UpdateProgress(op, percent): the new bar position (0…0xFFFF), or nil when Rufus ignores the call.
    public mutating func update(op: Int, percent: Float) -> Int? {
        guard op >= 0 && op < ProgressSlots.opMax else { return nil }
        if percent > 100.1 { return nil }
        if percent < 0 && nbSlots[op] <= 0 { return nil }
        if nbSlots[op] == 0 { return nil }
        if previousEnd < slotEnd[op] { previousEnd = slotEnd[op] }
        var pos: Int
        if percent < 0 {
            previousEnd += (slotEnd[op + 1] - slotEnd[op]) / Float(nbSlots[op])
            pos = Int(previousEnd / 100.0 * Float(maxProgress))
        } else {
            pos = Int((previousEnd + ((slotEnd[op + 1] - previousEnd) * (percent / 100.0))) / 100.0 * Float(maxProgress))
        }
        return min(pos, maxProgress)
    }
}

/// enum update_progress_type: the in-bar text mode cycled by a lone Alt key press.
public enum ProgressTextMode: Int, Sendable { case percent = 0, speed, eta
    public var next: ProgressTextMode { ProgressTextMode(rawValue: (rawValue + 1) % 3)! }
}

/// _UpdateProgressWithInfo (ui.c:1411-1527), including wget's bar_update speed ring.
public struct ProgressInfo: Sendable {
    static let speedHistorySize = 20
    static let speedSampleMin: UInt64 = 150
    static let stallStartTime: UInt64 = 5000
    static let etaRefreshInterval: UInt64 = 990
    static let screenRefreshInterval: UInt64 = 200
    static let maxRefresh: UInt64 = 25

    var startTime: UInt64 = 0
    var lastRefresh: UInt64 = 0
    var lastType: ProgressTextMode = .percent
    var noAltMode = false
    var totalLength: UInt64 = 0
    var count: UInt64 = 0
    var lastScreenUpdate: UInt64 = 0
    var histPos = 0
    var times = [UInt64](repeating: 0, count: 20)
    var bytes = [UInt64](repeating: 0, count: 20)
    var histTotalTime: UInt64 = 0
    var histTotalBytes: UInt64 = 0
    var recentStart: UInt64 = 0
    var recentBytes: UInt64 = 0
    var stalled = false
    var lastEtaTime: UInt64 = 0
    var lastEtaValue: UInt32 = 0

    public init() {}

    /// Bytes processed / total of the last update (redraws after a progress-text mode change).
    public var processedBytes: UInt64 { count }
    public var totalBytes: UInt64 { totalLength }

    /// OP_INIT
    public mutating func initialize(now: UInt64, total: UInt64, noAltMode: Bool) {
        self = ProgressInfo()
        startTime = now &- 1
        totalLength = total
        self.noAltMode = noAltMode
    }

    public struct Output: Sendable {
        public var percent: Double
        /// Bar update due (UpdateProgress for op ≥ 0, or direct position for OP_NOOP*)
        public var refreshBar: Bool
        /// The "%s" argument for the message, when the text must be redrawn
        public var text: String?
    }

    /// One call of UpdateProgressWithInfo. `sizeString` = SizeToHumanReadable(x, FALSE, FALSE) in the UI language.
    public mutating func update(now: UInt64, processed: UInt64, total: UInt64, mode: ProgressTextMode, hasMessage: Bool,
                                force: Bool = false, sizeString: (UInt64) -> String) -> Output {
        let dlTotalTime = now &- startTime
        let howmuch = processed &- count
        count = processed
        totalLength = total
        if count > totalLength { totalLength = count }
        let percent = totalLength > 0 ? 100.0 * Double(count) / Double(totalLength) : 0
        var speed: UInt64 = 0
        if histTotalTime > 999 && histTotalBytes != 0 {
            let dlquant = histTotalBytes &+ recentBytes
            let dltime = histTotalTime &+ (dlTotalTime &- recentStart)
            speed = dltime == 0 ? 0 : (dlquant &* 1000) / dltime
        }
        barUpdate(howmuch, dlTotalTime)
        let type = noAltMode ? .percent : mode
        var data: String
        switch type {
        case .speed:
            data = speed != 0 ? "\(sizeString(speed))/s" : "---"
        case .eta:
            if totalLength > 0 && count > 0 && dlTotalTime > 3000 {
                var eta: UInt32 = 0
                var ok = true
                if totalLength != processed && lastEtaValue != 0 && dlTotalTime &- lastEtaTime < ProgressInfo.etaRefreshInterval {
                    eta = lastEtaValue
                } else {
                    let remaining = totalLength &- processed
                    let d = (Double(dlTotalTime) / 1000.0) * Double(remaining) / Double(count)
                    if d >= Double(Int32.max - 1) { ok = false } else {
                        eta = UInt32(d + 0.5)
                        lastEtaValue = eta
                        lastEtaTime = dlTotalTime
                    }
                }
                data = ok ? String(format: "%d:%02d:%02d", eta / 3600, (eta % 3600) / 60, eta % 60) : "-:--:--"
            } else {
                data = "-:--:--"
            }
        case .percent:
            data = String(format: "%0.1f%%", percent)
        }
        var out = Output(percent: percent, refreshBar: false, text: nil)
        if force || count == totalLength || now > lastRefresh &+ ProgressInfo.maxRefresh {
            out.refreshBar = true
            if force || (hasMessage && (now > lastScreenUpdate &+ ProgressInfo.screenRefreshInterval || lastType != type || count == totalLength)) {
                out.text = data
                lastScreenUpdate = now
            }
            lastRefresh = now
        }
        lastType = type
        return out
    }

    /// All the arithmetic is uint64_t in C: it wraps instead of trapping (e.g. `processed` going backwards).
    mutating func barUpdate(_ howmuch: UInt64, _ dltime: UInt64) {
        var recentAge = dltime &- recentStart
        recentBytes &+= howmuch
        if recentAge < ProgressInfo.speedSampleMin { return }
        if howmuch == 0 {
            if recentAge >= ProgressInfo.stallStartTime {
                stalled = true
                histPos = 0
                times = [UInt64](repeating: 0, count: 20); bytes = times
                histTotalTime = 0; histTotalBytes = 0
                recentBytes = 0
            }
            return
        }
        if stalled { stalled = false; recentAge = 1000 }
        histTotalTime &-= times[histPos]
        histTotalBytes &-= bytes[histPos]
        times[histPos] = recentAge
        bytes[histPos] = recentBytes
        histTotalTime &+= recentAge
        histTotalBytes &+= recentBytes
        recentStart = dltime
        recentBytes = 0
        histPos += 1
        if histPos == ProgressInfo.speedHistorySize { histPos = 0 }
    }
}
