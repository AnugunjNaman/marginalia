#if os(macOS)
import Foundation
import MarginaliaCore
import Network
import Testing
import WebKit
@testable import MarginaliaSources

/// Tests hung/hostile pages on a local server, verifying timeouts and subsequent loads.
@Suite(.serialized) @MainActor struct PageRendererTests {
    nonisolated static let words = String(repeating: "Readable words that a script put on this page. ", count: 40)
    nonisolated static let normal = "<title>Fine</title><body><div id=a></div><script>setTimeout(() => { a.innerHTML = '<p>\(words)</p>' }, 200)</script></body>"

    private struct Outcome { var page: PageRenderer.Page?; var error: (any Error)?; var took: Duration }

    private func render(_ url: URL, limit: Duration = .seconds(20)) async -> Outcome {
        let start = ContinuousClock.now
        do { return Outcome(page: try await PageRenderer.render(url, timeout: limit), took: .now - start) } catch { return Outcome(error: error, took: .now - start) }
    }

    /// Reads the WebContent PID via private KVC key (test-only).
    private func process() async throws -> pid_t {
        for _ in 0..<100 {
            if let view = PageRenderer.latest, view.url != nil, view.responds(to: Selector(("_webProcessIdentifier"))),
               let pid = view.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 { return pid }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    private func secondsUntilGone(_ pid: pid_t) async throws -> Double? {
        let start = ContinuousClock.now
        while .now - start < .seconds(20) {
            if kill(pid, 0) != 0, errno == ESRCH { return Double((ContinuousClock.now - start) / .milliseconds(1)) / 1000 }
            try await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    @Test(.timeLimit(.minutes(2)), arguments: [
        ("/loop", false), ("/loop-later", false), ("/alerts", false), ("/redirects", false), ("/trickle", true), ("/hanging-script", true), ("/text-then-loop", true), ("/mutations", true),
    ]) func restlessPage(_ path: String, _ readable: Bool) async throws {
        // /text-then-loop triggers on viewport resize, so it needs a longer timeout.
        let limit = Duration.seconds(path == "/text-then-loop" ? 7 : 3)
        let server = try await TestServer.start()
        defer { server.stop() }
        async let restless = render(server.url(path), limit: limit)
        let pid = try await process()
        async let behind = render(server.url("/normal"))

        let first = await restless
        #expect(first.took < limit + .seconds(1.5), "\(path) took \(first.took)")
        if path == "/text-then-loop" { #expect(first.took > .seconds(4), "it never got stuck, so this proves nothing") }
        if readable {
            let page = try #require(first.page, "\(String(describing: first.error))")
            #expect(try ArticlePage.read(page.html, url: page.url, rendered: true).words > 200)
        } else if let page = first.page {
            #expect(try ArticlePage.read(page.html, url: page.url, rendered: true).words < 25)
        } else { #expect(first.error is AppFailure) }

        let second = await behind
        let page = try #require(second.page, "the page in line failed: \(String(describing: second.error))")
        #expect(String(decoding: page.html, as: UTF8.self).contains("Readable words"))
        #expect(second.took < limit + .seconds(8))

        let gone = try await secondsUntilGone(pid)
        #expect(gone != nil, "the web process of \(path) is still running")
        #expect(PageRenderer.latest == nil)
    }

    @Test(.timeLimit(.minutes(1))) func cancelling() async throws {
        let server = try await TestServer.start()
        defer { server.stop() }
        let stuck = Task { try await PageRenderer.render(server.url("/loop"), timeout: .seconds(60)) }
        let pid = try await process()
        let waiting = Task { try await PageRenderer.render(server.url("/loop"), timeout: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        waiting.cancel()
        stuck.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await #expect(throws: CancellationError.self) { try await stuck.value }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(await render(server.url("/normal")).page != nil)
        #expect(try await secondsUntilGone(pid) != nil)
    }
}

private final class TestServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-server")

    private init(_ listener: NWListener) { self.listener = listener }

    static func start() async throws -> TestServer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let server = TestServer(try NWListener(using: parameters))
        server.listener.newConnectionHandler = { [weak server] connection in
            guard let server else { return }
            connection.start(queue: server.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                server.answer(path, connection)
            }
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            server.listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            server.listener.start(queue: server.queue)
        }
        return server
    }

    func stop() { listener.cancel() }
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }

    private func answer(_ path: String, _ connection: NWConnection) {
        let text = "<p>\(PageRendererTests.words)</p>"
        let html: String? = switch path.split(separator: "?").first.map(String.init) ?? path {
        case "/normal": PageRendererTests.normal
        case "/loop": "<body>Loading<script>for (;;) {}</script></body>"
        case "/loop-later": "<body>Loading<script>addEventListener('load', () => setTimeout(() => { for (;;) {} }, 50))</script></body>"
        case "/alerts": "<body>Loading<script>for (;;) alert('Hello')</script></body>"
        case "/redirects": "<body>Moving<script>location.replace('/redirects?' + Math.random())</script></body>"
        case "/hanging-script": "<body>\(text)<script src='/never.js'></script></body>"
        case "/text-then-loop": "<body>\(text)<div style='height:20000px'></div><script>addEventListener('resize', () => { for (;;) {} })</script></body>"
        case "/mutations": "<body>\(text)<i id=n></i><script>setInterval(() => { n.textContent = Date.now() }, 20)</script></body>"
        default: nil
        }
        if let html {
            let body = Data(("<!doctype html>" + html).utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        } else if path == "/trickle" {
            connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<!doctype html><body>\(text)".utf8), completion: .idempotent)
            trickle(connection)
        }
        // Unmatched paths (e.g. /never.js) intentionally hang without replying.
    }

    private func trickle(_ connection: NWConnection) {
        queue.asyncAfter(deadline: .now() + 0.1) {
            connection.send(content: Data("<b>.</b>".utf8), completion: .contentProcessed { error in
                if error == nil { self.trickle(connection) } else { connection.cancel() }
            })
        }
    }
}
#endif
