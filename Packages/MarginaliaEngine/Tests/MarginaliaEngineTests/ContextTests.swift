import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

extension Rig {
    @discardableResult func fill(_ numbers: Range<Int>, _ category: MarginaliaCore.Category = .arxiv, folder: String? = nil, name: String = "Item",
                                 terms: (Int) -> [String] = { ["term\($0)"] }) -> [ItemID] {
        numbers.map { number in
            let id = category == .arxiv ? String(format: "arxiv-2200.%05d", number) : "\(category.rawValue)-\(name)-\(number)"
            store.put(Item(id: id, category: category, url: category == .arxiv ? URL(string: "https://arxiv.org/abs/" + id.dropFirst(6)) : nil, title: "\(name) \(number)", authors: ["Ada"],
                           addedAt: time.now.addingTimeInterval(Double(number - 100_000) * 60), stages: [.text: .init(.done), .summary: .init(.done)], linkedFolderID: folder))
            store.put(AIOutput(summary: Summary(tldr: "\(name) gist \(number)", coreIdea: "\(name) idea \(number)", results: [.init(claim: "\(name) gains 12%")], keyTerms: terms(number))), id)
            return id
        }
    }
    func settle() async {
        await engine.resume()
        await engine.coordinator.scheduler.idle()
        await engine.coordinator.scheduler.finished(Coordinator.digestKey)
    }
    var digest: LibraryDigest? { store.state.withLock { $0.digest } }
}

