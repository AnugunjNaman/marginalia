import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaSources

@Suite struct WebTests {
    static let paragraph = "Gradient descent finds good solutions more often than theory suggests, and this post looks at three reasons why that happens in practice, with examples."
    static let post = """
    <!doctype html><html><head><title>Why it works | Example Lab</title>
    <meta property="og:title" content="Why it works"><meta property="og:description" content="Three reasons.">
    <script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"BlogPosting","headline":"Why it works &amp; when","author":[{"@type":"Person","name":"Ada Example"},{"@type":"Person","name":"Bo Sample"}],"datePublished":"2024-03-05T10:00:00Z","publisher":{"name":"Example Lab"}}]}</script>
    <script src="https://cdn.example.com/katex/auto-render.js"></script><style>.x{}</style></head>
    <body><nav><a href="/">Home</a><a href="/about">About us</a></nav>
    <div class="layout toc-open:grid"><aside class="sidebar"><ul><li><a href="#one">One</a></li></ul></aside>
    <article><header><h1>Why it works &amp; when</h1><div class="byline">By Ada Example · 5 min read</div></header>
    <p>\(paragraph) See <a href="/notes?a=1">our notes</a>, <strong>carefully</strong> written.</p>
    <h2 id="one">One<a class="anchor" href="#one">#</a></h2><p>\(paragraph) The loss is \\(L = x^2\\) here.</p>
    <ul><li>First<ul><li>Nested</li></ul></li><li>Second</li></ul>
    <pre><code class="language-python">def f(x):
        return x  # &lt;ok&gt;
    </code></pre>
    <blockquote><p>Quoted words.</p></blockquote>
    <p>Rendered: <span class="katex"><span class="katex-mathml"><math><semantics><mi>y</mi><annotation encoding="application/x-tex">y = \\frac{1}{2}</annotation></semantics></math></span><span class="katex-html" aria-hidden="true">y=21</span></span>.</p>
    <table><tr><th>Model</th><th>Score</th></tr><tr><td>A | B</td><td>1.5</td></tr></table>
    <p style="display: none">Hidden text that nobody sees on the page at all.</p>
    <div class="share-buttons"><a href="https://x.com/share">Tweet this</a></div>
    <h3>Related posts</h3><ul><li><a href="/other">Another post</a></li></ul></article></div>
    <section class="comments"><p>\(paragraph) \(paragraph) A long comment.</p></section>
    <footer>© Example Lab. All rights reserved.</footer></body></html>
    """

