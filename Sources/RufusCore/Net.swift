import Foundation
import Network

// The WinINet requests of net.c (GetInternetSession, HttpOpenRequest/HttpSendRequest/InternetReadFile) with
// URLSession: same headers, same timeouts, same refusal of HTTPS → HTTP redirects.

/// A flag set once, from any thread.
public final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    public init() {}
    public var isSet: Bool { lock.lock(); defer { lock.unlock() }; return used }
    public func set() { _ = take() }
    /// Sets the flag; true for the caller that set it.
    public func take() -> Bool { lock.lock(); defer { lock.unlock() }; if used { return false }; used = true; return true }
}

public enum Net {
    /// NET_SESSION_TIMEOUT (rufus.h): connect, send and receive timeouts, in seconds.
    public static let sessionTimeout: TimeInterval = 3.5

    /// The default agent of GetInternetSession(): "Rufus/%d.%d.%d (Windows NT %lu.%lu%s)".
    public static var userAgent: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "MacRufus/\(MacRufusVersion.display) (macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion))"
    }

    public struct Response: Sendable {
        public var status = 0
        public var headers: [String: String] = [:]
        /// Content-Length, -1 if the server sent none
        public var expected: Int64 = -1
        public var data = Data()
        /// Bytes received (also when they went to a file)
        public var received: UInt64 = 0
        public var error: String?
        /// The URLError code of a failed transfer
        public var errorCode: Int?
        /// "Refusing to follow a redirect from HTTPS to a non HTTPS URL"
        public var downgraded = false
        public var cancelled = false
        /// More data than announced, or than `maxBuffer`
        public var tooLarge = false
        /// The announced length was over `maxBuffer`: refused before the body was read
        public var overLimit = false
        public init() {}
        public func header(_ name: String) -> String? { headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value }
    }

    /// Test hook: URLProtocol classes the session tries first
    nonisolated(unsafe) static var protocolClasses: [AnyClass] = []

    /// One request. The body goes to `file` when given, otherwise to memory (refused beyond `maxBuffer`).
    /// `progress(received, expected)` is called from the session queue; `cancelled()` is polled there.
    /// `requireLength`: DownloadToFileOrBufferEx() fails on a 200 without Content-Length before it reads the body
    /// (net.c: "Unable to retrieve file length"); the default requires it for a file and for a buffer without a
    /// limit (Rufus' downloads), not for a request with its own `maxBuffer` (Fido's web requests). A file never
    /// receives more than the announced length.
    public static func request(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = sessionTimeout,
                        userAgent: String? = nil, file: FileHandle? = nil, maxBuffer: Int64 = Int64.max,
                        requireLength: Bool? = nil, followRedirects: Bool = true, headersOnly: Bool = false,
                        onResponse: (@Sendable (Int, Int64) -> Void)? = nil,
                        progress: (@Sendable (UInt64, Int64) -> Void)? = nil,
                        cancelled: (@Sendable () -> Bool)? = nil) async -> Response {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.setValue(userAgent ?? Net.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        // Must use "Accept-Encoding: identity" to get the file size
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = timeout
        if !protocolClasses.isEmpty { cfg.protocolClasses = protocolClasses + (cfg.protocolClasses ?? []) }
        let d = Delegate(file: file, maxBuffer: maxBuffer, requireLength: requireLength ?? (file != nil || maxBuffer == Int64.max),
                         followRedirects: followRedirects, headersOnly: headersOnly,
                         onResponse: onResponse, progress: progress, cancelled: cancelled)
        let session = URLSession(configuration: cfg, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return await withCheckedContinuation { (c: CheckedContinuation<Response, Never>) in
            d.done = { c.resume(returning: $0) }
            session.dataTask(with: req).resume()
        }
    }

    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let file: FileHandle?, maxBuffer: Int64, requireLength: Bool, followRedirects: Bool, headersOnly: Bool
        let onResponse: (@Sendable (Int, Int64) -> Void)?
        let progress: (@Sendable (UInt64, Int64) -> Void)?, cancelled: (@Sendable () -> Bool)?
        var r = Response()
        var done: ((Response) -> Void)?
        init(file: FileHandle?, maxBuffer: Int64, requireLength: Bool, followRedirects: Bool, headersOnly: Bool,
             onResponse: (@Sendable (Int, Int64) -> Void)?, progress: (@Sendable (UInt64, Int64) -> Void)?,
             cancelled: (@Sendable () -> Bool)?) {
            self.file = file; self.maxBuffer = maxBuffer; self.requireLength = requireLength
            self.followRedirects = followRedirects; self.headersOnly = headersOnly
            self.onResponse = onResponse; self.progress = progress; self.cancelled = cancelled
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            // IsDowngradedRequest(): WinINet would follow it silently, so Rufus checks the final URL itself
            if task.originalRequest?.url?.scheme?.lowercased() == "https" && request.url?.scheme?.lowercased() != "https" {
                r.downgraded = true
                task.cancel()
                completionHandler(nil)
                return
            }
            completionHandler(followRedirects ? request : nil)
        }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let h = response as? HTTPURLResponse {
                r.status = h.statusCode
                for (k, v) in h.allHeaderFields { r.headers["\(k)"] = "\(v)" }
                if let l = r.header("Content-Length"), let n = Int64(l.trimmingCharacters(in: .whitespaces)) { r.expected = n }
            }
            onResponse?(r.status, r.expected)
            // Only a 200 has a body worth reading (HTTP_QUERY_STATUS_CODE is checked before InternetReadFile)
            if r.status != 200 || headersOnly { completionHandler(.cancel); finish(nil); return }
            if requireLength && r.expected < 0 { completionHandler(.cancel); finish(nil); return }
            if file == nil && r.expected > maxBuffer {
                r.tooLarge = true; r.overLimit = true
                completionHandler(.cancel); finish(nil); return
            }
            completionHandler(.allow)
        }
        func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if cancelled?() == true { r.cancelled = true; dataTask.cancel(); return }
            if let f = file {
                // More than announced: counted, not written, and the download ends short of complete
                if r.expected >= 0 && r.received + UInt64(data.count) > UInt64(r.expected) {
                    r.received += UInt64(data.count); dataTask.cancel(); return
                }
                do { try f.write(contentsOf: data) } catch { r.error = "\(error.localizedDescription)"; dataTask.cancel(); return }
            } else {
                // WinINet does not enforce Content-Length: never receive more than announced
                if Int64(r.data.count + data.count) > (r.expected >= 0 ? r.expected : maxBuffer) { r.tooLarge = true; dataTask.cancel(); return }
                r.data.append(data)
            }
            r.received += UInt64(data.count)
            progress?(r.received, r.expected)
        }
        func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let e = error as? URLError, e.code == .cancelled {
                finish(nil)
            } else {
                if r.error == nil, let e = error as? URLError { r.errorCode = e.code.rawValue }
                finish(error.map { $0.localizedDescription })
            }
        }
        private func finish(_ e: String?) {
            if r.error == nil { r.error = e }
            guard let d = done else { return }
            done = nil
            d(r)
        }
    }

    /// INetworkListManager_get_IsConnectedToInternet() of GetInternetSession().
    public static func isConnectedToInternet() async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let m = NWPathMonitor()
            let once = Flag()
            m.pathUpdateHandler = { p in
                guard once.take() else { return }
                m.cancel()
                c.resume(returning: p.status == .satisfied)
            }
            m.start(queue: DispatchQueue.global())
        }
    }

    /// HTTP_QUERY_DATE: the server's Date header, in FILETIME seconds.
    public static func serverTime(_ r: Response) -> Int64? {
        guard let s = r.header("Date") else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let d = f.date(from: s) else { return nil }
        return RufusUpdateCheck.fileTimeSeconds(d)
    }

    /// GetShortName(url): the last path component without its query or fragment.
    public static func shortName(_ url: String) -> String {
        guard url.count >= 5 else { return "" }
        let chars = Array(url)
        var i = chars.count - 2
        while i > 0 && chars[i] != "/" { i -= 1 }
        var s = String(chars[(i > 0 ? i + 1 : 0)...])
        for q in ["%3F", "%3f"] { if let r = s.range(of: q) { s = String(s[..<r.lowerBound]) } }
        if let i = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<i]) }
        return s
    }
}
