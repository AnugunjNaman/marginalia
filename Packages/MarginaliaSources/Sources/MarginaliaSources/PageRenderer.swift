import Foundation
import MarginaliaCore
import WebKit

/// Renders JS-heavy pages in an offscreen `WKWebView`, serialized one at a time.
///
/// WebKit callbacks, JS completions, and timeouts all funnel into one `AsyncStream` so `load` never
/// directly awaits a hung web content process, preserving timeout and cancellation guarantees.
@MainActor
final class PageRenderer: NSObject {
    struct Page: Sendable { var html: Data; var url: URL }

    private enum Event {
        case ready, parsed, finished, failed(any Error)
        /// JS responses; nil if the page navigated away mid-call.
        case settled(height: Double?), html(String?)
        case hurry, timedOut
    }

    private static let line = Turnstile()
    private static var blocker: WKContentRuleList?
    /// Weak reference exposed for tests to verify web view teardown.
    static private(set) weak var latest: WKWebView?

    static func render(_ url: URL, timeout: Duration = .seconds(20)) async throws -> Page {
        try await line.enter()
        let renderer = PageRenderer()
        do {
            let page = try await renderer.load(url, timeout: timeout)
            renderer.close()
            await line.leave()
            return page
        } catch {
            renderer.close()
            await line.leave()
            throw Failures.from(error, host: Fetcher.host(url))
        }
    }

    private var webView: WKWebView?
    private let events: AsyncStream<Event>
    private let send: AsyncStream<Event>.Continuation

    private override init() {
        (events, send) = AsyncStream.makeStream()
        super.init()
    }

