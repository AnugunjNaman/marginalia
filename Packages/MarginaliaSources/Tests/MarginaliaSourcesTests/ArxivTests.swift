import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaSources

@Suite struct ArxivTests {
    static let empty = Data(#"<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom"><title>arXiv Query</title></feed>"#.utf8)

    @Test func metadata() async throws {
        let (reader, id) = reader(["https://export.arxiv.org/api/query": .init(body: try fixture("arxiv.xml"))])
        let paper = try await reader.metadata(for: Link("https://arxiv.org/abs/1706.03762")!)
        #expect(paper.title == "Attention Is All You Need")
        #expect(paper.authors.count == 8 && paper.authors.first == "Ashish Vaswani")
        #expect(paper.arxiv?.id == "1706.03762" && paper.arxiv?.version == 7 && paper.arxiv?.primaryCategory == "cs.CL")
        #expect(paper.arxiv?.comment == "15 pages, 5 figures")
        #expect(paper.publishedAt == ISO8601DateFormatter().date(from: "2017-06-12T17:57:34Z"))
        #expect(paper.abstract?.contains("\n") == false && paper.abstract?.hasPrefix("The dominant sequence") == true)
        let old = try await reader.metadata(for: Link("hep-th/9711200")!)
        #expect(old.arxiv?.id == "hep-th/9711200" && old.authors == ["Juan M. Maldacena"])
        #expect(Stub.log(id).allSatisfy { $0.agent == "Marginalia/1.0" })
    }

    @Test func unknownPaper() async {
        let (reader, _) = reader(["https://export.arxiv.org/api/query": .init(body: Self.empty)])
        let failure = await #expect(throws: AppFailure.self) { try await reader.metadata(for: Link("2501.99999")!) }
        #expect(failure?.kind == .notFound)
    }

    @Test func references() async throws {
        let (reader, id) = reader(["https://export.arxiv.org/api/query": .init(body: try fixture("arxiv.xml"))])
        let found = try await reader.arxivEntries(ids: ["hep-th/9711200", "2501.99999", "not an id", "1706.03762"])
        #expect(found.map(\.id) == [Link("hep-th/9711200")!.itemID, Link("1706.03762")!.itemID])
        #expect(found.map(\.year) == [1997, 2017])
        #expect(Stub.log(id).count == 1 && Stub.log(id)[0].url.removingPercentEncoding?.contains("not an id") == false)
    }

    @Test func searchQueries() {
        #expect(ArxivClient.searchQueries("rotary embeddings for long-context").first == "all:rotary AND all:embeddings AND all:\"long context\"")
        #expect(ArxivClient.searchQueries("\"state space\" models").first == "all:\"state space\" AND all:models")
        #expect(ArxivClient.searchQueries("ti:attention AND cat:cs.CL") == ["ti:attention AND cat:cs.CL"])
        #expect(ArxivClient.searchQueries("  ").isEmpty)
    }

    @Test func requestsAreSpacedAndSingle() async throws {
        let (session, id) = Stub.session(["https://export.arxiv.org/api/query": .init(body: try fixture("arxiv.xml"))])
        let gate = ArxivGate(gap: .milliseconds(200))
        let readers = [SourceReader(session: session, gate: gate, useWebView: false), SourceReader(session: session, gate: gate, useWebView: false)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<4 { group.addTask { _ = try await readers[n % 2].searchArxiv("attention", limit: 2) } }
            try await group.waitForAll()
        }
        let times = Stub.log(id).map(\.at).sorted()
        #expect(times.count == 4)
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= .milliseconds(200)) }
    }

    @Test func waitingCanBeCancelled() async throws {
        let gate = ArxivGate(gap: .seconds(60))
        try await gate.run {}
        let first = Task { try await gate.run {} }, second = Task { try await gate.run {} }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel(); first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
    }

    @Test func latexMLPage() throws {
        let text = try #require(try PaperPage.read(try fixture("paper.html"), kind: .arxivHTML))
        let md = text.markdown
        #expect(md.hasPrefix("## Abstract\n\nWater levels are usually forecast"))
        #expect(md.contains("\n## 3 Model Architecture\n"))
        #expect(md.contains("#### 3.2.1 Scaled Dot-Product Attention"))
        #expect(md.contains(#"$$\mathrm{Attention}(Q,K,V)=\mathrm{softmax}(\frac{QK^{T}}{\sqrt{d_{k}}})V$$ (1)"#))
        #expect(md.contains("Figure 1: The river network - model architecture."))
        #expect(md.contains(#"| Self-Attention | $O(n^{2}\cdot d)$ | $O(1)$ | $O(1)$ |"#))
        #expect(md.contains("| Model | BLEU |  | Training Cost (FLOPs) |  |"))
        #expect(md.contains("| Ours (big) | 28.4 | 41.8 |"))
        #expect(md.contains("so learning stalls[^1]. Dividing by"))
        #expect(md.contains("[^1]: A short calculation shows why"))
        for junk in ["Report an Issue", "ada@example", "Equal contribution", "build logs", "ltx_", "<math", "footnote:", "journalistic", "Layer normalization"] { #expect(!md.contains(junk), "\(junk)") }
        // Visual MathML duplicate must not leak alongside LaTeX.
        #expect(!md.contains("softmax⁡") && !md.contains("𝐳"))
        #expect(text.bibliography.count == 3)
        #expect(text.bibliography.first == "[1] Jimmy Lei Ba, Jamie Ryan Kiros, and Geoffrey E Hinton. Layer normalization. arXiv preprint arXiv:1607.06450, 2016.")
    }

    @Test func equationGroupsListingsAndTheorems() throws {
        let filler = String(repeating: "Plain words fill the paper so that it counts as complete. ", count: 40)
        let html = """
        <article class="ltx_document"><section class="ltx_section"><h2 class="ltx_title ltx_title_section"><span class="ltx_tag">1 </span>Setup</h2>
        <div class="ltx_para"><p class="ltx_p">\(filler)It costs $5.</p></div>
        <table class="ltx_equationgroup ltx_eqn_table"><tbody>
        <tr class="ltx_equation ltx_eqn_row"><td class="ltx_eqn_cell"><math alttext="\\displaystyle a" display="inline"><mi>a</mi></math></td><td class="ltx_eqn_cell"><math alttext="\\displaystyle=b%&#10;+c"><mi>b</mi></math></td><td class="ltx_eqn_eqno"><span class="ltx_tag ltx_tag_equation">(2)</span></td></tr>
        <tr class="ltx_equation ltx_eqn_row"><td class="ltx_eqn_cell"></td><td class="ltx_eqn_cell"><math alttext="\\displaystyle=d"><mi>d</mi></math></td></tr></tbody></table>
        <div class="ltx_theorem"><h6 class="ltx_title ltx_title_theorem"><span class="ltx_tag">Theorem 1</span>.</h6><div class="ltx_para"><p class="ltx_p">Every group is a set.</p></div></div>
        <div class="ltx_listing ltx_lstlisting"><div class="ltx_listing_data"><a href="data:x">⬇</a></div><div class="ltx_listingline"><span class="ltx_tag ltx_tag_listingline">1</span>def f(x):</div><div class="ltx_listingline">    return x</div></div>
        <ul class="ltx_itemize"><li class="ltx_item"><span class="ltx_tag ltx_tag_item">•</span><div class="ltx_para"><p class="ltx_p">First <span class="ltx_text ltx_font_bold">point</span></p></div></li></ul>
        <span class="ltx_ERROR undefined">\\badmacro</span></section></article>
        """
        let md = try #require(try PaperPage.read(Data(html.utf8), kind: .ar5iv)).markdown
        #expect(md.contains(#"$$\begin{aligned} a & =b+c \\ =d \end{aligned}$$ (2)"#))
        #expect(md.contains("**Theorem 1.** Every group is a set."))
        #expect(md.contains("```\ndef f(x):\n    return x\n```"))
        #expect(md.contains("- First **point**"))
        #expect(md.contains(#"It costs \$5."#))
        #expect(!md.contains("badmacro") && !md.contains("⬇"))
    }

    @Test func fallsBackToAbstract() async throws {
        let (reader, id) = reader([
            "https://ar5iv.labs.arxiv.org/html/1706.03762": .redirect("https://arxiv.org/abs/1706.03762"),
            "https://arxiv.org/abs/1706.03762": .html("<article class=\"ltx_document\">abstract page</article>"),
            "https://export.arxiv.org/api/query": .init(body: try fixture("arxiv.xml")),
        ])
        let text = try await reader.text(for: Link("1706.03762")!)
        #expect(text.kind == .abstractOnly)
        #expect(text.markdown.hasPrefix("## Abstract\n\nThe dominant"))
        #expect(Stub.log(id).map(\.url).prefix(2) == ["https://arxiv.org/html/1706.03762", "https://ar5iv.labs.arxiv.org/html/1706.03762"])
    }

    @Test func busyServerIsNotAnAbstract() async throws {
        let (reader, _) = reader(["https://arxiv.org/html/": .init(status: 503, headers: ["Retry-After": "30"]), "https://export.arxiv.org/api/query": .init(body: try fixture("arxiv.xml"))])
        let failure = await #expect(throws: AppFailure.self) { try await reader.text(for: Link("1706.03762")!) }
        #expect(failure?.kind == .temporary && failure?.retryAfter == 30)
    }

    @Test func plainTeXNames() {
        #expect(TeXText.plain(#"Schr\"odinger and Poincar\'e, {\L}ukasz, \v{S}koda, na\"{\i}ve"#) == "Schrödinger and Poincaré, Łukasz, Škoda, naïve")
        #expect(TeXText.plain(#"A \emph{fast} model for $\alpha\'$ -- ``quoted''"#) == #"A fast model for $\alpha\'$ – “quoted”"#)
    }
}
