import Foundation

/// $LogFile as ntfs.sys leaves it after the first mount and a clean dismount (LFS 1.1, Windows 11 build 26300,
/// measured on 1, 8 and 64 GB volumes): two restart pages whose restart area is flagged clean and names one client,
/// "NTFS", whose restart LSN is a checkpoint record (a client restart area) preceded by a Noop record; the page of
/// those records only in the two tail copies (pages 2 and 3), as LFS keeps a page it has not filled. The sequence
/// number of a log ntfs.sys starts on an empty (0xFF) $LogFile is 2; the first mount's records (the upgrade) end on
/// page 19 (removable media; page 20 on fixed media). On a clean log whose end is that far in, Windows' next mount
/// starts sequence 3 at page 4; it continues the sequence when the end is near the start (measured: page 4 and 6).
///
/// MacRufus deviation: Windows' log also holds the upgrade's records, pages 4 to 19, before the checkpoint; MacRufus
/// writes only the Noop and the checkpoint, at the start of page 19, so Windows' next mount treats the log as it
/// treats its own (sequence 3 from page 4); pages 4 to 18 stay 0xFF and the LSNs differ a little from Windows' ones.
extension FormatExNTFS {
    static let logPageSize = 4096
    /// The log page's data offset and the log record header's size (LFS 1.1)
    static let logPageDataOffset = 0x40, logRecordHeaderBytes = 0x30
    /// The client restart area's length (NTFS' RESTART_AREA), the Noop record's data length
    static let logRestartDataBytes = 0x70, logNoopDataBytes = 0x38

    /// The LSN's sequence number bits: 67 minus the bit length of the log's size (5 MB: 44, 14 MB: 43, 64 MB: 40).
    public static func logSequenceBits(logFileBytes: UInt64) -> Int { 67 - (64 - logFileBytes.leadingZeroBitCount) }

    /// The LSN of a byte offset in the log with sequence number `sequence`.
    static func lsn(sequence: UInt64, offset: UInt64, sequenceBits: Int) -> UInt64 {
        sequence << UInt64(64 - sequenceBits) | offset >> 3
    }

    /// The log page whose tail copies hold the checkpoint
    static let logCheckpointPage = 19