    private func load(_ url: URL, timeout: Duration) async throws -> Page {
        let deadline = ContinuousClock.now + timeout
        let clock = Task.detached { [send] in
            try await Task.sleep(until: deadline - timeout / 5, clock: .continuous)
            send.yield(.hurry)
            try await Task.sleep(until: deadline, clock: .continuous)
            send.yield(.timedOut)
        }
        defer { clock.cancel() }

        prepareBlocker()
        var best: Page?
        var rounds = 0
        // Tracks in-flight JS query and pending navigation/DOM events.
        var asking = false, changed = false
        var hurried = false, answered = true

        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready:
                guard webView == nil else { break }
                let webView = makeWebView()
                self.webView = webView
                webView.load(URLRequest(url: url, timeoutInterval: 20))
            case .parsed, .finished:
                if asking || hurried { changed = true } else { asking = true; askToSettle(until: deadline) }
            case .settled(let height):
                guard !hurried else { break }
                asking = height != nil || changed
                guard let height else {
                    // Nil height means navigation interrupted the call; re-settle if a new load arrived.
                    if changed { changed = false; askToSettle(until: deadline) }
                    break
                }
                pageHeight = height
                askForHTML()
            case .html(let html):
                answered = true
                asking = false
                if let html { best = Page(html: Data(html.utf8), url: webView?.url ?? url) }
                if hurried { if let best { return best }; break }
                guard let best else {
                    if changed { changed = false; asking = true; askToSettle(until: deadline) }
                    break
                }
                // Grow viewport height incrementally to trigger virtualized/lazy-rendered content.
                let wanted = min(pageHeight + 1500, 60_000)
                guard let webView, html != nil, rounds < 5, pageHeight > webView.frame.height + 100, wanted > webView.frame.height, deadline - .now > .seconds(4) else { return best }
                rounds += 1
                webView.frame.size.height = wanted
                asking = true
                askToSettle(until: deadline)
            case .hurry:
                if let best { return best }
                hurried = true
                answered = false
                askForHTML()
            case .failed(let error):
                if let best { return best }
                throw error
            case .timedOut:
                if let best { return best }
                // Timeout while JS is unresponsive is permanent; slow load is retryable.
                throw answered ? URLError(.timedOut) : AppFailure(.unreadable, "The page on \(Fetcher.host(url)) keeps running scripts without ever finishing, so it can’t be read.")
            }
        }
        throw CancellationError()
    }

    private var pageHeight = 0.0

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.suppressesIncrementalRendering = true
        config.applicationNameForUserAgent = Fetcher.userAgent
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Prevent WebKit from suspending offscreen web views.
        config.preferences.inactiveSchedulingPolicy = .none
        let content = config.userContentController
        if let blocker = Self.blocker { content.add(blocker) }
        content.add(self, contentWorld: .defaultClient, name: "parsed")
        content.addUserScript(WKUserScript(source: "webkit.messageHandlers.parsed.postMessage(1)", injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // Stub blocking dialogs so hostile scripts cannot stall the main thread.
        content.addUserScript(WKUserScript(source: "window.alert = window.print = () => {}; window.confirm = () => false; window.prompt = () => null;",
                                           injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1100, height: 5000), configuration: config)
        webView.navigationDelegate = self
        Self.latest = webView
        return webView
    }

    // Use completion handlers instead of async/await so a hung WebContent process cannot retain the view.

    private func askForHTML() {
        // Bake computed visibility and inline-block layout into attributes before serializing HTML.
        webView?.callAsyncJavaScript("""
            for (const e of document.body?.querySelectorAll("*") ?? []) {
                const style = getComputedStyle(e);
                if (style.display === "none" || style.visibility === "hidden") e.setAttribute("hidden", "");
                else if ((e.tagName === "DIV" || e.tagName === "P") && style.display.startsWith("inline")) e.setAttribute("data-inline", "");
            }
            return document.documentElement.outerHTML;
            """, arguments: [:], in: nil, in: .defaultClient) { [send] result in send.yield(.html((try? result.get()) as? String)) }
    }

    /// Resolves with full scroll height once DOM mutations settle and text appears.
    private func askToSettle(until deadline: ContinuousClock.Instant) {
        let left = Double((deadline - .now).components.seconds)
        webView?.callAsyncJavaScript("""
            return await new Promise(done => {
                const root = document.documentElement, started = Date.now();
                let quiet;
                const finish = () => {
                    observer.disconnect(); clearTimeout(quiet); clearTimeout(limit);
                    let height = root.scrollHeight;
                    // Many apps scroll an inner box instead of the page.
                    for (const e of document.querySelectorAll("main, div, section")) if (e.clientHeight > innerHeight * 0.5) height = Math.max(height, e.scrollHeight);
                    done(height);
                };
                const rest = () => {
                    const enough = (document.body?.innerText.length ?? 0) > 800;
                    if (enough || Date.now() - started > longest * 0.6) finish(); else quiet = setTimeout(rest, 700);
                };
                const observer = new MutationObserver(() => { clearTimeout(quiet); quiet = setTimeout(rest, 700) });
                const limit = setTimeout(finish, longest);
                observer.observe(root, { childList: true, subtree: true, characterData: true });
                quiet = setTimeout(rest, 700);
            });
            """, arguments: ["longest": max(1, min(10, left - 2)) * 1000], in: nil, in: .defaultClient) { [send] result in
                send.yield(.settled(height: (try? result.get()) as? Double))
            }
    }

    private func close() {
        send.finish()
        guard let webView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        // Releasing WKWebView leaves a wedged WebContent process spinning. Private selector; not App Store safe.
        let end = Selector(("_killWebContentProcessAndResetState"))
        if webView.responds(to: end) { webView.perform(end) }
        self.webView = nil
    }

    /// Compiles content-blocking rules once per launch, then yields `.ready`.
    private func prepareBlocker() {
        guard Self.blocker == nil, let store = WKContentRuleListStore.default() else { send.yield(.ready); return }
        let rules = #"[{"trigger":{"url-filter":".*","resource-type":["image","font","media"]},"action":{"type":"block"}}]"#
        store.compileContentRuleList(forIdentifier: "marginalia-text-only", encodedContentRuleList: rules) { [send] list, _ in
            Self.blocker = list
            send.yield(.ready)
        }
    }
}

extension PageRenderer: WKNavigationDelegate, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { send.yield(.parsed) }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { send.yield(.finished) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { report(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { report(error) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        send.yield(.failed(AppFailure(.temporary, "The page used too much memory and was closed.")))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let scheme = action.request.url?.scheme?.lowercased() else { return .cancel }
        if action.shouldPerformDownload || action.targetFrame == nil { return .cancel }
        return ["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return .allow }
        if let failure = Failures.from(response.response, host: response.response.url.map(Fetcher.host) ?? "The site") {
            send.yield(.failed(failure))
            return .cancel
        }
        return response.canShowMIMEType ? .allow : .cancel
    }

    private func report(_ error: any Error) {
        // Ignore NSURLErrorCancelled and WebKitErrorFrameLoadInterruptedByPolicyChange (102) on redirects.
        let code = (error as NSError).code
        if code == NSURLErrorCancelled || code == 102 { return }
        send.yield(.failed((error as NSError).domain == NSURLErrorDomain ? URLError(URLError.Code(rawValue: code)) : error))
    }
}
