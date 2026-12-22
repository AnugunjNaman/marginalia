import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

let paper = "https://arxiv.org/abs/1706.03762", paperID = "arxiv-1706.03762"

@Suite(.timeLimit(.minutes(2))) struct LinkFlow {
    @Test func paperEndToEnd() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "My work" }
        let result = try await rig.engine.add(.link("Great paper \(paper)."))
        #expect(result == [AddResult(id: paperID, category: .arxiv, existed: false)])
        await eventually { rig.isFinished(paperID) }
        let item = try #require(rig.store.item(paperID))
        #expect(Set(item.stages.keys) == [.metadata, .text, .pdf, .summary, .relevance])
        #expect(item.stages.values.allSatisfy { $0.status == .done })
        #expect(item.title == "Paper 1706.03762")
        #expect(item.attachments.map(\.fileName) == ["Paper 1706.03762.pdf"])
        #expect(item.sourceKind == .article && item.wordCount == 5)
        #expect(rig.store.ai(paperID).summary?.tldr == "Summary of Paper 1706.03762")
        #expect(rig.store.ai(paperID).relevance?.briefHash == Coding.hash("My work"))
        let history = rig.store.state.withLock { $0.history[paperID] ?? [] }
        #expect(history.contains { $0[.metadata] == .done && $0[.text] == .pending && $0[.summary] == .pending })
        #expect(history.contains { $0[.text] == .done && $0[.summary] == .running })
        #expect(rig.sources.count("resolve") == 0)
    }

    @Test func returnsBeforeAnythingIsFetched() async throws {
        let gate = Gate()
        let rig = Rig(sources: FakeSources { $0.metadata = { _ in await gate.wait(); return SourceMetadata(title: "Late") } })
        try await rig.add(paper)
        #expect(rig.store.item(paperID)?.title == "arXiv 1706.03762")
        gate.open()
        await eventually { rig.store.item(paperID)?.title == "Late" }
    }

    @Test func blogTakesTitleFromThePage() async throws {
        let rig = Rig(sources: FakeSources {
            $0.metadata = { _ in throw AppFailure(.unreadable, "no") }
            $0.text = { _ in SourceText(markdown: "Body", kind: .article, metadata: SourceMetadata(title: "Real title", authors: ["Lilian"], siteName: "Lil'Log")) }
        })
        let id = try await rig.add("https://lilianweng.github.io/posts/agent/")
        await eventually { rig.isFinished(id) }
        let item = try #require(rig.store.item(id))
        #expect(item.title == "Real title" && item.authors == ["Lilian"] && item.siteName == "Lil'Log")
        #expect(item.stages[.metadata]?.status == .done && item.stages[.pdf] == nil)
        #expect(item.stages[.relevance]?.status == .skipped)
    }

    @Test func directPDFIsDownloadedOnce() async throws {
        let rig = Rig(sources: FakeSources { $0.text = { _ in SourceText(markdown: "Body", kind: .pdfText, pdf: try makeFile("x", "pdf")) } })
        let id = try await rig.add("https://example.com/files/paper.pdf")
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item(id)?.attachments.count == 1 && rig.sources.count("pdf") == 0)
        #expect(rig.store.item(id)?.stages[.pdf]?.status == .done)
    }

    @Test func failedPDFDoesNotBlockSummary() async throws {
        let rig = Rig(sources: FakeSources { $0.pdf = { _ in throw AppFailure(.notFound, "No PDF") } })
        try await rig.add(paper)
        await eventually { rig.store.status(paperID)[.summary] == .done && rig.store.status(paperID)[.pdf] == .failed }
    }

    @Test func slowPDFDoesNotBlockSummary() async throws {
        let gate = Gate()
        let rig = Rig(sources: FakeSources { $0.pdf = { _ in await gate.wait(); return try makeFile("x", "pdf") } })
        try await rig.add(paper)
        await eventually { rig.store.status(paperID)[.summary] == .done }
        #expect(rig.store.status(paperID)[.pdf] == .running)
        gate.open()
        await eventually { rig.isFinished(paperID) }
    }

    @Test func unreadableTextFallsBackToAbstract() async throws {
        let isBroken = Mutex(true)
        let rig = Rig(sources: FakeSources { $0.text = { _ in
            if isBroken.withLock({ $0 }) { throw AppFailure(.unreadable, "no") }
            return SourceText(markdown: "Full text", kind: .arxivHTML)
        } })
        try await rig.add(paper)
        await eventually { rig.store.status(paperID)[.summary] == .done }
        #expect(rig.ai.heard.withLock { $0.contains("Abstract of 1706.03762.") })
        isBroken.withLock { $0 = false }
        try await rig.engine.retry(paperID)
        await eventually { rig.isFinished(paperID) && rig.ai.count("summarize") == 2 }
        #expect(rig.ai.heard.withLock { $0.contains("Full text") })
    }

    @Test func tweetFilesItsLinksAndPhotos() async throws {
        let links = ["https://arxiv.org/abs/2106.09685", "https://x.com/a/status/9", "https://youtu.be/abc", "https://apps.apple.com/app/1", "https://www.amazon.co.uk/dp/1",
                     "https://github.com/someone", "https://t.co/xyz", "https://example.com/a", "https://example.com/b", "https://example.com/c", "https://example.com/d"]
        let posts = [TweetInfo.Post(id: "20", text: "one", mediaURLs: (0..<10).map { URL(string: "https://pbs.twimg.com/media/\($0).jpg")! } + [URL(string: "https://video.twimg.com/v.mp4")!]),
                     TweetInfo.Post(id: "21", text: "two", mediaURLs: (10..<15).map { URL(string: "https://pbs.twimg.com/media/\($0).jpg")! })]
        let rig = Rig(sources: FakeSources {
            $0.resolve = { _ in URL(string: "https://example.com/short")! }
            $0.image = { if $0.path.hasSuffix("/3.jpg") { throw AppFailure(.notFound, "x") }; return Data([0x89, 0x50, 0x4E, 0x47]) }
            $0.metadata = { link in
                if case .tweet = link { SourceMetadata(title: "A tweet", tweet: TweetInfo(authorName: "J", handle: "jack", posts: posts, links: links.map { URL(string: $0)! })) }
                else { SourceMetadata(title: "Linked \(link.itemID)") }
            }
        })
        let id = try await rig.add("https://x.com/jack/status/20")
        await eventually { rig.store.ids.count == 6 && rig.store.ids.allSatisfy(rig.isFinished) && rig.store.item(id)?.attachments.count == 11 }
        let tweet = try #require(rig.store.item(id))
        let children = rig.store.ids.subtracting([id])
        #expect(Set(tweet.linkedItemIDs) == children && tweet.linkedItemIDs.first == "arxiv-2106.09685")
        #expect(children.allSatisfy { rig.store.item($0)?.linkedItemIDs == [id] })
        #expect(tweet.tweet?.posts.map(\.imageFiles.count) == [9, 2])
        #expect(rig.sources.count("image") == 12)
        try await rig.engine.delete("arxiv-2106.09685")
        try await rig.engine.redo(id, from: .metadata)
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item("arxiv-2106.09685") == nil)
        #expect(rig.store.item(id)?.tweet?.posts.map(\.imageFiles.count) == [9, 2])
    }

    @Test func shortenersAreFollowedForFourSeconds() async throws {
        let gate = Gate()
        let rig = Rig(sources: FakeSources { $0.resolve = { url in
            if url.path == "/slow" { await gate.wait() }
            return URL(string: paper)!
        } })
        #expect(try await rig.add("https://t.co/abc") == paperID)
        await eventually { rig.isFinished(paperID) && rig.time.sleeping == 0 }
        async let slow = rig.add("https://bit.ly/slow")
        await eventually { gate.waiting == 1 }
        await rig.pass(4.1, timers: 1)
        #expect(try await slow.hasPrefix("blog-bit-ly"))
        gate.open()
    }

    @Test func severalLinksAtOnce() async throws {
        let rig = Rig()
        let results = try await rig.engine.add(.link("\(paper)\n\n1706.03762\nhttps://x.com/a/status/5\nexample.com/post\n"))
        #expect(results.map(\.id).prefix(2) == [paperID, "tweet-5"] && results.count == 3)
        #expect(Coordinator.links(in: "Release notes\nv2.0\nhttps://example.com/a").count == 1)
        await #expect(throws: AppFailure.self) { try await rig.engine.add(.link("nothing here")) }
    }

    @Test func duplicateAddsAtTheSameTime() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.createDelay = .milliseconds(20) }
        let results = await concurrently(0..<30) { i in try! await rig.engine.add(.link(i % 2 == 0 ? paper : "arxiv.org/pdf/1706.03762v7"))[0] }
        #expect(results.filter { !$0.existed }.count == 1)
        await eventually { rig.isFinished(paperID) }
        await quiet()
        #expect(rig.ai.count("summarize") == 1 && rig.sources.count("metadata") == 1 && rig.sources.count("pdf") == 1)
    }

    @Test func addingAgainResumesAFailedItem() async throws {
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, _ in throw AppFailure(.refused, "No") } })
        try await rig.add(paper)
        await eventually { rig.store.status(paperID)[.summary] == .failed }
        rig.ai.set { $0.summarize = { _, _, _ in Summary(tldr: "ok") } }
        #expect(try await rig.engine.add(.link(paper))[0].existed)
        await eventually { rig.isFinished(paperID) }
        #expect(rig.sources.count("metadata") == 1)
    }

    @Test func userEditsSurvive() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, _ in await gate.wait(); return Summary(tldr: "x", tags: ["ai"]) } })
        try await rig.add(paper)
        await eventually { gate.waiting == 1 }
        try await rig.engine.rename(paperID, to: "My name")
        try await rig.engine.setTags(paperID, ["mine", " mine "])
        try await rig.engine.saveNotes(paperID, "note")
        gate.open()
        await eventually { rig.isFinished(paperID) }
        let detail = try #require(try await rig.engine.detail(paperID))
        #expect(detail.title == "My name" && detail.tags == ["mine"] && detail.notes == "note" && detail.ai.summary?.tldr == "x")
    }

    @Test func redoResetsLaterSteps() async throws {
        let rig = Rig()
        try await rig.add(paper)
        await eventually { rig.isFinished(paperID) }
        try await rig.engine.redo(paperID, from: .summary)
        await eventually { rig.ai.count("summarize") == 2 && rig.isFinished(paperID) }
        #expect(rig.sources.count("text") == 1)
        try await rig.engine.redo(paperID, from: .metadata)
        await eventually { rig.sources.count("metadata") == 2 && rig.ai.count("summarize") == 3 && rig.isFinished(paperID) }
        #expect(rig.store.item(paperID)?.attachments.count == 1)
        await #expect(throws: AppFailure.self) { try await rig.engine.redo(paperID, from: .draft) }
    }

    @Test func partialsArriveBeforeTheResultAndNeverAfter() async throws {
        let late = Mutex<(@Sendable (Summary) -> Void)?>(nil)
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, partial in
            late.withLock { $0 = partial }
            for i in 1...5 { partial?(Summary(tldr: "\(i)")); try await Task.sleep(for: .milliseconds(15)) }
            return Summary(tldr: "final")
        } })
        let first = rig.engine.changes(), second = rig.engine.changes()
        let seen = Mutex<[LibraryChange]>([])
        let listener = Task { for await change in first { seen.withLock { $0.append(change) } } }
        let other = Task { var n = 0; for await change in second { if case .partialSummary = change { n += 1; if n == 5 { return true } } }; return false }
        try await rig.add(paper)
        await eventually { rig.isFinished(paperID) }
        late.withLock { $0?(Summary(tldr: "too late")) }
        await quiet(250)
        listener.cancel()
        #expect(await other.value)
        let changes = seen.withLock { $0 }
        #expect(changes.filter { if case .partialSummary = $0 { true } else { false } }.count == 5)
        #expect(changes.last == .items([paperID]))
    }

    @Test func burstsAreCoalesced() async {
        let hub = ChangeHub(), stream = hub.stream()
        let seen = Mutex<[Set<ItemID>]>([])
        let listener = Task { for await case .items(let ids) in stream { seen.withLock { $0.append(ids) } } }
        let start = ContinuousClock.now
        for i in 0..<100 { hub.items(["\(i)"]); try? await Task.sleep(for: .milliseconds(2)) }
        await eventually { seen.withLock { $0.reduce(0) { $0 + $1.count } } == 100 }
        listener.cancel()
        let sent = seen.withLock { $0 }, tenths = (ContinuousClock.now - start) / .milliseconds(100)
        // 1 immediate flush + at most 1 per 100ms.
        #expect(Double(sent.count) <= tenths + 2 && sent.reduce(into: Set()) { $0.formUnion($1) }.count == 100)
    }

    @Test func lateMetadataDoesNotReplaceThePagesOwn() async throws {
        let calls = Mutex(0)
        let rig = Rig(sources: FakeSources {
            $0.metadata = { _ in
                if calls.withLock({ $0 += 1; return $0 }) == 1 { throw AppFailure(.temporary, "Busy") }
                return SourceMetadata(title: "Site | Page", siteName: "Site")
            }
            $0.text = { _ in SourceText(markdown: "Body", kind: .article, metadata: SourceMetadata(title: "Its own title")) }
        })
        let id = try await rig.add("https://example.com/page")
        await eventually { rig.store.status(id)[.summary] == .done }
        await eventually { await rig.parked == 1 }
        await rig.pass(10, timers: 1)
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item(id)?.title == "Its own title" && rig.store.item(id)?.siteName == "Site")
    }

    @Test func placeholderNeverReplacesATitle() async throws {
        let rig = Rig(sources: FakeSources {
            $0.metadata = { _ in SourceMetadata(title: "Good title") }
            $0.text = { SourceText(markdown: "Body", kind: .article, metadata: SourceMetadata(title: $0.placeholderTitle)) }
        })
        let id = try await rig.add("https://example.com/some-page")
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item(id)?.title == "Good title")
    }

    @Test func recognisesPhotos() {
        for (url, isPhoto) in [("https://pbs.twimg.com/media/A?format=jpg&name=orig", true), ("https://pbs.twimg.com/media/A.jpg:large", true),
                               ("https://video.twimg.com/ext/v.mp4", false), ("https://video.twimg.com/v", false)] {
            #expect(TweetLinks.isPhoto(URL(string: url)!) == isPhoto)
        }
    }

    @Test func fileNames() {
        #expect(FileName.make("What: a/b \"c\"?\n", "pdf") == "What a b c.pdf")
        #expect(FileName.make("...", "pdf") == "Paper.pdf")
        #expect(FileName.make(String(repeating: "é", count: 400), "pdf").utf8.count < 200)
    }
}
