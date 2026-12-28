import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import DownloadSupport

#if canImport(Darwin) || canImport(FoundationNetworking)
/// Transfers inside the app's own process, like torrents: each request writes what arrives straight into its place in the
/// download's file. The system keeps nothing running when the app is suspended or ended.
public final class InAppTransport: NSObject, HttpTransport, URLSessionDataDelegate, @unchecked Sendable {
    /// One request. Touched only with the lock held.
    private final class Job {
        let spec: ChunkRequestSpec
        let task: URLSessionDataTask
        var response: HTTPResponseInfo?
        var handle: FileHandle?
        var received: Int64 = 0
        /// The answer passed `ResponseGate`; its body is being written.
        var accepted = false
        var failure: TransportFailure?
        var lastProgress: (time: Date, bytes: Int64)?

        init(spec: ChunkRequestSpec, task: URLSessionDataTask) { self.spec = spec; self.task = task }
    }

    private let allowInsecureRedirects: Bool
    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]          // by task identifier; a cancelled request is removed at once
    private var _session: URLSession?
    private let delegateQueue: OperationQueue
    private let continuation: AsyncStream<TransportEvent>.Continuation
    public let events: AsyncStream<TransportEvent>

    public init(allowInsecureRedirects: Bool = false) {
        self.allowInsecureRedirects = allowInsecureRedirects
        self.delegateQueue = OperationQueue()
        self.delegateQueue.maxConcurrentOperationCount = 1
        self.delegateQueue.name = "HttpDownloadCore.transport"
        var cont: AsyncStream<TransportEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
        super.init()
    }

    #if canImport(Darwin)
    /// Earlier versions transferred through a background session. This ends it, so that iOS stops working for requests
    /// nobody will read. Call once, off the main thread: creating such a session blocks until a system service answers.
    public static func discardBackgroundSession(identifier: String) {
        URLSession(configuration: .background(withIdentifier: identifier)).invalidateAndCancel()
    }
    #endif

    /// Call with the lock held.
    private func session() -> URLSession {
        if let s = _session { return s }
        let cfg = URLSessionConfiguration.default
        #if canImport(Darwin)
        cfg.waitsForConnectivity = true
        #endif
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 32      // the default would cap the connections chosen per download
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: delegateQueue)
        _session = s
        return s
    }

    // MARK: HttpTransport

    public func probe(url: URL, headers: [String: String], allowsCellular: Bool) async -> ProbeResponses {
        async let head = Self.probeRequest(url: url, headers: headers, method: "HEAD", range: nil, cellular: allowsCellular, allowInsecureRedirects: allowInsecureRedirects)
        async let ranged = Self.probeRequest(url: url, headers: headers, method: "GET", range: "bytes=0-0", cellular: allowsCellular, allowInsecureRedirects: allowInsecureRedirects)
        return ProbeResponses(head: await head, rangeProbe: await ranged)
    }

    public func start(_ spec: ChunkRequestSpec) {
        var request = URLRequest(url: spec.url)
        request.httpMethod = "GET"
        for (k, v) in spec.headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let r = spec.range {
            request.setValue("bytes=\(r.lowerBound)-\(r.upperBound)", forHTTPHeaderField: "Range")
            if let ir = spec.ifRange { request.setValue(ir, forHTTPHeaderField: "If-Range") }
        }
        request.allowsCellularAccess = spec.allowsCellular
        request.cachePolicy = .reloadIgnoringLocalCacheData

        lock.lock()
        let task = session().dataTask(with: request)
        jobs[task.taskIdentifier] = Job(spec: spec, task: task)
        lock.unlock()
        task.resume()
    }

    /// When this returns, nothing of the cancelled requests is written any more.
    public func cancel(downloadID: UUID, chunk: Int?) {
        var tasks: [URLSessionDataTask] = []
        lock.lock()
        for (identifier, job) in jobs where job.spec.downloadID == downloadID && (chunk == nil || job.spec.chunkIndex == chunk) {
            try? job.handle?.close()
            jobs[identifier] = nil
            tasks.append(job.task)
        }
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(accept(response, for: dataTask.taskIdentifier) ? .allow : .cancel)
    }

    private func accept(_ response: URLResponse, for identifier: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let job = jobs[identifier], let http = response as? HTTPURLResponse else { return false }
        let info = Self.info(from: http)
        job.response = info
        guard job.failure == nil, ResponseGate.accepts(info, range: job.spec.range) else { return false }
        do {
            let handle = try FileHandle(forWritingTo: job.spec.destination)     // never creates: a removed file stays removed
            try handle.seek(toOffset: UInt64(job.spec.offset))
            job.handle = handle
            job.accepted = true
            return true
        } catch {
            job.failure = TransportFailure(kind: .fileUnavailable, message: "cannot open the download file: \(error.localizedDescription)")
            return false
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var progress: TransportEvent?
        var abort = false
        lock.lock()
        if let job = jobs[dataTask.taskIdentifier], job.accepted, job.failure == nil, let handle = job.handle {
            if let range = job.spec.range, job.received + Int64(data.count) > Int64(range.count) {
                job.failure = TransportFailure(kind: .other, message: "the server sent more than was asked for")
                abort = true
            } else {
                do {
                    try handle.write(contentsOf: data)
                    job.received += Int64(data.count)
                    let now = Date()
                    if job.lastProgress.map({ now.timeIntervalSince($0.time) >= 0.25 || job.received - $0.bytes >= 512 * 1024 }) ?? true {
                        job.lastProgress = (now, job.received)
                        progress = .progress(id: job.spec.downloadID, chunk: job.spec.chunkIndex, token: job.spec.token,
                                             bytesReceived: job.received)
                    }
                } catch {
                    job.failure = Self.writeFailure(error)
                    abort = true
                }
            }
        }
        lock.unlock()
        if let progress { continuation.yield(progress) }
        if abort { dataTask.cancel() }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs.removeValue(forKey: task.taskIdentifier)
        try? job?.handle?.close()
        lock.unlock()
        guard let job else { return }               // cancelled
        let id = job.spec.downloadID, chunk = job.spec.chunkIndex, token = job.spec.token
        if let failure = job.failure {
            continuation.yield(.failed(id: id, chunk: chunk, token: token, failure: failure))
        } else if let response = job.response, !job.accepted {
            // Refused by the gate (and cancelled by us): the manager reads the reason from the answer itself.
            continuation.yield(.finished(id: id, chunk: chunk, token: token, response: response, fileSize: 0))
        } else if let error {
            continuation.yield(.failed(id: id, chunk: chunk, token: token, failure: Self.requestFailure(error)))
        } else if let response = job.response {
            continuation.yield(.finished(id: id, chunk: chunk, token: token, response: response, fileSize: job.received))
        } else {
            continuation.yield(.failed(id: id, chunk: chunk, token: token, failure: TransportFailure(kind: .other, message: "no HTTP response")))
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let fromScheme = task.originalRequest?.url?.scheme?.lowercased()
        let toScheme = request.url?.scheme?.lowercased()
        if fromScheme == "https", toScheme == "http", !allowInsecureRedirects {
            lock.lock()
            jobs[task.taskIdentifier]?.failure = TransportFailure(kind: .insecureRedirect, message: "redirect to http was blocked")
            lock.unlock()
            completionHandler(nil)
            return
        }
        var next = request
        if task.originalRequest?.url?.host != request.url?.host {
            for name in URLRedaction.sensitiveHeaderNames { next.setValue(nil, forHTTPHeaderField: name) }
        }
        completionHandler(next)
    }

    // MARK: failures

    private static func writeFailure(_ error: Error) -> TransportFailure {
        let ns = error as NSError
        let full = isDiskFull(ns) || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map(isDiskFull) ?? false)
        return TransportFailure(kind: full ? .outOfSpace : .fileUnavailable,
                                message: "cannot write the download file: \(ns.localizedDescription)")
    }

    private static func isDiskFull(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain { return error.code == 28 }        // ENOSPC
        return error.domain == NSCocoaErrorDomain && error.code == 640          // NSFileWriteOutOfSpaceError
    }

    private static func requestFailure(_ error: Error) -> TransportFailure {
        let ns = error as NSError
        let kind: TransportFailure.Kind
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled: kind = .cancelled
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                 NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                 NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff: kind = .connectivity
            default: kind = .other
            }
        } else { kind = .other }
        return TransportFailure(kind: kind, message: "\(ns.domain) \(ns.code): \(URLRedaction.redactingURLs(in: ns.localizedDescription))")
    }

    // MARK: helpers

    static func info(from r: HTTPURLResponse) -> HTTPResponseInfo {
        var headers: [String: String] = [:]
        for (k, v) in r.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k] = v } }
        return HTTPResponseInfo(statusCode: r.statusCode, headers: headers, url: r.url)
    }

    private static func probeRequest(url: URL, headers: [String: String], method: String, range: String?,
                                     cellular: Bool, allowInsecureRedirects: Bool) async -> HTTPResponseInfo? {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.allowsCellularAccess = cellular
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }

        let collector = ProbeCollector(allowInsecureRedirects: allowInsecureRedirects)
        let session = URLSession(configuration: .ephemeral, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return await withCheckedContinuation { cont in
            collector.install(cont)
            session.dataTask(with: request).resume()
        }
    }
}

private final class ProbeCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<HTTPResponseInfo?, Never>?
    private let allowInsecureRedirects: Bool
    init(allowInsecureRedirects: Bool) { self.allowInsecureRedirects = allowInsecureRedirects }
    func install(_ c: CheckedContinuation<HTTPResponseInfo?, Never>) { lock.lock(); continuation = c; lock.unlock() }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); self.response = response as? HTTPURLResponse; lock.unlock()
        completionHandler(.cancel)                                  // headers are all we need
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if task.originalRequest?.url?.scheme?.lowercased() == "https", request.url?.scheme?.lowercased() == "http", !allowInsecureRedirects {
            completionHandler(nil); return
        }
        var next = request
        if task.originalRequest?.url?.host != request.url?.host {
            for name in URLRedaction.sensitiveHeaderNames { next.setValue(nil, forHTTPHeaderField: name) }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let c = continuation; continuation = nil
        let r = response
        lock.unlock()
        c?.resume(returning: r.map { InAppTransport.info(from: $0) })
    }
}
#endif
