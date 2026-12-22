import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

@Suite(.timeLimit(.minutes(2))) struct Queue {
    static let linkStages: [Stage] = [.metadata, .text, .pdf, .summary, .relevance]

    private func hanging(at stage: Stage, _ gate: Gate) -> (FakeSources, FakeAI) {
        (FakeSources {
            if stage == .metadata { $0.metadata = { _ in await gate.wait(); throw CancellationError() } }
            if stage == .text { $0.text = { _ in await gate.wait(); throw CancellationError() } }
            if stage == .pdf { $0.pdf = { _ in await gate.wait(); throw CancellationError() } }
        }, FakeAI {
            if stage == .summary { $0.summarize = { _, _, _ in await gate.wait(); throw CancellationError() } }
            if stage == .relevance { $0.relevance = { _, _ in await gate.wait(); throw CancellationError() } }
            if stage == .transcript { $0.transcribe = { _ in await gate.wait(); throw CancellationError() } }
            if stage == .draft { $0.draft = { _, _ in await gate.wait(); throw CancellationError() } }
        })
    }

    @Test(arguments: linkStages) func resumesAfterKill(at stage: Stage) async throws {
        let gate = Gate()
        let (sources, ai) = hanging(at: stage, gate)
        let rig = Rig(sources: sources, ai: ai)
        rig.store.state.withLock { $0.brief = "Work" }
        try await rig.add(paper)
        await eventually("reach \(stage)") { gate.waiting == 1 && (stage != .pdf || rig.store.status(paperID)[.relevance] == .done) }
        await quiet(30)
        let next = rig.relaunched()
        #expect(next.store.status(paperID)[stage] == .running)
        await next.engine.resume()
        await eventually { next.isFinished(paperID) }
        #expect(next.store.item(paperID)?.stages.values.allSatisfy { $0.status == .done } == true)
        #expect(next.sources.count("metadata") == (stage == .metadata ? 1 : 0))
        #expect(next.sources.count("text") == ([.metadata, .text].contains(stage) ? 1 : 0))
        #expect(next.ai.count("summarize") == ([.metadata, .text, .summary].contains(stage) ? 1 : 0))
        #expect(next.ai.count("relevance") == (stage == .pdf ? 0 : 1))
        gate.open()
    }

    @Test(arguments: [Stage.transcript, .draft]) func ideaResumesAfterKill(at stage: Stage) async throws {
        let gate = Gate()
        let (sources, ai) = hanging(at: stage, gate)
        let rig = Rig(sources: sources, ai: ai)
        let id = try await rig.engine.add(.recording(try makeFile("audio", "m4a"), duration: 3))[0].id
        await eventually { gate.waiting == 1 }
        let next = rig.relaunched()
        await next.engine.resume()
        await eventually { next.isFinished(id) }
        #expect(next.ai.count("transcribe") == (stage == .transcript ? 1 : 0))
        #expect(next.store.idea(id)?.drafts.count == 1 && next.store.idea(id)?.entries.count == 1)
        gate.open()
    }

    @Test func savedSummaryIsNotPaidForTwice() async throws {
        let rig = Rig()
        var item = Item(id: paperID, category: .arxiv, url: URL(string: paper), title: "T", addedAt: rig.time.now)
        item.stages = [.metadata: .init(.done), .text: .init(.done), .summary: .init(.running, device: "mac", at: rig.time.now), .relevance: .init(.pending)]
        rig.store.put(item)
        rig.store.put(AIOutput(summary: Summary(tldr: "saved", provenance: Provenance(provider: .anthropic, model: "m", at: rig.time.now))), paperID)
        rig.store.state.withLock { $0.brief = "Work"; $0.texts[paperID] = SourceText(markdown: "x", kind: .article) }
        await rig.engine.resume()
        await eventually { rig.isFinished(paperID) }
        #expect(rig.ai.count("summarize") == 0 && rig.ai.count("relevance") == 1)
    }

    @Test func retriesWithBackoffThenWaitsForTheUser() async throws {
        let rig = Rig(sources: FakeSources { $0.text = { _ in throw AppFailure(.temporary, "Busy") } })
        try await rig.add("https://example.com/post")
        let id = try #require(rig.store.ids.first)
        var waits: [TimeInterval] = []
        for attempt in 1...4 {
            await eventually("attempt \(attempt)") { rig.sources.count("text") == attempt && rig.store.item(id)?.stages[.text]?.attempts == attempt }
            await eventually { await rig.parked == 1 && rig.time.sleeping == 1 }
            let start = rig.time.now
            while rig.sources.count("text") == attempt {
                rig.time.advance(1); try await Task.sleep(for: .milliseconds(2))
                #expect(rig.time.now.timeIntervalSince(start) < 200)
                if rig.time.now.timeIntervalSince(start) > 200 { return }
            }
            waits.append(rig.time.now.timeIntervalSince(start))
        }
        #expect(waits == waits.sorted() && waits[0] >= 3 && waits[3] > 80)
        await eventually { await rig.parked == 0 }
        rig.time.advance(5000)
        await quiet()
        #expect(rig.sources.count("text") == 5 && rig.time.sleeping == 0)
        await rig.engine.resume()
        await quiet()
        #expect(rig.sources.count("text") == 5)
        rig.sources.set { $0.text = { _ in SourceText(markdown: "ok", kind: .article) } }
        try await rig.engine.retry(id)
        await eventually { rig.isFinished(id) }
    }

    @Test func honoursRetryAfter() async throws {
        let calls = Mutex(0)
        let rig = Rig(sources: FakeSources { $0.text = { _ in
            if calls.withLock({ $0 += 1; return $0 }) == 1 { throw AppFailure(.temporary, "Busy", retryAfter: 100) }
            return SourceText(markdown: "ok", kind: .article)
        } })
        let id = try await rig.add("https://example.com/post")
        await eventually { await rig.parked == 1 }
        await rig.pass(95, timers: 1)
        await quiet()
        #expect(rig.sources.count("text") == 1)
        await rig.pass(10, timers: 1)
        await eventually { rig.isFinished(id) }
    }

    @Test func offlineResumesWhenTheNetworkReturns() async throws {
        let isOnline = Mutex(false)
        let rig = Rig(sources: FakeSources { $0.metadata = { _ in
            guard isOnline.withLock({ $0 }) else { throw AppFailure(.offline, "Offline") }
            return SourceMetadata(title: "Here")
        } })
        rig.network.yield(NetworkState(isOnline: false))
        await eventually { await !rig.engine.coordinator.network.isOnline }
        let id = try await rig.add("https://example.com/post")
        await eventually { rig.store.status(id)[.metadata] == .failed }
        await eventually { await rig.parked == 1 }
        #expect(rig.sources.count("text") == 0 && rig.store.item(id)?.stages[.metadata]?.attempts == 0)
        rig.time.advance(10_000)
        await quiet()
        #expect(rig.sources.count("metadata") == 1 && rig.time.sleeping == 0)
        isOnline.withLock { $0 = true }
        rig.network.yield(NetworkState())
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item(id)?.title == "Here")
    }

    @Test func offlineWhileTheSystemSaysOnlineRetriesByTime() async throws {
        let calls = Mutex(0)
        let rig = Rig(sources: FakeSources { $0.metadata = { _ in
            if calls.withLock({ $0 += 1; return $0 }) < 3 { throw AppFailure(.offline, "Offline") }
            return SourceMetadata(title: "Here")
        } })
        let id = try await rig.add("https://example.com/post")
        for attempt in 1...2 {
            await eventually { await rig.parked == 1 && rig.store.item(id)?.stages[.metadata]?.attempts == attempt }
            await rig.pass(20, timers: 1)
        }
        await eventually { rig.isFinished(id) }
    }

    @Test(arguments: [FailureKind.needsKey, .badKey, .quota]) func keyFailuresWaitForAKey(_ kind: FailureKind) async throws {
        let isFixed = Mutex(false)
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, _ in
            if isFixed.withLock({ $0 }) { return Summary(tldr: "ok") }
            throw AppFailure(kind, "Key")
        } })
        let id = try await rig.add("https://example.com/post")
        await eventually { rig.store.status(id)[.summary] == .failed }
        await eventually { await rig.parked == 1 }
        rig.time.advance(10_000)
        await quiet(60)
        #expect(rig.ai.count("summarize") == 1 && rig.time.sleeping == 0)
        isFixed.withLock { $0 = true }
        let next = rig.relaunched(ai: rig.ai)
        try await next.engine.setKey("sk", for: .openAI)
        await eventually { next.isFinished(id) }
    }

    @Test func twoDevicesDoNotPayTwice() async throws {
        let time = ManualClock(), store = FakeStore(now: { time.now }), sources = FakeSources(), ai = FakeAI()
        store.state.withLock { $0.brief = "Work" }
        for i in 0..<12 {
            store.put(Item(id: "arxiv-2101.0000\(i % 10)\(i / 10)", category: .arxiv, url: URL(string: "https://arxiv.org/abs/2101.0000\(i % 10)\(i / 10)")!, title: "T", addedAt: time.now,
                           stages: Dictionary(uniqueKeysWithValues: Self.linkStages.map { ($0, StageState(.pending)) })))
        }
        let mac = Rig(time: time, store: store, sources: sources, ai: ai, device: "mac"), phone = Rig(time: time, store: store, sources: sources, ai: ai, device: "phone")
        async let a: Void = mac.engine.resume()
        async let b: Void = phone.engine.resume()
        _ = await (a, b)
        await eventually { store.ids.allSatisfy(mac.isFinished) }
        await quiet()
        #expect(ai.count("summarize") == 12 && ai.count("relevance") == 12 && sources.count("metadata") == 12 && sources.count("pdf") == 12)
        #expect(store.state.withLock { $0.ghosts }.isEmpty)
    }

    @Test func anotherDeviceTakesOverOnlyAfterTenQuietMinutes() async throws {
        let gate = Gate()
        let time = ManualClock(), store = FakeStore(now: { time.now })
        let (_, stuck) = hanging(at: .summary, gate)
        let phone = Rig(time: time, store: store, ai: stuck, device: "phone")
        try await phone.add(paper)
        await eventually { gate.waiting == 1 }
        let mac = Rig(time: time, store: store, device: "mac")
        await mac.engine.resume()
        await eventually { await mac.parked == 1 }
        for _ in 0..<4 {
            await mac.pass(200, timers: 3) // phone timeout + heartbeat + mac wake
            await eventually { store.item(paperID)?.stages[.summary]?.at == time.now }
        }
        await quiet()
        #expect(mac.ai.count("summarize") == 0 && store.item(paperID)?.stages[.summary]?.device == "phone")
        await phone.engine.coordinator.turnstile.revoke(paperID)
        await mac.pass(601, timers: 3)
        await eventually { mac.ai.count("summarize") == 1 && mac.isFinished(paperID) }
        gate.open()
    }

    @Test func deleteDuringSummary() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, partial in await gate.wait(); partial?(Summary(tldr: "late")); return Summary(tldr: "late") } })
        try await rig.add(paper)
        await eventually { gate.waiting == 1 }
        try await rig.engine.delete(paperID)
        #expect(rig.store.item(paperID) == nil)
        rig.ai.set { $0.summarize = { _, _, _ in Summary(tldr: "new") } }
        #expect(try await !rig.engine.add(.link(paper))[0].existed)
        await eventually { rig.isFinished(paperID) }
        gate.open()
        await quiet()
        #expect(rig.store.ai(paperID).summary?.tldr == "new")
        try await rig.engine.delete(paperID)
        await quiet()
        #expect(rig.store.ids.isEmpty && rig.store.state.withLock { $0.ghosts }.isEmpty)
        await #expect(throws: AppFailure.self) { try await rig.engine.saveNotes(paperID, "late note") }
    }

    @Test func deleteAtAnyMoment() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "Work" }
        for _ in 0..<60 {
            try await rig.add(paper)
            try await Task.sleep(for: .microseconds(Int.random(in: 0...6000)))
            try await rig.engine.delete(paperID)
            #expect(rig.store.item(paperID) == nil)
        }
        await quiet()
        #expect(rig.store.ids.isEmpty && rig.store.state.withLock { $0.ghosts }.isEmpty)
    }

    @Test func limitAndOrder() async throws {
        let running = Mutex((now: 0, most: 0)), order = Mutex<[ItemID]>([]), gate = Gate()
        let rig = Rig(sources: FakeSources { $0.metadata = { link in
            running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            order.withLock { $0.append(link.itemID) }
            await gate.wait()
            running.withLock { $0.now -= 1 }
            return SourceMetadata(title: "t")
        } }, limit: 2)
        for i in 1...6 {
            rig.store.put(Item(id: "arxiv-2101.0000\(i)", category: .arxiv, url: URL(string: "https://arxiv.org/abs/2101.0000\(i)"), title: "T", addedAt: rig.time.now.addingTimeInterval(Double(i)),
                               stages: [.metadata: .init(.pending)]))
        }
        await rig.engine.resume()
        await eventually { gate.waiting == 2 }
        try await rig.engine.retry("arxiv-2101.00001")
        gate.open()
        await eventually { rig.store.ids.allSatisfy(rig.isFinished) }
        #expect(running.withLock { $0.most } == 2)
        #expect(Set(order.withLock { $0.prefix(2) }) == ["arxiv-2101.00006", "arxiv-2101.00005"])
        #expect(Set(order.withLock { $0.dropFirst(2).prefix(2) }).contains("arxiv-2101.00001"))
    }

    @Test func lowDataModeHoldsBackPDFs() async throws {
        let rig = Rig()
        rig.network.yield(NetworkState(isConstrained: true))
        await eventually { await rig.engine.coordinator.network.isConstrained }
        try await rig.add(paper)
        await eventually { rig.store.status(paperID)[.summary] == .done }
        await eventually { await rig.parked == 1 }
        #expect(rig.store.status(paperID)[.pdf] == .pending && rig.sources.count("pdf") == 0)
        rig.network.yield(NetworkState())
        await eventually { rig.isFinished(paperID) }
    }

    @Test func nothingTicksWhileIdle() async throws {
        let rig = Rig()
        try await rig.add(paper)
        await eventually { rig.isFinished(paperID) }
        await eventually { rig.time.sleeping == 0 }
        #expect(await rig.parked == 0)
    }

    @Test func retryingOneStepLeavesTheOthersRunning() async throws {
        let gate = Gate(), isBroken = Mutex(true)
        let rig = Rig(sources: FakeSources { $0.pdf = { _ in
            if isBroken.withLock({ $0 }) { throw AppFailure(.other, "No") }
            return try makeFile("x", "pdf")
        } }, ai: FakeAI { $0.summarize = { _, _, _ in await gate.wait(); return Summary(tldr: "ok") } })
        try await rig.add(paper)
        await eventually { gate.waiting == 1 && rig.store.status(paperID)[.pdf] == .failed }
        isBroken.withLock { $0 = false }
        try await rig.engine.retry(paperID)
        gate.open()
        await eventually { rig.isFinished(paperID) }
        #expect(rig.ai.count("summarize") == 1 && rig.store.item(paperID)?.attachments.count == 1)
    }

    @Test func stuckStepsAreGivenUp() async throws {
        let gate = Gate()
        let (sources, _) = hanging(at: .metadata, gate)
        let rig = Rig(sources: sources)
        try await rig.add(paper)
        await eventually { gate.waiting == 1 }
        await rig.pass(121, timers: 2)
        await eventually { rig.store.item(paperID)?.stages[.metadata]?.failure == .temporary }
        gate.open()
    }

    // MARK: - Background

    @Test func drainFinishesEverything() async throws {
        let rig = Rig()
        let first = Mutex(true)
        rig.sources.set { $0.text = { _ in
            if first.withLock({ defer { $0 = false }; return $0 }) { throw AppFailure(.temporary, "Busy") }
            return SourceText(markdown: "ok", kind: .article)
        } }
        for i in 1...4 {
            rig.store.put(Item(id: "arxiv-2101.0000\(i)", category: .arxiv, url: URL(string: "https://arxiv.org/abs/2101.0000\(i)"), title: "T", addedAt: rig.time.now,
                               stages: [.metadata: .init(.pending), .text: .init(.pending), .summary: .init(.pending)]))
        }
        let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(60)) }
        await eventually { rig.store.ids.filter(rig.isFinished).count == 3 }
        await rig.pass(6, timers: 3) // retry backoff (x2) + deadline
        #expect(await done.value)
        #expect(rig.store.ids.allSatisfy(rig.isFinished))
    }

    @Test func drainStopsAtTheDeadline() async throws {
        let gate = Gate()
        let (_, ai) = hanging(at: .summary, gate)
        let rig = Rig(ai: ai)
        for i in 1...5 {
            rig.store.put(Item(id: "arxiv-2101.0000\(i)", category: .arxiv, url: URL(string: "https://arxiv.org/abs/2101.0000\(i)"), title: "T", addedAt: rig.time.now,
                               stages: [.metadata: .init(.pending), .text: .init(.pending), .summary: .init(.pending)]))
        }
        let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(25)) }
        await eventually { gate.waiting == 3 }
        await rig.pass(26, timers: 7) // deadline + 3*(timeout + heartbeat)
        #expect(await done.value == false)
        for id in rig.store.ids {
            let stages = try #require(rig.store.item(id)?.stages)
            #expect(!stages.values.contains { $0.status == .running })
            #expect(StageRules.otherDeviceUntil(rig.store.item(id)!, device: "phone", now: rig.time.now) == nil)
        }
        let calls = rig.ai.count("summarize")
        rig.time.advance(1000)
        await quiet()
        #expect(rig.ai.count("summarize") == calls)
        #expect(await !rig.engine.drain(deadline: rig.time.now.addingTimeInterval(-1)))
        rig.ai.set { $0.summarize = { _, _, _ in Summary(tldr: "ok") } }
        await rig.engine.resume()
        await eventually { rig.store.ids.allSatisfy(rig.isFinished) }
        gate.open()
        await quiet()
        #expect(rig.store.ai("arxiv-2101.00001").summary?.tldr == "ok")
    }

    @Test func pauseThenResumeRightAway() async throws {
        let gate = Gate()
        let (_, ai) = hanging(at: .summary, gate)
        let rig = Rig(ai: ai)
        try await rig.add(paper)
        await eventually { gate.waiting == 1 }
        rig.ai.set { $0.summarize = { _, _, _ in Summary(tldr: "ok") } }
        rig.engine.pauseAll()
        await rig.engine.resume()
        await eventually { rig.isFinished(paperID) }
        #expect(rig.store.ai(paperID).summary?.tldr == "ok")
        gate.open()
    }

    // MARK: - Share Extension

    private func shared(_ notes: [(String, String)]) throws -> URL {
        let folder = temporaryFolder()
        for (index, note) in notes.enumerated() {
            let data = try JSONSerialization.data(withJSONObject: ["text": note.0, "addedAt": note.1])
            try data.write(to: folder.appending(path: "\(index).json"))
        }
        return folder
    }

    @Test func importsSharedNotesOnce() async throws {
        let rig = Rig()
        let folder = try shared([(paper, "2026-12-20T10:00:00Z"), ("What if adapters could vote on the next action?", "2026-12-20T11:00:00.250Z"), ("  ", "2026-12-20T11:00:00Z")])
        try Data("{ \"text\": \"half".utf8).write(to: folder.appending(path: "half.json"))
        let copy = temporaryFolder().appending(path: "again")
        try FileManager.default.copyItem(at: folder, to: copy)
        async let a: Void = rig.engine.importShared(from: folder)
        async let b: Void = rig.engine.importShared(from: folder)
        _ = await (a, b)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["half.json"])
        #expect(rig.store.item(paperID)?.addedAt == ISO8601DateFormatter().date(from: "2026-12-20T10:00:00Z"))
        // Re-importing the same files after a crash before deletion is idempotent.
        await rig.engine.importShared(from: copy)
        #expect(rig.store.ids.count == 2)
        let idea = try #require(rig.store.ids.first { $0.hasPrefix("idea-") })
        #expect(rig.store.idea(idea)?.entries.count == 1)
    }

    @Test func sharedNoteStaysWhenItCouldNotBeFiled() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.failing = ["updateIdea"] }
        let folder = try shared([("An idea about speech that is not a link at all", "2026-12-20T10:00:00Z")])
        await rig.engine.importShared(from: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1 && rig.store.ids.isEmpty)
        rig.store.state.withLock { $0.failing = [] }
        await rig.engine.importShared(from: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty && rig.store.ids.count == 1)
    }
}