@Suite(.timeLimit(.minutes(2))) struct Context {
    private func card(_ id: String, terms: [String] = [], projects: [String] = [], category: MarginaliaCore.Category = .arxiv) -> LibraryCard {
        LibraryCard(id: id, category: category, title: id, gist: "", keyTerms: terms, projects: projects)
    }

    @Test func ranking() {
        let cards = [card("old"), card("shared", terms: ["Low-Rank adaptation", "x"]), card("project", projects: ["Speech"]), card("hit2"), card("both"), card("new")]
        let order = ContextBuilder.rank(cards, hits: [["both", "hit2"], ["both", "missing"]], terms: ["low rank adaptation"], projects: ["Speech"])
        #expect(order == ["both", "hit2", "project", "shared", "new", "old"])
        let (terms, query) = ContextBuilder.terms(of: cards, in: "Could low rank adaptation help on wet speech?")
        #expect(terms == ["low rank adaptation"] && query == "Low-Rank adaptation")
        #expect(ContextBuilder.terms(of: [], in: "Could adapters help").query == "Could adapters")
    }

    @Test func compactSummary() {
        let summary = Summary(tldr: "t", coreIdea: "Freeze the base.", results: [.init(claim: "It is nice"), .init(claim: "3× less memory")], limitations: ["Small test"])
        #expect(ContextBuilder.compact(summary) == "Core idea: Freeze the base.\nMain results:\n- 3× less memory\nLimitations:\n- Small test")
        #expect(ContextBuilder.compact(Summary()) == nil)
        #expect(ContextBuilder.compact(Summary(coreIdea: String(repeating: "word ", count: 2000)))!.count < 1300)
    }

    @Test func relevanceSeesWhatIsClose() async throws {
        let rig = Rig(), seen = Mutex<ResearchContext?>(nil)
        rig.ai.set { $0.relevance = { _, context in seen.withLock { $0 = context }; return Relevance(level: .some, headline: "h", uses: [.init(text: "u", relatedItemIDs: ["arxiv-2200.00003", "invented"])]) } }
        let library = rig.fill(0..<100)
        let own = rig.fill(200..<203, .research, name: "Mine")
        rig.store.state.withLock {
            $0.brief = "Work"
            for id in own + library.prefix(5) { $0.texts[id] = SourceText(markdown: "words of \(id)", kind: .article) }
            $0.digest = LibraryDigest(text: "The library", itemIDs: library)
            $0.hits = ["arxiv-2200.00003", "arxiv-2200.00001"]
        }
        let id = try await rig.add("https://example.com/new")
        await eventually { rig.isFinished(id) }
        let context = try #require(seen.withLock { $0 })
        #expect(context.brief == "Work" && context.digest == "The library")
        #expect(Set(context.passages.map(\.itemID)) == Set(own))
        #expect(context.cards.count == 60 && context.cardRanking.count == 60 && Set(context.cards.map(\.id)) == Set(context.cardRanking))
        #expect(context.cardRanking.first == "arxiv-2200.00003" || context.cardRanking.first == "arxiv-2200.00001")
        #expect(context.cards.map(\.id) == (library + own).filter(Set(context.cardRanking).contains)) // oldest first
        #expect(context.summaries.count == 5 && context.summaries.contains { $0.text.contains("Item idea 3\nMain results:\n- Item gains 12%") })
        #expect(!context.cards.contains { $0.id == id } && !context.summaries.contains { $0.itemID == id })
        #expect(rig.store.ai(id).relevance?.uses.first?.relatedItemIDs == ["arxiv-2200.00003"])
    }

    @Test func ideasSeeTheWholeLibrary() async throws {
        let rig = Rig(), seen = Mutex<IdeaRequest?>(nil)
        rig.ai.set { $0.draft = { request, _ in
            seen.withLock { $0 = request }
            return IdeaDraft(title: "D", pitch: "", approach: [.init(text: "a", origin: .ai, referenceIDs: ["arxiv-2200.00007", "arxiv-2101.00001", "nope"])])
        } }
        let library = rig.fill(0..<120) { $0 == 7 ? ["wheel slip"] : ["t\($0)"] }
        let own = rig.fill(200..<202, .research, name: "Mine")
        rig.store.state.withLock { for id in [library[0], own[0]] { $0.texts[id] = SourceText(markdown: "words", kind: .article) } }
        let id = try await rig.engine.add(.idea("Predict wheel slip before it happens")).first!.id
        await eventually { rig.isFinished(id) }
        let request = try #require(seen.withLock { $0 })
        #expect(request.context.cards.map(\.id) == library + own && request.context.cardRanking.count == 122)
        #expect(request.context.summaries.count == 25 && request.context.cardRanking.prefix(3).contains("arxiv-2200.00007"))
        #expect(request.context.passages.map(\.itemID) == [own[0], library[0]])
        #expect(Set(request.candidates.map(\.id)) == Set(library + own + ["arxiv-2101.00001"]))
        let references = try #require(rig.store.idea(id)?.drafts.first?.references)
        #expect(references.map(\.id) == ["arxiv-2200.00007", "arxiv-2101.00001"])
        #expect(references[0].authors == ["Ada"] && references[0].url?.absoluteString == "https://arxiv.org/abs/2200.00007")
    }

    @Test func privateItemsAreLeftOutAtEveryLevel() async throws {
        let rig = Rig()
        rig.store.state.withLock {
            $0.brief = "Work"
            $0.folders = [LinkedFolder(id: "p", name: "p", path: "/nowhere/p", neverSend: true), LinkedFolder(id: "o", name: "o", path: "/nowhere/o")]
        }
        let hidden = rig.fill(300..<304, .research, folder: "p", name: "SECRET") { _ in ["SECRET term"] }
        let stranger = rig.fill(310..<312, .research, folder: "unknown", name: "SECRET")
        let open = rig.fill(320..<322, .research, folder: "o", name: "Open")
        let library = rig.fill(0..<12)
        rig.store.state.withLock {
            for id in hidden + stranger + open { $0.texts[id] = SourceText(markdown: "\(id) text", kind: .importedFile); $0.users[id] = UserFields(projects: [id]) }
            $0.hits = hidden + stranger + open
            $0.digest = LibraryDigest(text: "SECRET digest", itemIDs: library + [hidden[0]])
        }
        // Block link completion until the idea is queued so the digest runs once after both.
        let gate = Gate()
        rig.sources.set { $0.metadata = { _ in await gate.wait(); return SourceMetadata(title: "New") } }
        let id = try await rig.add("https://example.com/new")
        let idea = try await rig.engine.add(.idea("A SECRET term nobody should read about")).first!.id
        gate.open()
        await eventually { rig.isFinished(id) && rig.isFinished(idea) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        #expect(Set(try #require(rig.digest).itemIDs) == Set(library + [id, idea]))
        let heard = rig.ai.heard.withLock { $0 }.filter { !$0.contains("nobody should read") }
        #expect(!heard.contains { $0.contains("SECRET") } && heard.contains("Open gist 320") && heard.contains("Item gist 3"))
        #expect(rig.ai.count("relevance") == 1 && rig.ai.count("draft") == 1)
    }

    @Test func foldersMadePrivateWhileTheContextIsBuilt() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.folders = [LinkedFolder(id: "f", name: "f", path: "/nowhere/f")] }
        let ids = rig.fill(0..<3, .research, folder: "f", name: "Later")
        rig.store.state.withLock { for id in ids { $0.texts[id] = SourceText(markdown: "Later text", kind: .importedFile) }; $0.digest = LibraryDigest(text: "Later digest", itemIDs: ids) }
        let coordinator = rig.engine.coordinator
        let subject = ItemDetail(item: Item(id: "blog-x", category: .blogs, title: "Subject")), summary = Summary(tldr: "s")
        let context = await coordinator.contexts.relevance(for: subject, summary: summary, brief: "b")
        #expect(context.passages.count == 3 && context.cards.count == 3 && context.summaries.count == 3 && context.digest == "Later digest")
        rig.store.state.withLock { $0.folders[0].neverSend = true }
        _ = try await coordinator.ai.relevance(subject.item, title: "Subject", summary: summary, context: context)
        _ = try await coordinator.ai.ideaDraft(IdeaRequest(entries: [.init(text: "x")], previous: nil, context: context, candidates: ids.map { Reference(id: $0, title: "Later") }), onPartial: { _ in })
        #expect(!rig.ai.heard.withLock { $0.contains { $0.contains("Later") } })
        // Unreadable index must fail closed.
        rig.store.state.withLock { $0.folders[0].neverSend = false; $0.failing = ["rows"] }
        _ = try await coordinator.ai.relevance(subject.item, title: "Subject", summary: summary, context: context)
        #expect(!rig.ai.heard.withLock { $0.contains { $0.contains("Later") } })
    }

    @Test func briefUsesOnlyTheUsersOwnWork() async throws {
        let rig = Rig()
        let library = rig.fill(0..<3), own = rig.fill(10..<12, .research, name: "Mine")
        rig.store.state.withLock {
            for id in library + own { $0.texts[id] = SourceText(markdown: "text of \(id)", kind: .article) }
            $0.digest = LibraryDigest(text: "The library", itemIDs: library)
        }
        _ = try await rig.engine.rewriteBrief()
        let heard = rig.ai.heard.withLock { $0 }
        #expect(heard.contains("Mine 10") && !heard.contains { $0.contains("arxiv-") || $0.contains("Item") || $0.contains("The library") })
    }

    // Measures thread CPU time to stay stable under host load.
    @Test func fiveThousandItems() {
        let common = (0..<2500).map { "Key-Term \($0) of Field \($0 % 40)" }
        let cards = (0..<5000).map { i in
            LibraryCard(id: "arxiv-\(i)", category: i % 9 == 0 ? .ideas : .arxiv, title: "Title \(i)", gist: "A sentence that says what this one is about, number \(i).",
                        keyTerms: (0..<6).map { common[(i * 7 + $0 * 131) % common.count] }, projects: i % 20 == 0 ? ["Speech"] : [])
        }
        let words = String(repeating: "What if key term 12 of field 12 helps when the ground gets wet and wheels slip? ", count: 25)
        let access = Set(cards.map(\.id)), hits = [cards.prefix(60).map(\.id), cards.suffix(40).map(\.id)]
        var best = Double.infinity
        for _ in 0..<5 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let allowed = cards.filter { access.contains($0.id) }
            let (terms, query) = ContextBuilder.terms(of: allowed, in: words)
            let ranking = ContextBuilder.rank(allowed, hits: hits, terms: terms, projects: ["Speech"])
            let candidates = ContextBuilder.candidates(allowed, ranking, [])
            let size = cards.reduce(0) { $0 + Coordinator.tokens($1) }
            best = min(best, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6)
            #expect(ranking.count == 5000 && candidates.count == 4444 && !query.isEmpty && size > 100_000)
        }
        print("5,000 items: \(best.formatted(.number.precision(.fractionLength(1)))) ms")
        // Skip timing assertion under TSan.
        let isSanitized = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil
        #expect(isSanitized || best < 200)
    }
}

