import Foundation
import Testing
@testable import RufusCore

/// The GUI ↔ helper conversation: a GUI that dies never crashes the helper, and its end cancels the job.
@Suite struct HelperChannelTests {
    func socketPair() throws -> (Int32, Int32) {
        var sv: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        for s in sv { _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) }
        return (sv[0], sv[1])
    }

    /// FileHandle.write raised NSFileHandleOperationException (SIGABRT) here; write(2) reports the end instead.
    @Test func writerLatchesTheGUIsEnd() throws {
        let (helper, gui) = try socketPair()
        defer { close(helper) }
        var calls = 0
        let w = HelperMessageWriter(fd: helper) { calls += 1 }
        #expect(w.writeLine(Data("{\"t\":\"log\"}".utf8)))
        var buf = [UInt8](repeating: 0, count: 64)
        #expect(read(gui, &buf, buf.count) == 12)
        close(gui)
        // The first write after the close may still be buffered; one of the next fails
        for _ in 0..<4 { w.writeLine(Data(repeating: 0x41, count: 65536)) }
        #expect(w.gone)
        #expect(calls == 1)
        #expect(!w.writeLine(Data("x".utf8)))
        #expect(calls == 1)
    }

    @Test func hangUpCancelsOnlyWhenAsked() {
        let c = HelperControl()
        c.hangUp()
        #expect(c.guiGone && !c.cancelled)
        let p = HelperControl()
        p.hangupCancels = true
        p.hangUp()
        #expect(p.guiGone && p.cancelled)
    }

    /// EOF on the GUI's socket means the GUI is gone: the job is cancelled (Rufus' cancel path cleans up).
    @Test func eofOnTheSocketCancels() throws {
        let (helper, gui) = try socketPair()
        defer { close(helper) }
        #expect(HelperControl.isSocket(helper))
        let c = HelperControl()
        c.hangupCancels = true
        c.listen(fd: helper, pending: Data("answer retry\n".utf8), eofIsHangup: true)
        close(gui)
        for _ in 0..<50 where !c.cancelled { usleep(20_000) }
        #expect(c.cancelled && c.guiGone)
        #expect(c.takeAnswer() == "retry")
    }

    @Test func commandsAreRead() throws {
        let (helper, gui) = try socketPair()
        defer { close(helper); close(gui) }
        let c = HelperControl()
        c.hangupCancels = true
        c.listen(fd: helper, eofIsHangup: true)
        #expect(HelperMessageWriter.writeAll(gui, Data("answer ignore\ncancel\n".utf8)))
        for _ in 0..<50 where !c.cancelled { usleep(20_000) }
        #expect(c.cancelled && !c.guiGone)
        #expect(c.takeAnswer() == "ignore")
    }

    @Test func aFileOnStdinIsNotTheGUI() throws {
        let fd = open("/dev/null", O_RDONLY)
        defer { close(fd) }
        #expect(!HelperControl.isSocket(fd))
    }

    /// A cancel during the administrator prompt was dropped (no descriptor yet): now it is remembered, so the
    /// launcher does not start the helper, and a helper started anyway gets it right after the job line.
    @Test func cancelBeforeTheHelperRunsIsKept() throws {
        let link = HelperLink()
        #expect(!link.cancelRequested)
        link.cancel()
        link.send(Data("answer ok\n".utf8))     // nothing to send it to: dropped
        #expect(link.cancelRequested)
        let (gui, helper) = try socketPair()
        defer { close(gui); close(helper) }
        link.attach(gui, payload: Data("{\"job\":1}\n".utf8))
        var buf = [UInt8](repeating: 0, count: 256)
        var got = Data()
        for _ in 0..<20 where got.count < 17 {
            let n = read(helper, &buf, buf.count)
            if n <= 0 { break }
            got.append(contentsOf: buf[0..<n])
        }
        #expect(String(decoding: got, as: UTF8.self) == "{\"job\":1}\ncancel\n")
        link.detach()
        link.cancel()                             // after detach: kept, not written
        #expect(link.cancelRequested)
    }

    /// Library text in the stream (with or without a line break) never costs a message.
    @Test func streamKeepsMessagesAfterStrayText() {
        var s = HelperMessageStream()
        var all = s.feed(Data("ntfs: warning\n{\"t\":\"log\",\"msg\":\"a\"}\nhalf a line{\"t\":\"done\",\"code\":0}\n{\"t\":\"lo".utf8))
        #expect(all.count == 4)
        #expect(all[0].t == .log && all[0].msg == "ntfs: warning")
        #expect(all[1].msg == "a")
        #expect(all[2].t == .log && all[2].msg == "half a line")
        #expect(all[3].t == .done && all[3].code == 0)
        all = s.feed(Data("g\",\"msg\":\"b\"}\n".utf8))
        #expect(all.count == 1 && all[0].msg == "b")
        #expect(s.feed(Data("{not json\n".utf8)).first?.msg == "{not json")
        _ = s.feed(Data("{\"t\":\"done\",\"code\":5}".utf8))
        #expect(s.finish().first?.code == 5)
    }
}
