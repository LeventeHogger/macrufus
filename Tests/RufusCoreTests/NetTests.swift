import Foundation
import Testing
@testable import RufusCore

/// A server stub: each URL path answers 200 with the given headers, then sends its body in 4 KB chunks, one every
/// few milliseconds, until the client stops it. Records how much it sent.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var length: Int?; var body: Data }
    nonisolated(unsafe) static var replies: [String: Reply] = [:]
    nonisolated(unsafe) static var sent: [String: Int] = [:]
    static let lock = NSLock()
    private let stopped = Flag()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        Self.lock.lock(); let reply = Self.replies[path]!; Self.sent[path] = 0; Self.lock.unlock()
        var headers = ["Content-Type": "application/octet-stream"]
        if let l = reply.length { headers["Content-Length"] = "\(l)" }
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        send(reply.body, 0, path)
    }

    private func send(_ body: Data, _ at: Int, _ path: String) {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in
            guard !stopped.isSet else { return }
            if at >= body.count { client?.urlProtocolDidFinishLoading(self); return }
            let chunk = body.subdata(in: at..<min(body.count, at + 4096))
            Self.lock.lock(); Self.sent[path, default: 0] += chunk.count; Self.lock.unlock()
            client?.urlProtocol(self, didLoad: chunk)
            send(body, at + chunk.count, path)
        }
    }

    override func stopLoading() { stopped.set() }

    static func sent(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; return sent[path] ?? -1 }
}

/// DownloadToFileOrBufferEx() (net.c) fails on a reply without Content-Length before it reads the body, and never
/// takes more than the announced length; Net does the same, so a server cannot make MacRufus read an endless body.
@Suite(.serialized) struct NetTests {
    init() {
        Net.protocolClasses = [StubProtocol.self]
        StubProtocol.lock.lock()
        StubProtocol.replies = [
            "/nolength": .init(length: nil, body: Data(repeating: 0x41, count: 1 << 20)),
            "/ok": .init(length: 100_000, body: Data(repeating: 0x42, count: 100_000)),
            "/more": .init(length: 10, body: Data(repeating: 0x43, count: 1 << 20)),
            "/big": .init(length: 1 << 20, body: Data(repeating: 0x44, count: 1 << 20)),
        ]
        StubProtocol.lock.unlock()
    }

    static func url(_ p: String) -> URL { URL(string: "https://stub.invalid" + p)! }

    @Test func missingLengthIsRefusedBeforeTheBody() async {
        let r = await Net.request(Self.url("/nolength"), timeout: 60)
        #expect(r.status == 200 && r.expected == -1 && r.data.isEmpty && r.received == 0)
        #expect(StubProtocol.sent("/nolength") == 0)
        // Fido's web requests (their own limit) still read a reply without a length, up to that limit
        let f = await Net.request(Self.url("/nolength"), timeout: 60, maxBuffer: 2 << 20)
        #expect(f.data.count == 1 << 20 && !f.tooLarge)
        let g = await Net.request(Self.url("/nolength"), timeout: 60, maxBuffer: 64 * 1024)
        #expect(g.tooLarge && g.data.count <= 64 * 1024)
    }

    @Test func announcedLengthIsTheLimit() async throws {
        let ok = await Net.request(Self.url("/ok"), timeout: 60, maxBuffer: 256 * 1024, requireLength: true)
        #expect(ok.expected == 100_000 && ok.data == Data(repeating: 0x42, count: 100_000) && ok.error == nil)
        // More than announced: stopped at the length
        let more = await Net.request(Self.url("/more"), timeout: 60)
        #expect(more.tooLarge && more.data.count <= 10)
        #expect(StubProtocol.sent("/more") < 1 << 20)
        // Announced over the caller's limit (a 256-byte signature): refused before the body
        let big = await Net.request(Self.url("/big"), timeout: 60, maxBuffer: 256, requireLength: true)
        #expect(big.overLimit && big.data.isEmpty && StubProtocol.sent("/big") == 0)
    }

    @Test func fileDownloadsKeepToTheLength() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("net-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        func download(_ p: String) async throws -> (Net.Response, Data) {
            #expect(FileManager.default.createFile(atPath: path, contents: nil))
            let h = try #require(FileHandle(forWritingAtPath: path))
            let r = await Net.request(Self.url(p), timeout: 60, file: h)
            try h.close()
            return (r, try Data(contentsOf: URL(fileURLWithPath: path)))
        }
        let (more, written) = try await download("/more")
        #expect(written.count <= 10 && more.received != UInt64(more.expected))
        #expect(StubProtocol.sent("/more") < 1 << 20)
        let (none, nothing) = try await download("/nolength")
        #expect(none.expected == -1 && nothing.isEmpty && StubProtocol.sent("/nolength") == 0)
        let (ok, all) = try await download("/ok")
        #expect(ok.received == 100_000 && all == Data(repeating: 0x42, count: 100_000))
    }
}
