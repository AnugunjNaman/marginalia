import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

@Suite(.timeLimit(.minutes(2))) struct Ideas {
    @Test func typedIdea() async throws {
        let rig = Rig()
        let gate = Gate()
        rig.ai.set { $0.draft = { request, partial in
            partial?(IdeaDraft(title: "Growing", pitch: "")); await gate.wait()
            return IdeaDraft(title: "Dialect adapters", pitch: "p", references: request.candidates)
        } }
        let partials = rig.engine.changes()
        let id = try await rig.engine.add(.idea("  Pick an adapter from the first seconds ")).first!.id
        let title = try #require(rig.store.item(id)?.title)
        #expect(title.wholeMatch(of: /Idea, \d{1,2} [A-Z][a-z]{2} \d{1,2}:\d{2} [AP]M/) != nil)
        #expect(rig.store.idea(id)?.entries.map(\.text) == ["Pick an adapter from the first seconds"])
        for await change in partials { if case .partialDraft(id, let draft) = change { #expect(draft.title == "Growing"); break } }
        gate.open()
        await eventually { rig.isFinished(id) }
        #expect(rig.store.item(id)?.title == "Dialect adapters" && rig.store.item(id)?.stages[.transcript] == nil)
        #expect(rig.sources.count("search") == 2 && rig.sources.count("search one 5") == 1)
        #expect(rig.store.idea(id)?.drafts.first?.references.map(\.id) == ["arxiv-2101.00001"])
    }

    @Test func recordingIsKeptWhenTranscriptionFails() async throws {
        let rig = Rig(ai: FakeAI { $0.transcribe = { _ in throw AppFailure(.other, "Broken") } })
        let file = try makeFile("audio", "m4a")
        let id = try await rig.engine.add(.recording(file, duration: 12)).first!.id
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await eventually { rig.store.status(id)[.transcript] == .failed }
        let entry = try #require(rig.store.idea(id)?.entries.first)
        #expect(entry.duration == 12 && entry.text.isEmpty)
        #expect(try String(contentsOf: await rig.engine.fileURL(id, entry.audioFile!), encoding: .utf8) == "audio")
        #expect(rig.store.status(id)[.draft] == .pending && rig.ai.count("draft") == 0)
        #expect(rig.ai.heard.withLock { $0.contains("QLoRA") })
        rig.ai.set { $0.transcribe = { _ in Transcript(text: "Hello", by: "x") } }
        try await rig.engine.retry(id)
        await eventually { rig.isFinished(id) }
        #expect(rig.store.idea(id)?.entries.first?.text == "Hello" && rig.store.idea(id)?.entries.first?.transcribedBy == "x")
    }

    @Test func recordingStaysWhereItIsWhenItCouldNotBeFiled() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.failing = ["attach"] }
        let file = try makeFile("audio", "m4a")
        await #expect(throws: AppFailure.self) { try await rig.engine.add(.recording(file, duration: 1)) }
        #expect(FileManager.default.fileExists(atPath: file.path) && rig.store.ids.isEmpty)
    }

    @Test func recordingSavedJustBeforeACrashIsFound() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.failing = ["updateIdea", "unfinished"] }
        let id = try await rig.engine.add(.recording(try makeFile("audio", "m4a"), duration: 1)).first!.id
        #expect(rig.store.item(id)?.attachments.count == 1 && rig.store.idea(id) == nil)
        await quiet(50)
        let next = rig.relaunched()
        next.store.state.withLock { $0.failing = [] }
        await next.engine.resume()
        await eventually { next.isFinished(id) }
        #expect(next.store.idea(id)?.entries.first?.text == "spoken words" && next.store.idea(id)?.drafts.count == 1)
    }

    @Test func silence() async throws {
        let rig = Rig(ai: FakeAI { $0.transcribe = { _ in Transcript(text: " ", by: "x") } })
        let id = try await rig.engine.add(.recording(try makeFile("audio", "m4a"), duration: 1)).first!.id
        await eventually { rig.store.item(id)?.stages[.transcript]?.failure == .unreadable }
        let typed = try await rig.engine.add(.idea("Some words")).first!.id
        await eventually { rig.isFinished(typed) }
        try await rig.engine.addToIdea(typed, .recording(try makeFile("audio", "m4a"), duration: 1))
        await eventually { rig.isFinished(typed) }
        #expect(rig.store.idea(typed)?.entries.count == 2)
    }

    @Test func draftsWithoutSearchOrPassages() async throws {
        let rig = Rig(sources: FakeSources { $0.search = { _ in throw AppFailure(.temporary, "arXiv is down") } })
        rig.store.state.withLock { $0.failing = ["passages", "keyTerms"] }
        let id = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(id) }
        #expect(rig.store.idea(id)?.drafts.first?.references == [])
        let other = Rig(ai: FakeAI { $0.queries = { throw AppFailure(.unreadable, "Odd answer") } })
        let second = try await other.engine.add(.idea("An idea")).first!.id
        await eventually { other.isFinished(second) }
    }

    @Test func addingRevisesAndRedoStartsAfresh() async throws {
        let previous = Mutex<[String?]>([])
        let rig = Rig(ai: FakeAI { $0.draft = { request, _ in
            previous.withLock { $0.append(request.previous?.title) }
            return IdeaDraft(id: "same", title: "Draft \(request.entries.count)", pitch: "")
        } })
        let id = try await rig.engine.add(.idea("First")).first!.id
        await eventually { rig.isFinished(id) }
        try await rig.engine.addToIdea(id, .text("Second"))
        await eventually { rig.isFinished(id) && rig.store.idea(id)?.drafts.count == 2 }
        try await rig.engine.redo(id, from: .draft)
        await eventually { rig.isFinished(id) && rig.store.idea(id)?.drafts.count == 3 }
        #expect(previous.withLock { $0 } == [nil, "Draft 1", nil])
        let idea = try #require(rig.store.idea(id))
        #expect(idea.entries.map(\.text) == ["First", "Second"] && idea.drafts.last?.entryIDs == idea.entries.map(\.id))
        #expect(Set(idea.drafts.map(\.id)).count == 3)
    }

    @Test func addingWhileDraftingIsNotLost() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.draft = { request, _ in
            if request.entries.count == 1 { await gate.wait() }
            return IdeaDraft(title: "Draft \(request.entries.count)", pitch: "")
        } })
        let id = try await rig.engine.add(.idea("First")).first!.id
        await eventually { gate.waiting == 1 }
        try await rig.engine.addToIdea(id, .recording(try makeFile("a", "m4a"), duration: 1))
        gate.open()
        await eventually { rig.isFinished(id) }
        await quiet()
        #expect(rig.store.idea(id)?.drafts.map(\.title) == ["Draft 2"] && rig.store.item(id)?.title == "Draft 2")
    }

    @Test func inventedReferencesAreDropped() async throws {
        let real = Reference(id: "arxiv-2101.00001", title: "Wrong title", authors: ["Nobody"]), fake = Reference(id: "arxiv-9999.99999", title: "Invented")
        let rig = Rig(ai: FakeAI { $0.draft = { _, _ in
            IdeaDraft(title: "D", pitch: "", approach: [.init(text: "a", origin: .ai, referenceIDs: [fake.id, real.id, paperID])],
                      priorWork: [.init(referenceID: fake.id, relation: "", difference: ""), .init(referenceID: real.id, relation: "", difference: "")], references: [fake, real])
        } })
        try await rig.add(paper)
        await eventually { rig.isFinished(paperID) }
        let id = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(id) }
        let draft = try #require(rig.store.idea(id)?.drafts.first)
        #expect(draft.references.map(\.id) == [real.id, paperID] && draft.priorWork.map(\.referenceID) == [real.id])
        #expect(draft.references.first?.title == "Found on arXiv")
        #expect(draft.approach.first?.referenceIDs == [real.id, paperID])
    }

    @Test func addingAReferenceLinksItWithTheIdea() async throws {
        let rig = Rig()
        let id = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(id) }
        let reference = try #require(rig.store.idea(id)?.drafts.first?.references.first)
        let result = try await rig.engine.addReferenceToLibrary(reference)
        #expect(result == AddResult(id: "arxiv-2101.00001", category: .arxiv, existed: false))
        #expect(rig.store.item(id)?.linkedItemIDs == [result.id] && rig.store.item(result.id)?.linkedItemIDs == [id])
        #expect(try await rig.engine.addReferenceToLibrary(reference).existed)
    }
}
