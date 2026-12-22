import Foundation
import Synchronization
@testable import MarginaliaSources

func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: Bundle.module.resourceURL!.appending(path: "Fixtures/" + name))
}

/// Per-session `URLProtocol` stub for offline tests.
final class Stub: URLProtocol {
    struct Answer: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var error: URLError.Code?
        static func html(_ text: String) -> Answer { Answer(headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(text.utf8)) }
        static func json(_ data: Data, status: Int = 200) -> Answer { Answer(status: status, headers: ["Content-Type": "application/json"], body: data) }
        static func redirect(_ to: String) -> Answer { Answer(status: 302, headers: ["Location": to]) }
    }
    struct Log: Sendable { var url: String, method: String, agent: String?, at: ContinuousClock.Instant }
    private struct Site { var routes: [String: Answer]; var log: [Log] = [] }
    private static let sites = Mutex<[String: Site]>([:])

    /// Matches routes by longest URL prefix.
    static func session(_ routes: [String: Answer]) -> (session: URLSession, id: String) {
        let id = UUID().uuidString
        sites.withLock { $0[id] = Site(routes: routes) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        config.httpAdditionalHeaders = ["X-Stub": id]
        return (URLSession(configuration: config), id)
    }
    static func log(_ id: String) -> [Log] { sites.withLock { $0[id]?.log ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: "X-Stub") ?? "", url = request.url!, address = url.absoluteString
        let entry = Log(url: address, method: request.httpMethod ?? "", agent: request.value(forHTTPHeaderField: "User-Agent"), at: .now)
        let answer = Self.sites.withLock { sites -> Answer in
            sites[id]?.log.append(entry)
            return sites[id]?.routes.filter { address.hasPrefix($0.key) }.max { $0.key.count < $1.key.count }?.value ?? Answer(status: 404)
        }
        if let code = answer.error { client?.urlProtocol(self, didFailWithError: URLError(code)); return }
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/2", headerFields: answer.headers)!
        if let location = answer.headers["Location"], (300..<400).contains(answer.status) {
            var next = URLRequest(url: URL(string: location, relativeTo: url)!.absoluteURL)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            next.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

func reader(_ routes: [String: Stub.Answer], gap: Duration = .zero) -> (reader: SourceReader, id: String) {
    let (session, id) = Stub.session(routes)
    return (SourceReader(session: session, gate: ArxivGate(gap: gap), useWebView: false), id)
}
