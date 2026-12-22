import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaSources

/// Live network tests: `MARGINALIA_LIVE=1 swift test --filter LiveTests`.
/// Optional `MARGINALIA_LIVE_OUT=<dir>` dumps rendered Markdown.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MARGINALIA_LIVE"] == "1"))
struct LiveTests {
    static let reader = SourceReader()

    private func read(_ address: String) async throws -> (facts: SourceMetadata, text: SourceText) {
        let link = try #require(Link(address))
        let facts = try await Self.reader.metadata(for: link)
        let text = try await Self.reader.text(for: link)
        if let folder = ProcessInfo.processInfo.environment["MARGINALIA_LIVE_OUT"] {
            let whole = text.markdown + "\n\n=== REFERENCES\n" + text.bibliography.joined(separator: "\n")
            try whole.write(toFile: folder + "/" + link.itemID + ".md", atomically: true, encoding: .utf8)
        }
        return (facts, text)
    }

    @Test func modernPaper() async throws {
        let (facts, text) = try await read("https://arxiv.org/abs/1706.03762")
        #expect(facts.title == "Attention Is All You Need" && facts.authors.count == 8)
        #expect(text.kind == .arxivHTML && text.bibliography.count == 40)
        for part in ["## Abstract", "## 1 Introduction", "### 6.2 Model Variations", "## 7 Conclusion", "| Transformer (big) | 28.4 | 41.8 |"] { #expect(text.markdown.contains(part), "\(part)") }
    }

    @Test func hugePaper() async throws {
        let (facts, text) = try await read("2501.12948")
        #expect(facts.title.hasPrefix("DeepSeek-R1"))
        #expect(text.kind == .arxivHTML && text.wordCount > 25_000 && text.bibliography.count > 80)
        #expect(text.markdown.contains("### 2.1 Group Relative Policy Optimization"))
    }

    @Test func paperWithoutArxivHTML() async throws {
        let (facts, text) = try await read("hep-th/9711200")
        #expect(facts.arxiv?.id == "hep-th/9711200")
        #expect(text.kind == .ar5iv && text.bibliography.count == 65)
        #expect(text.markdown.hasPrefix("## Abstract\n\nWe show that the large $N$ limit"))
        #expect(text.markdown.contains("## 6. Discussion"))
    }

    @Test func missingPaper() async throws {
        let failure = await #expect(throws: AppFailure.self) { try await Self.reader.metadata(for: Link("2501.99999")!) }
        #expect(failure?.kind == .notFound)
        #expect(try await Self.reader.arxivEntries(ids: ["1706.03762", "2501.99999"]).map(\.id) == ["arxiv-1706.03762"])
        #expect(try await Self.reader.searchArxiv("rotary position embedding", limit: 5).count == 5)
    }

    @Test func paperPDF() async throws {
        let file = try await Self.reader.pdf(for: Link("1706.03762")!)
        defer { try? FileManager.default.removeItem(at: file) }
        let text = try await Self.reader.text(ofFile: file)
        #expect(text.metadata?.title == "Attention Is All You Need" && text.bibliography.count == 40)
        #expect(text.markdown.contains("## Abstract") && text.markdown.contains("## 7 Conclusion"))
    }

    struct Post: Sendable, CustomTestStringConvertible {
        var url: String, kind = SourceKind.article, title: String, author: String? = nil, words: Int, parts: [String]
        var testDescription: String { url }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [
        Post(url: "https://lilianweng.github.io/posts/2023-06-23-agent/", title: "LLM Powered Autonomous Agents", author: "Lilian Weng", words: 6000,
             parts: ["## Agent System Overview", "$D_h =", "- **Planning**"]),
        Post(url: "https://magazine.sebastianraschka.com/p/the-big-llm-architecture-comparison", title: "The Big LLM Architecture Comparison", author: "Sebastian Raschka, PhD", words: 12_000,
             parts: ["It has been seven years since", "Multi-Head Latent Attention"]),
        Post(url: "https://karpathy.medium.com/software-2-0-a64152b37c35", title: "Software 2.0", author: "Andrej Karpathy", words: 1800, parts: ["neural networks as just"]),
        Post(url: "https://yaofu.notion.site/How-does-GPT-Obtain-its-Ability-Tracing-Emergent-Abilities-of-Language-Models-to-their-Sources-b9a57ac0fcf74f30a1ab9e3e36fa1dc1", kind: .webView,
             title: "How does GPT Obtain its Ability? Tracing Emergent Abilities of Language Models to their Sources", author: "Yao Fu", words: 4000,
             parts: ["## 1. Initial 2020 GPT-3", "- World knowledge", "## 7. Conclusion"]),
        Post(url: "https://www.lesswrong.com/posts/uMQ3cqWDPHhjtiesc/agi-ruin-a-list-of-lethalities", title: "AGI Ruin: A List of Lethalities", author: "Eliezer Yudkowsky", words: 8500,
             parts: ["### Section B"]),
        Post(url: "https://paulgraham.com/greatwork.html", title: "How to Do Great Work", words: 11_000, parts: ["If you collected lists of techniques", "Trevor Blackwell"]),
        Post(url: "https://colah.github.io/posts/2015-08-Understanding-LSTMs/", title: "Understanding LSTM Networks", words: 2000, parts: ["## Recurrent Neural Networks", "$x_t$", "## Acknowledgments"]),
        Post(url: "https://terrytao.wordpress.com/2007/09/05/amplification-arbitrage-and-the-tensor-power-trick/", title: "Amplification, arbitrage, and the tensor power trick", words: 3000, parts: ["Cauchy-Schwarz"]),
        Post(url: "https://distill.pub/2021/gnn-intro/", title: "A Gentle Introduction to Graph Neural Networks", author: "Benjamin Sanchez-Lengeling", words: 9000, parts: ["Graphs are all around us"]),
        Post(url: "https://huggingface.co/blog/rlhf", title: "Illustrating Reinforcement Learning from Human Feedback (RLHF)", author: "Nathan Lambert", words: 3000, parts: ["Reinforcement learning from Human Feedback"]),
        Post(url: "https://proceedings.neurips.cc/paper_files/paper/2012/file/c399862d3b9d6b76c8436e924a68c45b-Paper.pdf", kind: .pdfText,
             title: "ImageNet Classification with Deep Convolutional Neural Networks", words: 4500, parts: ["## Abstract", "### 3.1 ReLU Nonlinearity"]),
    ]) func blog(_ post: Post) async throws {
        let (facts, text) = try await read(post.url)
        #expect(facts.title == post.title && text.kind == post.kind)
        if let author = post.author { #expect(facts.authors.first == author) }
        #expect(text.wordCount > post.words)
        for part in post.parts { #expect(text.markdown.contains(part), "\(part)") }
        for junk in ["Subscribe to", "Sign up", "All rights reserved", "Leave a comment", "<div", "<span"] { #expect(!text.markdown.contains(junk), "\(junk)") }
        #expect((text.pdf != nil) == (post.kind == .pdfText))
        if let pdf = text.pdf { try FileManager.default.removeItem(at: pdf) }
    }

    @Test func firstTweet() async throws {
        let (facts, text) = try await read("https://x.com/jack/status/20")
        #expect(facts.title == "just setting up my twttr" && facts.tweet?.handle == "jack" && facts.tweet?.posts.count == 1)
        #expect(text.markdown.contains("just setting up my twttr"))
    }

    /// Mid-thread link should still resolve the full author thread.
    @Test func thread() async throws {
        let (facts, text) = try await read("https://x.com/Tim_Dettmers/status/1661379389823635458")
        let info = try #require(facts.tweet)
        #expect(facts.title.hasPrefix("QLoRA") && info.posts.count > 30)
        #expect(info.links.first?.absoluteString == "https://arxiv.org/abs/2305.14314")
        #expect(text.wordCount > 1400)
    }

    @Test func longFormPostAndDeadPost() async throws {
        let (facts, text) = try await read("https://x.com/rasbt/status/2010376305720594810")
        #expect(facts.title == "Autoregressive Transformers vs Text Diffusion Models" && text.wordCount > 350)
        let failure = await #expect(throws: AppFailure.self) { try await Self.reader.metadata(for: Link("https://x.com/i/status/2010376535614849435")!) }
        #expect(failure?.kind == .notFound)
    }

    @Test func shortLink() async throws {
        #expect(try await Self.reader.resolve(URL(string: "https://t.co/J3Xy195kDD")!).absoluteString == "https://arxiv.org/abs/2305.14314")
    }
}