    /// The first 16 KB of $LogFile: restart pages 0 and 1, then the two tail copies of page 19. `openCount`: the restart
    /// area's open count (RestartLogOpenCount), which Windows starts at a random value.
    public static func logFileStart(logFileBytes: UInt64, openCount: UInt32) -> [UInt8] {
        let page = logCheckpointPage
        let ps = logPageSize
        let bits = logSequenceBits(logFileBytes: logFileBytes)
        let start = lsn(sequence: 2, offset: 0, sequenceBits: bits)
        let noopOffset = page * ps + logPageDataOffset
        let noop = lsn(sequence: 2, offset: UInt64(noopOffset), sequenceBits: bits)
        let restartOffset = noopOffset + logRecordHeaderBytes + logNoopDataBytes
        let restart = lsn(sequence: 2, offset: UInt64(restartOffset), sequenceBits: bits)
        var f = [UInt8](repeating: 0, count: 4 * ps)

        // Restart pages: the restart area at 0x30, its client array at 0x40 of it
        for (k, usn) in [(0, UInt16(7)), (1, UInt16(6))] {
            var p = [UInt8](repeating: 0, count: ps)
            p.replaceSubrange(0..<4, with: Array("RSTR".utf8))
            FormatEx.put16(&p, 4, 0x1E); FormatEx.put16(&p, 6, UInt16(ps / 512 + 1))
            FormatEx.put32(&p, 0x10, UInt32(ps)); FormatEx.put32(&p, 0x14, UInt32(ps))
            FormatEx.put16(&p, 0x18, 0x30); FormatEx.put16(&p, 0x1A, 1); FormatEx.put16(&p, 0x1C, 1)   // LFS 1.1
            let ra = 0x30
            FormatEx.put64(&p, ra, restart)
            FormatEx.put16(&p, ra + 0x08, 1)                  // log clients
            FormatEx.put16(&p, ra + 0x0A, 0xFFFF)             // client free list: none
            FormatEx.put16(&p, ra + 0x0C, 0)                  // client in use list: client 0
            FormatEx.put16(&p, ra + 0x0E, 0x0002)             // RESTART_VOLUME_IS_CLEAN
            FormatEx.put32(&p, ra + 0x10, UInt32(bits))
            FormatEx.put16(&p, ra + 0x14, 0xE0)               // restart area length
            FormatEx.put16(&p, ra + 0x16, 0x40)               // client array offset
            FormatEx.put64(&p, ra + 0x18, logFileBytes)
            FormatEx.put32(&p, ra + 0x20, UInt32(logRestartDataBytes))   // last LSN data length
            FormatEx.put16(&p, ra + 0x24, UInt16(logRecordHeaderBytes))
            FormatEx.put16(&p, ra + 0x26, UInt16(logPageDataOffset))
            FormatEx.put32(&p, ra + 0x28, openCount)
            let c = ra + 0x40
            FormatEx.put64(&p, c, noop)                       // oldest LSN
            FormatEx.put64(&p, c + 0x08, restart)             // client restart LSN
            FormatEx.put16(&p, c + 0x10, 0xFFFF); FormatEx.put16(&p, c + 0x12, 0xFFFF)
            FormatEx.put32(&p, c + 0x1C, 8)
            for (i, ch) in "NTFS".utf16.enumerated() { FormatEx.put16(&p, c + 0x20 + 2 * i, ch) }
            protect(&p, usaOffset: 0x1E, usn: usn)
            f.replaceSubrange((k * ps)..<((k + 1) * ps), with: p)
        }

        // The tail copies of the page: page 2 with both records, page 3 as it was after the Noop record
        func record(_ p: inout [UInt8], at o: Int, lsn: UInt64, type: UInt32, transaction: UInt32, data: [UInt8]) {
            FormatEx.put64(&p, o, lsn)
            FormatEx.put32(&p, o + 0x18, UInt32(data.count))
            FormatEx.put32(&p, o + 0x20, type)
            FormatEx.put32(&p, o + 0x24, transaction)
            p.replaceSubrange((o + logRecordHeaderBytes)..<(o + logRecordHeaderBytes + data.count), with: data)
        }
        var noopData = [UInt8](repeating: 0, count: logNoopDataBytes)   // redo and undo Noop
        FormatEx.put64(&noopData, 0x28, start)
        FormatEx.put64(&noopData, 0x30, noop)
        var restartData = [UInt8](repeating: 0, count: logRestartDataBytes)
        FormatEx.put32(&restartData, 0, 1)                    // NTFS restart area 1.0
        FormatEx.put64(&restartData, 0x08, noop)              // start of the checkpoint
        FormatEx.put64(&restartData, 0x48, start)
        FormatEx.put64(&restartData, 0x50, 0x1000)
        FormatEx.put64(&restartData, 0x68, noop)
        for (k, full) in [(2, true), (3, false)] {
            var p = [UInt8](repeating: 0, count: ps)
            p.replaceSubrange(0..<4, with: Array("RCRD".utf8))
            FormatEx.put16(&p, 4, 0x28); FormatEx.put16(&p, 6, UInt16(ps / 512 + 1))
            FormatEx.put64(&p, 0x08, UInt64(page * ps))       // the page it stands for
            FormatEx.put32(&p, 0x10, 1)                       // LOG_PAGE_LOG_RECORD_END
            FormatEx.put16(&p, 0x14, 1); FormatEx.put16(&p, 0x16, 1)
            record(&p, at: logPageDataOffset, lsn: noop, type: 1, transaction: 0x18, data: noopData)
            if full {
                record(&p, at: restartOffset - page * ps, lsn: restart, type: 2, transaction: 0, data: restartData)
            }
            let end = full ? restartOffset - page * ps + logRecordHeaderBytes + logRestartDataBytes
                           : restartOffset - page * ps
            FormatEx.put16(&p, 0x18, UInt16(end))             // next record offset
            FormatEx.put64(&p, 0x20, full ? restart : noop)   // last end LSN
            protect(&p, usaOffset: 0x28, usn: full ? 2 : 1)
            f.replaceSubrange((k * ps)..<((k + 1) * ps), with: p)
        }
        return f
    }
}
