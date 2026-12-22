import Foundation
import MarginaliaCore
import Synchronization

/// Removes its temporary file on deinit unless `keep()` transfers ownership.
final class TemporaryFile: Sendable {
    let url: URL
    private let kept = Mutex(false)
    init(_ url: URL) { self.url = url }
    func keep() -> URL { kept.withLock { $0 = true }; return url }
    deinit { if !kept.withLock({ $0 }) { try? FileManager.default.removeItem(at: url) } }
}

struct Fetched: Sendable {
    let file: TemporaryFile
    /// Final URL after redirects.
    let url: URL
    let mime: String
    let charset: String?

    var isPDF: Bool {
        if mime == "application/pdf" { return true }
        guard ["application/octet-stream", "binary/octet-stream", "application/x-pdf", ""].contains(mime) else { return false }
        return Self.startsWithPDFMark(file.url)
    }

    /// Checks the first 1 KB for "%PDF" to tolerate leading junk bytes.
    static func startsWithPDFMark(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 1024))?.range(of: Data("%PDF".utf8)) != nil
    }
}

struct Fetcher: Sendable {
    static let userAgent = "Marginalia/1.0"
    static let pageLimit: Int64 = 15 << 20
    static let pdfLimit: Int64 = 150 << 20
    static let imageLimit: Int64 = 25 << 20

    let session: URLSession

    static func defaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 4
        config.urlCache = URLCache(memoryCapacity: 4 << 20, diskCapacity: 0)
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    /// Streams to disk; pages and PDFs share this path until response MIME is known.
    func download(_ url: URL, accept: String = "text/html,application/xhtml+xml,application/pdf;q=0.9,*/*;q=0.5") async throws -> Fetched {
        try await preferringHTTPS(url) { url, timeout in
            let host = Self.host(url)
            let limiter = TransferLimit(page: Self.pageLimit, pdf: Self.pdfLimit)
            let (location, response) = try await send(host: host, limiter: limiter) {
                try await session.download(for: request(url, accept: accept, timeout: timeout), delegate: limiter)
            }
            let file = TemporaryFile(location)
            if let failure = Failures.from(response, host: host) { throw failure }
            let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
            if size > limiter.limit(for: response) { throw TransferLimit.tooBig(host) }
            return Fetched(file: file, url: response.url ?? url, mime: response.mimeType?.lowercased() ?? "",
                           charset: response.textEncodingName)
        }
    }

    func data(_ url: URL, accept: String, limit: Int64 = pageLimit, anyStatus: Bool = false) async throws -> (Data, URLResponse) {
        let host = Self.host(url)
        let limiter = TransferLimit(page: limit, pdf: limit)
        let (data, response) = try await send(host: host, limiter: limiter) {
            try await session.data(for: request(url, accept: accept, timeout: nil), delegate: limiter)
        }
        if !anyStatus, let failure = Failures.from(response, host: host) { throw failure }
        if data.count > limit { throw TransferLimit.tooBig(host) }
        return (data, response)
    }

    func request(_ url: URL, accept: String, timeout: TimeInterval?, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let timeout { request.timeoutInterval = timeout }
        return request
    }

    static func host(_ url: URL) -> String { (url.host() ?? "The site").replacing(/^www\./, with: "") }

    /// Upgrades plain `http` to `https` first (ATS blocks cleartext by default) with fallback.
    private func preferringHTTPS<T>(_ url: URL, _ work: (URL, TimeInterval?) async throws -> T) async throws -> T {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host() != nil else {
            throw AppFailure(.other, "Only http and https links can be opened.")
        }
        guard scheme == "http", url.port == nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return try await work(url, nil)
        }
        parts.scheme = "https"
        do { return try await work(parts.url ?? url, 12) } catch let failure as AppFailure where [.temporary, .other].contains(failure.kind) {
            do { return try await work(url, nil) } catch is AppFailure { throw failure }
        }
    }

    /// Retries once on stale keep-alive connections (`.networkConnectionLost`).
    private func send<T>(host: String, limiter: TransferLimit, _ work: () async throws -> T) async throws -> T {
        do {
            do { return try await work() } catch let error as URLError where error.code == .networkConnectionLost {
                return try await work()
            }
        } catch {
            if limiter.exceeded { throw TransferLimit.tooBig(host) }
            throw Failures.from(error, host: host)
        }
    }
}

/// Cancels a `URLSessionTask` as soon as received or expected bytes exceed the limit.
final class TransferLimit: NSObject, URLSessionTaskDelegate, Sendable {
    private let page: Int64
    private let pdf: Int64
    private let overflow = Mutex(false)
    private let observation = Mutex<Observation?>(nil)
    private struct Observation: @unchecked Sendable { let token: NSKeyValueObservation }

    init(page: Int64, pdf: Int64) { self.page = page; self.pdf = pdf }

    var exceeded: Bool { overflow.withLock { $0 } }

    /// Only PDF or octet-stream responses get the PDF size limit.
    func limit(for response: URLResponse?) -> Int64 {
        guard let mime = response?.mimeType?.lowercased() else { return pdf }
        return mime.hasSuffix("pdf") || mime.hasSuffix("octet-stream") ? pdf : page
    }

    static func tooBig(_ host: String) -> AppFailure {
        AppFailure(.unreadable, "The file on \(host) is too large to read.")
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let token = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self, max(task.countOfBytesReceived, task.countOfBytesExpectedToReceive) > limit(for: task.response) else { return }
            overflow.withLock { $0 = true }
            task.cancel()
        }
        observation.withLock { $0 = Observation(token: token) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        observation.withLock { $0 = nil }
    }
}
