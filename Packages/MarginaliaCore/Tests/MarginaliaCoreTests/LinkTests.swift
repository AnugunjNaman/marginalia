import Foundation
import Testing
@testable import MarginaliaCore

@Suite struct LinkTests {
    @Test(arguments: [
        "https://arxiv.org/abs/1706.03762", "arxiv.org/pdf/1706.03762v7", "https://arxiv.org/pdf/1706.03762.pdf",
        "http://export.arxiv.org/abs/1706.03762", "arXiv:1706.03762", "1706.03762", "https://ar5iv.labs.arxiv.org/html/1706.03762",
        "https://www.alphaxiv.org/abs/1706.03762", "https://huggingface.co/papers/1706.03762",
        "https://doi.org/10.48550/arXiv.1706.03762", "https://arxiv.org/html/1706.03762v7#S3", " https://arxiv.org/abs/1706.03762?context=cs \n",
    ]) func arxiv(_ text: String) {
        #expect(Link(text)?.itemID == "arxiv-1706.03762")
        #expect(Link(text)?.category == .arxiv)
    }

    @Test func arxivDetails() {
        #expect(Link("https://arxiv.org/pdf/1706.03762v7") == .arxiv(id: "1706.03762", version: 7))
        #expect(Link("https://arxiv.org/abs/hep-th/9711200") == .arxiv(id: "hep-th/9711200", version: nil))
        #expect(Link("math.GT/0309136")?.itemID == "arxiv-math.GT-0309136")
        #expect(Link("https://arxiv.org/abs/hep-th/9711200v3")?.itemID == "arxiv-hep-th-9711200")
        #expect(Link("https://arxiv.org/list/cs.LG/recent")?.category == .blogs)
    }

    @Test(arguments: [
        "https://x.com/jack/status/20", "https://twitter.com/jack/status/20?s=46&t=abc", "https://fxtwitter.com/jack/status/20",
        "https://mobile.twitter.com/jack/statuses/20", "https://x.com/i/web/status/20", "https://x.com/i/status/20",
        "https://x.com/jack/status/20/photo/1", "https://vxtwitter.com/jack/status/20", "https://api.fxtwitter.com/jack/status/20",
    ]) func tweets(_ text: String) {
        #expect(Link(text)?.itemID == "tweet-20")
        #expect(Link(text)?.category == .tweets)
    }

    @Test func articles() {
        #expect(Link("https://x.com/jack/article/20")?.itemID == "tweet-20")
        #expect(Link("https://x.com/i/article/20")?.category == .blogs)
    }

    @Test func webIdentity() {
        let a = Link("https://www.example.com/post/?utm_source=x&id=3#top")
        #expect(a?.itemID == Link("http://example.com/post?id=3")?.itemID)
        #expect(a?.itemID != Link("http://example.com/post?id=4")?.itemID)
        #expect(a?.category == .blogs)
        #expect(Link("https://lilianweng.github.io/posts/2023-06-23-agent/")?.placeholderTitle == "2023 06 23 agent")
    }

    @Test func notLinks() {
        #expect(Link("what if we used RoPE here") == nil)
        #expect(Link("hello") == nil)
        #expect(Link("3.14") == nil)
        #expect(Link("mailto:a@b.co") == nil)
        #expect(Link("") == nil)
    }

    @Test func previews() {
        #expect(AddPreview("Great paper https://arxiv.org/abs/1706.03762.").category == .arxiv)
        #expect(AddPreview("Train a small model on speech data").category == .ideas)
        #expect(AddPreview("  ") == .empty)
    }

    @Test func itemRoundTrip() throws {
        var item = Item(id: "arxiv-1", category: .arxiv, title: "T", addedAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2))
        item.stages[.summary] = StageState(.failed, message: "m", failure: .offline, attempts: 2, at: Date(timeIntervalSince1970: 3))
        let data = try Coding.encoder().encode(item)
        #expect(try Coding.decoder().decode(Item.self, from: data) == item)
        #expect(String(decoding: data, as: UTF8.self).contains("\"summary\" : {"))
    }
}