    @Test func article() async throws {
        let (reader, id) = reader(["https://example.com/post": .html(Self.post)])
        let link = Link("https://example.com/post")!
        let facts = try await reader.metadata(for: link)
        #expect(facts.title == "Why it works & when")
        #expect(facts.authors == ["Ada Example", "Bo Sample"])
        #expect(facts.siteName == "Example Lab" && facts.abstract == "Three reasons.")
        #expect(facts.publishedAt == ISO8601DateFormatter().date(from: "2024-03-05T10:00:00Z"))

        let text = try await reader.text(for: link)
        #expect(Stub.log(id).count == 1, "metadata already fetched the page")
        let md = text.markdown
        #expect(text.kind == .article)
        #expect(md.hasPrefix("Gradient descent finds"))
        #expect(md.contains("[our notes](https://example.com/notes?a=1), **carefully** written."))
        #expect(md.contains("\n## One\n"))
        #expect(md.contains("The loss is $L = x^2$ here."))
        #expect(md.contains("- First\n  - Nested\n- Second"))
        #expect(md.contains("```python\ndef f(x):\n    return x  # <ok>\n```"))
        #expect(md.contains("> Quoted words."))
        #expect(md.contains(#"Rendered: $y = \frac{1}{2}$."#))
        #expect(md.contains(#"| A \| B | 1.5 |"#))
        for junk in ["About us", "min read", "Hidden text", "Tweet this", "Related posts", "long comment", "All rights", "y=21", "Another post"] { #expect(!md.contains(junk), "\(junk)") }
    }

    @Test func oldTableLayout() throws {
        let html = "<html><head><title>Great Essay</title></head><body><table><tr><td><font>July 2023<br><br>\(Self.paragraph)<br><br>\(Self.paragraph) Again, but \"different\" this time around.</font></td><td><a href=/>Home</a></td></tr></table></body></html>"
        let page = try ArticlePage.read(Data(html.utf8), url: URL(string: "http://example.com/essay.html")!)
        #expect(page.markdown.components(separatedBy: "\n\n").count == 3)
        #expect(page.metadata.title == "Great Essay")
        #expect(page.metadata.publishedAt == PageDate.parse("2023-07-01"))
    }

    @Test(arguments: [
        ("Rotary Embeddings | Example Blog", "Rotary Embeddings | Example Blog", "Example", "Rotary Embeddings", "Example"),
        ("The Tool: Science by Machine", "Example AI", "", "The Tool: Science by Machine", "example.com"),
        ("Attention (machine learning) - Wikipedia", "Attention (machine learning) - Wikipedia", "", "Attention (machine learning)", "Wikipedia"),
        ("My Post", "My Post", "", "My Post", "example.com"),
    ]) func titles(_ page: String, _ og: String, _ site: String, _ title: String, _ name: String) throws {
        let html = "<html><head><title>\(page)</title><meta property='og:title' content='\(og)'><meta property='og:site_name' content='\(site)'></head><body><h1>\(title)</h1><p>\(Self.paragraph)</p></body></html>"
        let facts = try ArticlePage.read(Data(html.utf8), url: URL(string: "https://www.example.com/x")!).metadata
        #expect(facts.title == title && facts.siteName == name)
    }

    @Test func streamedReactPage() throws {
        let html = "<body><div id='B:0'></div><div hidden id='S:0'><article><p>\(Self.paragraph)</p></article></div><div hidden><p>\(Self.paragraph) Secret.</p></div></body>"
        let text = try ArticlePage.read(Data(html.utf8), url: URL(string: "https://example.com")!).markdown
        #expect(text == Self.paragraph)
    }

    @Test func emptyShellIsUnreadable() async {
        let (reader, _) = reader(["https://app.example.com/": .html("<html><body><div id=root></div><noscript>Please enable JavaScript to continue.</noscript></body></html>")])
        let failure = await #expect(throws: AppFailure.self) { try await reader.text(for: Link("https://app.example.com/p")!) }
        #expect(failure?.kind == .unreadable)
    }

    @Test func otherCharsets() throws {
        let body = "<html><head><title>Caf\u{E9}</title></head><body><p>\(Self.paragraph) D\u{E9}j\u{E0} vu.</p></body></html>"
        let page = try ArticlePage.read(body.data(using: .windowsCP1252)!, url: URL(string: "https://example.com")!, charset: "windows-1252")
        #expect(page.metadata.title == "Café" && page.markdown.contains("Déjà vu"))
        let undeclared = try ArticlePage.read(body.data(using: .windowsCP1252)!, url: URL(string: "https://example.com")!)
        #expect(undeclared.markdown.contains("Déjà vu"))
    }

    @Test func brokenHTMLKeepsItsText() throws {
        for html in ["<body><p>\(Self.paragraph)<svg><path d='", "<body><p title=\"x>\(Self.paragraph)", "<p>\(Self.paragraph) 1 < 2 <!-- open", "<style>p{}", "", "<"] {
            _ = try? ArticlePage.read(Data(html.utf8), url: URL(string: "https://example.com")!)
        }
        let open = try ArticlePage.read(Data("<body><canvas><p>\(Self.paragraph) 1 < 2 always.</p>".utf8), url: URL(string: "https://example.com")!)
        #expect(open.markdown.contains("1 < 2 always"))
    }

    @Test func mathMLWithoutSource() throws {
        let html = "<body><p>\(Self.paragraph) So <math><mfrac><mi>α</mi><msup><mi>x</mi><mn>2</mn></msup></mfrac><mo>≤</mo><msqrt><mn>3</mn></msqrt></math> holds.</p></body>"
        #expect(try ArticlePage.read(Data(html.utf8), url: URL(string: "https://example.com")!).markdown.contains(#"$\frac{\alpha }{x^{2}}\leq \sqrt{3}$"#))
    }

    @Test(arguments: [("August 27, 2015", "2015-08-27"), ("27 Aug 2015", "2015-08-27"), ("2021/09/02", "2021-09-02"), ("2025-09-29T00:00:00+00:00", "2025-09-29"), ("Sept. 2, 2021", "2021-09-02")])
    func dates(_ text: String, _ day: String) { #expect(PageDate.parse(text) == PageDate.parse(day)) }

    @Test func datesThatAreNotDates() {
        #expect(PageDate.parse("yesterday") == nil && PageDate.parse("Version 3, 2099") == nil && PageDate.parse("9999-01-01") == nil)
        #expect(PageDate.inPath(URL(string: "https://a.b/2025/Jun/27/x")!)?.date == PageDate.parse("2025-06-27"))
        #expect(PageDate.inPath(URL(string: "https://a.b/p/2048/12345")!) == nil)
    }

    @Test(arguments: [(404, FailureKind.notFound), (410, .notFound), (401, .notFound), (403, .unreadable), (429, .temporary), (500, .temporary), (503, .temporary)])
    func statuses(_ status: Int, _ kind: FailureKind) async {
        let (reader, _) = reader(["https://example.com/": .init(status: status, headers: ["Retry-After": "7"])])
        let failure = await #expect(throws: AppFailure.self) { try await reader.text(for: Link("https://example.com/a")!) }
        #expect(failure?.kind == kind)
        #expect(failure?.retryAfter == (kind == .temporary ? 7 : nil))
        #expect(failure?.message.contains("example.com") == true)
    }

    @Test(arguments: [(URLError.Code.notConnectedToInternet, FailureKind.offline), (.timedOut, .temporary), (.cannotFindHost, .notFound), (.serverCertificateUntrusted, .other)])
    func networkErrors(_ code: URLError.Code, _ kind: FailureKind) async {
        let (reader, _) = reader(["https://example.com/": .init(error: code)])
        let failure = await #expect(throws: AppFailure.self) { try await reader.metadata(for: Link("https://example.com/a")!) }
        #expect(failure?.kind == kind)
    }

    @Test func cancellationStaysCancellation() async {
        let (reader, _) = reader(["https://example.com/": .init(error: .cancelled)])
        await #expect(throws: CancellationError.self) { try await reader.text(for: Link("https://example.com/a")!) }
    }

    @Test func retryAfterDates() {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = .gmt; format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let wait = Failures.retryAfter(format.string(from: Date(timeIntervalSinceNow: 120)))
        #expect((wait ?? 0) > 100 && (wait ?? 0) <= 120)
        #expect(Failures.retryAfter("soon") == nil)
    }

    @Test func httpGoesToHTTPS() async throws {
        let (reader, id) = reader(["https://example.com/post": .html(Self.post)])
        _ = try await reader.text(for: .web(URL(string: "http://example.com/post")!))
        #expect(Stub.log(id).map(\.url) == ["https://example.com/post"])
        await #expect(throws: AppFailure.self) { try await reader.text(for: .web(URL(string: "file:///etc/hosts")!)) }
        await #expect(throws: AppFailure.self) { try await reader.image(at: URL(string: "file:///etc/hosts")!) }
    }

    @Test func shortLinks() async throws {
        let (reader, id) = reader([
            "https://t.co/abc": .redirect("https://bit.ly/xyz"), "https://bit.ly/xyz": .redirect("https://arxiv.org/abs/2305.14314"),
            "https://lnkd.in/page": .html(#"<a data-tracking-control-name="external_url_click" href="https://example.com/a?b=1&amp;c=2">Go</a>"#),
        ])
        #expect(try await reader.resolve(URL(string: "https://t.co/abc")!).absoluteString == "https://arxiv.org/abs/2305.14314")
        #expect(!Stub.log(id).contains { $0.url.contains("arxiv.org") }, "the target itself is not contacted")
        #expect(try await reader.resolve(URL(string: "https://lnkd.in/page")!).absoluteString == "https://example.com/a?b=1&c=2")
        let plain = URL(string: "https://example.com/x")!
        #expect(try await reader.resolve(plain) == plain)
        let failure = await #expect(throws: AppFailure.self) { try await reader.resolve(URL(string: "https://t.co/dead")!) }
        #expect(failure?.kind == .notFound)
    }

    @Test func images() async throws {
        let (reader, _) = reader(["https://img.example.com/a": .init(headers: ["Content-Type": "image/png"], body: Data([1, 2, 3])), "https://img.example.com/b": .html("<p>no</p>")])
        #expect(try await reader.image(at: URL(string: "https://img.example.com/a")!).count == 3)
        await #expect(throws: AppFailure.self) { try await reader.image(at: URL(string: "https://img.example.com/b")!) }
    }
}