@Suite(.timeLimit(.minutes(2))) struct Digest {
    @Test func writtenAtEightThenAfterTenChanges() async throws {
        let rig = Rig(), calls = Mutex<[(Int, String?)]>([])
        rig.ai.set { $0.digest = { cards, current in calls.withLock { $0.append((cards.count, current)) }; return LibraryDigest(text: "Digest of \(cards.count)", itemIDs: ["wrong"]) } }
        rig.fill(0..<7)
        await rig.settle()
        #expect(rig.ai.count("digest") == 0 && rig.digest == nil)
        #expect(try await rig.engine.digest() == nil)
        let eight = rig.fill(7..<8)
        await rig.settle(); await rig.settle()
        #expect(rig.ai.count("digest") == 1 && rig.digest?.itemIDs.count == 8 && rig.digest?.itemIDs.last == eight[0] && rig.digest?.at == rig.time.now)
        #expect(try await rig.engine.digest()?.text == "Digest of 8")
        rig.fill(8..<17)
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        rig.fill(17..<18)
        await rig.settle(); await rig.settle()
        #expect(calls.withLock { $0.map(\.0) } == [8, 18] && calls.withLock { $0.allSatisfy { $0.1 == nil } })
    }

    @Test func abstractsAloneAreNotEnough() async throws {
        let rig = Rig()
        for i in 0..<12 { rig.store.put(Item(id: "arxiv-2200.1000\(i)", category: .arxiv, title: "T", abstract: "A", stages: [.summary: .init(.failed, failure: .refused)])) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 0)
        rig.fill(0..<8) { _ in [] } // summaries without key terms still count
        await rig.settle()
        #expect(rig.ai.count("digest") == 1 && rig.digest?.itemIDs.count == 20)
    }

    @Test func waitsUntilTheQueueIsEmpty() async throws {
        let gate = Gate(), rig = Rig()
        rig.fill(0..<9)
        rig.sources.set { $0.metadata = { _ in await gate.wait(); return SourceMetadata(title: "Slow") } }
        let id = try await rig.add("https://example.com/slow")
        await eventually { gate.waiting == 1 }
        await rig.engine.resume()
        let scheduler = await rig.engine.coordinator.scheduler
        #expect(await scheduler.isBusy(Coordinator.digestKey))
        #expect(await !scheduler.isRunning(Coordinator.digestKey))
        gate.open()
        await eventually { rig.isFinished(id) && rig.digest?.itemIDs.count == 10 }
        #expect(rig.ai.count("digest") == 1)
    }

    @Test func idleJobsWaitForTheRest() async throws {
        let scheduler = Scheduler(limit: 3), first = Gate(), last = Gate(), order = Mutex<[String]>([])
        func submit(_ key: String, _ level: Scheduler.Level, _ gate: Gate) async {
            await scheduler.submit(key, level: level, date: .now) { await gate.wait(); order.withLock { $0.append(key) } }
        }
        await submit("work", .low, first)
        await submit("digest", .idle, last)
        #expect(await scheduler.isRunning("work"))
        #expect(await !scheduler.isRunning("digest"))
        #expect(await !scheduler.isIdle)
        first.open()
        await scheduler.finished("work")
        #expect(await scheduler.isRunning("digest"))
        await scheduler.idle() // ignores .idle jobs
        await submit("more", .normal, first)
        await scheduler.finished("more")
        #expect(order.withLock { $0 } == ["work", "more"])
        last.open()
        await scheduler.finished("digest")
        #expect(await !scheduler.isBusy("digest"))
    }

    @Test func newWorkDoesNotWaitForTheDigest() async throws {
        let gate = Gate(), rig = Rig()
        rig.ai.set { $0.digest = { _, _ in await gate.wait(); return LibraryDigest(text: "D", itemIDs: []) } }
        rig.fill(0..<8)
        await rig.engine.resume()
        await eventually { gate.waiting == 1 }
        let id = try await rig.add("https://example.com/a")
        await eventually { rig.isFinished(id) }
        #expect(rig.digest == nil)
        gate.open()
        await eventually { rig.digest?.text == "D" }
    }

    @Test func bigLibrariesAreUpdatedInParts() async throws {
        let rig = Rig(), calls = Mutex<[([ItemID], String?)]>([])
        rig.ai.set {
            $0.digest = { cards, current in calls.withLock { $0.append((cards.map(\.id), current)); return LibraryDigest(text: "Part \($0.count)", itemIDs: []) } }
            $0.contextTokens = 1000 // 300-token card budget (~16 cards)
        }
        let first = rig.fill(0..<10)
        await rig.settle()
        let more = rig.fill(10..<20)
        await rig.settle()
        #expect(calls.withLock { $0.map(\.0) } == [first, more] && calls.withLock { $0.map(\.1) } == [nil, "Part 1"])
        #expect(rig.digest?.text == "Part 2" && rig.digest?.itemIDs == first + more)

        // Full rebuild in batches; failed batch preserves earlier saved batches.
        rig.store.state.withLock { $0.digest = nil }
        calls.withLock { $0 = [] }
        rig.ai.set { $0.digest = { cards, current in
            try calls.withLock { $0.append((cards.map(\.id), current)); if $0.count == 2 { throw AppFailure(.temporary, "Busy") } }
            return LibraryDigest(text: "Again", itemIDs: [])
        } }
        rig.fill(20..<40)
        await rig.settle()
        #expect(calls.withLock { $0.count } == 2 && rig.digest?.text == "Again" && (rig.digest?.itemIDs.count ?? 0) < 20)
        rig.time.advance(1000)
        await rig.settle()
        #expect(rig.digest?.itemIDs.count == 40 && Set(rig.digest?.itemIDs ?? []).count == 40)
        let sent = calls.withLock { $0 }
        #expect(sent.first?.1 == nil && sent.dropFirst().allSatisfy { $0.1 == "Again" })
        #expect(sent.allSatisfy { $0.0.count <= 16 })
    }

    // Covers both full-context and incremental-context peer models.
    @Test(arguments: [1_000_000, 1000]) func twoDevicesWriteOne(_ phoneContext: Int) async throws {
        let time = ManualClock(), store = FakeStore(now: { time.now }), gate = Gate(), calls = Mutex(0)
        func ai(_ context: Int) -> FakeAI {
            FakeAI {
                $0.contextTokens = context
                $0.digest = { _, _ in calls.withLock { $0 += 1 }; await gate.wait(); return LibraryDigest(text: "One", itemIDs: []) }
            }
        }
        let mac = Rig(time: time, store: store, ai: ai(1_000_000), device: "mac"), phone = Rig(time: time, store: store, ai: ai(phoneContext), device: "phone")
        let ids = mac.fill(0..<26)
        store.state.withLock { $0.digest = LibraryDigest(text: "Before", itemIDs: Array(ids.prefix(12))) }
        async let a: Void = mac.engine.resume()
        async let b: Void = phone.engine.resume()
        _ = await (a, b)
        await eventually { gate.waiting == 1 }
        await quiet()
        await mac.engine.resume(); await phone.engine.resume()
        await quiet()
        #expect(calls.withLock { $0 } == 1)
        gate.open()
        await eventually { store.state.withLock { $0.digest?.text } == "One" }
        await mac.settle(); await phone.settle()
        #expect(calls.withLock { $0 } == 1)
        #expect(store.ids.allSatisfy { store.item($0)!.stages.values.allSatisfy { $0.device == nil && $0.status == .done } })
    }

    @Test func aDeadDeviceIsReplaced() async throws {
        let time = ManualClock(), store = FakeStore(now: { time.now }), gate = Gate()
        let phone = Rig(time: time, store: store, ai: FakeAI { $0.digest = { _, _ in await gate.wait(); return LibraryDigest(text: "Late", itemIDs: []) } }, device: "phone")
        phone.fill(0..<9)
        await phone.engine.resume()
        await eventually { gate.waiting == 1 }
        let mac = Rig(time: time, store: store, device: "mac")
        await phone.pass(200, timers: 2)
        await eventually { store.item("arxiv-2200.00000")?.stages.values.contains { $0.device == "phone" && $0.at == time.now } == true }
        await phone.pass(500, timers: 2)
        await eventually { store.item("arxiv-2200.00000")?.stages.values.contains { $0.device == "phone" && $0.at == time.now } == true }
        await mac.settle()
        #expect(mac.ai.count("digest") == 0)
        await phone.engine.coordinator.turnstile.revoke(Coordinator.digestKey) // simulate device crash
        time.advance(601)
        await mac.settle()
        #expect(mac.ai.count("digest") == 1 && mac.digest?.text == "Digest of 9")
        gate.open()
        await quiet()
        #expect(mac.digest?.text == "Digest of 9")
    }

    @Test func stillUsedAfterADeletion() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "Work" }
        let ids = rig.fill(0..<20)
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        func hears(_ url: String) async throws -> Bool {
            rig.ai.heard.withLock { $0 = [] }
            let id = try await rig.add(url)
            await eventually { rig.isFinished(id) }
            return rig.ai.heard.withLock { $0.contains("Digest of 20") }
        }
        #expect(try await hears("https://example.com/1"))
        try await rig.engine.delete(ids[4])
        #expect(try await hears("https://example.com/2"), "one deleted paper doesn't cost the overview of the others")
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        for id in ids[5..<12] { try await rig.engine.delete(id) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 2 && rig.digest?.itemIDs.count == 14)
        #expect(try await hears("https://example.com/3") == false)
        #expect(rig.ai.heard.withLock { $0.contains("Digest of 14") })
    }

    @Test func linkedFilesStayOut() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.folders = [LinkedFolder(id: "f", name: "f", path: "/nowhere/f")] }
        let linked = rig.fill(100..<130, .research, folder: "f", name: "Linked")
        rig.fill(0..<7)
        await rig.settle()
        #expect(rig.ai.count("digest") == 0)
        rig.fill(7..<8)
        await rig.settle()
        #expect(rig.digest?.itemIDs.count == 8)
        // Existing digest referencing a linked file is replaced once that folder becomes private.
        rig.store.state.withLock { $0.digest?.itemIDs.append(linked[0]) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        var folder = await rig.engine.linkedFolders()[0]
        folder.neverSend = true
        try await rig.engine.updateLinkedFolder(folder)
        await eventually { rig.ai.count("digest") == 2 && rig.digest?.itemIDs.count == 8 }
    }

    @Test func aSyncingDeviceDoesNotReplaceIt() async throws {
        let rig = Rig()
        rig.fill(0..<9)
        // Items exist in store without cards yet (mid-sync).
        for i in 0..<30 { rig.store.put(Item(id: "arxiv-2300.0000\(i)", category: .arxiv, title: "Placeholder")) }
        rig.store.state.withLock { $0.digest = LibraryDigest(text: "Complete", itemIDs: (0..<30).map { "arxiv-2300.0000\($0)" }) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 0 && rig.digest?.text == "Complete")
    }

    @Test(arguments: [FailureKind.needsKey, .badKey, .quota]) func stopsWithoutAKeyOrCredit(_ kind: FailureKind) async throws {
        let rig = Rig(ai: FakeAI { $0.digest = { _, _ in throw AppFailure(kind, "No") } })
        rig.fill(0..<8)
        await rig.settle(); await rig.settle()
        rig.fill(8..<9)
        await rig.settle()
        #expect(rig.ai.count("digest") == 1 && rig.digest == nil && rig.time.sleeping == 0)
        rig.ai.set { $0.digest = { _, _ in LibraryDigest(text: "Now", itemIDs: []) } }
        try await rig.engine.setKey("sk", for: .openAI)
        await eventually { rig.digest?.text == "Now" }
    }

    @Test func theSameFailureIsNotRepeated() async throws {
        let rig = Rig(ai: FakeAI { $0.digest = { _, _ in throw AppFailure(.refused, "No") } })
        rig.fill(0..<8)
        await rig.settle(); await rig.settle()
        #expect(rig.ai.count("digest") == 1)
        rig.ai.set { $0.digest = { _, _ in throw AppFailure(.temporary, "Busy") } }
        rig.fill(8..<18)
        await rig.settle(); await rig.settle()
        #expect(rig.ai.count("digest") == 2)
        rig.time.advance(3600)
        rig.ai.set { $0.digest = { _, _ in LibraryDigest(text: "Now", itemIDs: []) } }
        await rig.settle()
        #expect(rig.digest?.text == "Now" && rig.time.sleeping == 0)
    }

    @Test func drainOnlyUsesSpareTime() async throws {
        let rig = Rig()
        rig.fill(0..<8)
        #expect(await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(60)))
        #expect(rig.ai.count("digest") == 0)
        #expect(await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(600)))
        #expect(rig.ai.count("digest") == 1 && rig.digest != nil)

        let gate = Gate()
        rig.ai.set { $0.digest = { _, _ in await gate.wait(); return LibraryDigest(text: "Late", itemIDs: []) } }
        rig.fill(8..<20)
        let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(600)) }
        await eventually { gate.waiting == 1 }
        await rig.pass(601, timers: 3) // deadline + digest timeout + heartbeat
        #expect(await done.value)
        #expect(rig.store.ids.allSatisfy { rig.store.item($0)!.stages.values.allSatisfy { $0.device == nil } })
        gate.open()
        await quiet()
        #expect(rig.digest?.text == "Digest of 8")
    }
}
