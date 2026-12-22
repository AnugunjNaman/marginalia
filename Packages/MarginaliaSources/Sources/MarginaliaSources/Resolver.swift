import Foundation
import MarginaliaCore
import Synchronization

/// Expands URL shorteners, stopping before requesting the final non-shortener target.
struct Resolver: Sendable {
    let fetcher: Fetcher

    func resolve(_ url: URL) async throws -> URL {
        guard Link.isShortener(url) else { return url }
        var current = url
        for _ in 0..<4 {
            let next = try await step(current)
            guard next != current else { break }
            current = next
            if !Self.looksShort(current) { return current }
        }
        if current == url { throw AppFailure(.notFound, "This short link no longer leads anywhere.") }
        return current
    }

    private func step(_ url: URL) async throws -> URL {
        let host = Fetcher.host(url)
        var failure: (any Error)?
        for method in ["HEAD", "GET"] {
            let trail = RedirectTrail()
            do {
                var request = fetcher.request(url, accept: "text/html", timeout: 15, method: method)
                if method == "GET" { request.setValue("bytes=0-65535", forHTTPHeaderField: "Range") }
                if method == "HEAD" {
                    let (_, response) = try await fetcher.session.data(for: request, delegate: trail)
                    if let last = trail.last { return last }
                    if let status = (response as? HTTPURLResponse)?.statusCode, status == 404 || status == 410 {
                        throw AppFailure(.notFound, "This short link no longer leads anywhere.")
                    }
                } else {
                    let (data, response) = try await fetcher.session.data(for: request, delegate: trail)
                    if let last = trail.last { return last }
                    if let failure = Failures.from(response, host: host) { throw failure }
                    if let target = Self.target(inPage: String(decoding: data.prefix(65_536), as: UTF8.self), base: url) { return target }
                    return url
                }
            } catch {
                // Return the resolved redirect target even if the final request fails.
                if let last = trail.last { return last }
                failure = Failures.from(error, host: host)
                if failure is CancellationError || (failure as? AppFailure)?.kind == .offline || (failure as? AppFailure)?.kind == .notFound { break }
            }
        }
        if let failure { throw failure }
        return url
    }

    static func looksShort(_ url: URL) -> Bool {
        if Link.isShortener(url) { return true }
        return (url.host()?.count ?? 0) <= 10 && url.path().count <= 12 && url.path().count > 1 && url.query() == nil
            && url.pathComponents.count == 2
    }

    /// Extracts redirect targets from HTML interstitials (meta refresh, JS location, LinkedIn).
    static func target(inPage html: String, base: URL) -> URL? {
        let found = html.firstMatch(of: /(?i)http-equiv=["']?refresh["']?[^>]*?url=['"]?([^"'>]+)/)?.1
            ?? html.firstMatch(of: /(?i)external_url_click"[^>]*?href="([^"]+)"/)?.1
            ?? html.firstMatch(of: /(?i)location(?:\.href)?\s*=\s*["'](https?:[^"']+)["']/)?.1
            ?? html.firstMatch(of: /(?i)location\.replace\(["'](https?:[^"']+)["']\)/)?.1
        guard let found else { return nil }
        let text = found.replacing("&amp;", with: "&").replacing("\\/", with: "/")
        guard let url = URL(string: String(text), relativeTo: base)?.absoluteURL, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }
}

private final class RedirectTrail: NSObject, URLSessionTaskDelegate, Sendable {
    private let state = Mutex<URL?>(nil)
    var last: URL? { state.withLock { $0 } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        state.withLock { $0 = url }
        return Resolver.looksShort(url) ? request : nil
    }
}
