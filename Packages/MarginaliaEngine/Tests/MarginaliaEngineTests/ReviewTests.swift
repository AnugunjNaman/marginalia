import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

private func write(_ text: String, _ path: String, in folder: URL, at date: Date? = nil) throws {
    let file = folder.appending(path: path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
    if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
}
private func note(_ text: String, _ name: String) throws -> URL {
    let folder = temporaryFolder()
    try write(text, name, in: folder)
    return folder.appending(path: name)
}

// MARK: - Drain & Resume

@Suite(.timeLimit(.minutes(2))) struct ComingBack {
    private func busy(_ gate: Gate) async throws -> Rig {
        let rig = Rig(ai: FakeAI { $0.summarize = { _, _, _ in await gate.wait(); return Summary(tldr: "ok") } })
        try await rig.add(paper)
        await eventually { gate.waiting == 1 && rig.store.status(paperID)[.pdf] == .done }
        return rig
    }

    @Test func resumeSupersedesTheDrain() async throws {
        let gate = Gate(), rig = try await busy(gate)
        let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(25)) }
        await eventually("the deadline is running") { rig.time.sleeping == 3 }
        await rig.engine.resume()
        rig.time.advance(26)
        #expect(await done.value == false)
        #expect(rig.store.status(paperID)[.summary] == .running)
        gate.open()
        await eventually { rig.isFinished(paperID) }
        #expect(rig.ai.count("summarize") == 1)
        let next = try await rig.add("https://example.com/after")
        await eventually { rig.isFinished(next) }
    }

    @Test func aCancelledDrainOnlyStopsWaiting() async throws {
        let gate = Gate(), rig = try await busy(gate)
        let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(25)) }
        await eventually("the deadline is running") { rig.time.sleeping == 3 }
        done.cancel()
        #expect(await done.value == false)
        #expect(rig.store.status(paperID)[.summary] == .running)
        gate.open()
        await eventually { rig.isFinished(paperID) }
        #expect(rig.ai.count("summarize") == 1)
    }

    @Test func resumeAtTheDeadline() async throws {
        for round in 0..<40 {
            let rig = Rig(ai: FakeAI { $0.summarize = { _, _, _ in try await Task.sleep(for: .milliseconds(2)); return Summary(tldr: "ok") } })
            try await rig.add(paper)
            let done = Task { await rig.engine.drain(deadline: rig.time.now.addingTimeInterval(25)) }
            await eventually { await rig.engine.coordinator.drainDeadline != nil || rig.isFinished(paperID) }
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...12)))
            async let deadline: Void = { if Bool.random() { await Task.yield() }; rig.time.advance(26) }()
            async let back: Void = rig.engine.resume()
            _ = await (deadline, back)
            await eventually("round \(round)") { rig.isFinished(paperID) }
            // Even if the clock jumped before the deadline timer registered, resume() must end the drain.
            _ = await done.value
        }
    }
}

// MARK: - Brief

@Suite(.timeLimit(.minutes(2))) struct Brief {
    private let away = AppFailure(.temporary, "Your research brief is still in iCloud.")

    @Test func rewritingReturnsWhatTheBriefIs() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.brief = { _, _ in await gate.wait(); return "Written by AI" } })
        rig.store.state.withLock { $0.brief = "First" }
        _ = try await rig.engine.add(.files([try note("One", "1.md")]))
        let written = Task { try await rig.engine.rewriteBrief() }
        await eventually { gate.waiting == 1 }
        try await rig.engine.saveBrief("Mine", basedOn: "First")
        gate.open()
        #expect(try await written.value == "Mine")
        #expect(rig.store.state.withLock { $0.brief } == "Mine" && rig.store.state.withLock { $0.basedOn["brief"] } == "First")
        #expect(try await rig.engine.rewriteBrief() == "Written by AI")
        #expect(rig.store.state.withLock { $0.basedOn["brief"] } == "Mine")
    }

    @Test func editsFromAnotherDeviceAreKeptToo() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.brief = { _, _ in await gate.wait(); return "Written by AI" } })
        rig.store.state.withLock { $0.brief = "First" }
        _ = try await rig.engine.add(.files([try note("One", "1.md")]))
        let written = Task { try await rig.engine.rewriteBrief() }
        await eventually { gate.waiting == 1 }
        rig.store.state.withLock { $0.brief = "From the phone" }
        gate.open()
        #expect(try await written.value == "From the phone")
        #expect(rig.store.state.withLock { $0.brief } == "From the phone")
    }

    @Test func notesSayWhatTheyStartedFrom() async throws {
        let rig = Rig()
        let id = try await rig.add(paper)
        try await rig.engine.saveNotes(id, "new", basedOn: "old")
        #expect(rig.store.state.withLock { $0.basedOn[id] } == "old")
    }

    @Test func anUnreadableBriefIsNotAnEmptyOne() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "My work"; $0.briefFailure = away }
        _ = try await rig.engine.add(.files([try note("One", "1.md")]))
        let link = try await rig.add("https://example.com/a")
        let idea = try await rig.engine.add(.idea("An idea")).first!.id
        rig.fill(0..<9)
        await eventually { rig.store.status(link)[.relevance] == .failed && rig.store.status(idea)[.draft] == .failed }
        await rig.settle()
        #expect(rig.ai.count("brief") == 0 && rig.ai.count("relevance") == 0 && rig.ai.count("draft") == 0 && rig.ai.count("digest") == 0)
        #expect(rig.store.item(link)?.stages[.relevance]?.failure?.retriesAutomatically == true)
        #expect(rig.store.item(link)?.stages[.relevance]?.message == "Your research brief is still in iCloud.")
        await #expect(throws: AppFailure.self) { try await rig.engine.rewriteBrief() }
        await #expect(throws: AppFailure.self) { try await rig.engine.brief() }
        rig.store.state.withLock { $0.briefFailure = nil }
        rig.time.advance(3600)
        await rig.engine.resume()
        await eventually { rig.isFinished(link) && rig.isFinished(idea) }
        #expect(rig.store.item(link)?.stages[.relevance]?.status == .done)
        #expect(rig.store.state.withLock { $0.brief } == "My work" && rig.ai.count("brief") == 0)
    }

    @Test func anEmptiedBriefStaysEmpty() async throws {
        let rig = Rig()
        _ = try await rig.engine.add(.files([try note("One", "1.md")]))
        await eventually { !rig.store.state.withLock { $0.brief }.isEmpty }
        try await rig.engine.saveBrief("")
        let next = rig.relaunched()
        _ = try await next.engine.add(.files([try note("Two", "2.md")]))
        await eventually { next.store.ids.allSatisfy(next.isFinished) }
        await next.engine.coordinator.scheduler.idle()
        await quiet()
        #expect(next.ai.count("brief") == 0)
    }

    @Test func aBriefThatFailsForGoodIsNotPaidForAgain() async throws {
        let ai = FakeAI { $0.brief = { _, _ in throw AppFailure(.refused, "No") } }
        let rig = Rig(ai: ai)
        _ = try await rig.engine.add(.files([try note("One", "1.md")]))
        await eventually { ai.count("brief") == 1 }
        await rig.engine.coordinator.scheduler.finished("brief")
        let next = rig.relaunched(ai: ai)
        _ = try await next.engine.add(.files([try note("Two", "2.md")]))
        await eventually { next.store.ids.allSatisfy(next.isFinished) }
        await next.engine.coordinator.scheduler.idle()
        await quiet()
        #expect(ai.count("brief") == 1)
        ai.model.withLock { $0 = "better" }
        ai.set { $0.brief = { _, _ in "Now" } }
        await next.engine.setChoice(ModelChoice(provider: .anthropic, modelID: "better"), for: .research)
        await eventually { next.store.state.withLock { $0.brief } == "Now" }
    }
}

// MARK: - Private Folders

#if os(macOS)
@Suite(.timeLimit(.minutes(2))) struct PrivateFolders {
    @Test func theAnswerComesBeforeTheReading() async throws {
        let rig = Rig()
        let root = temporaryFolder()
        try write("SECRET words", "a.md", in: root)
        let isPrivate = Mutex<[Bool]>([])
        rig.store.hook.withLock { $0 = { name in
            if name == "create" { isPrivate.withLock { $0.append(rig.store.state.withLock { $0.folders.first?.neverSend == true }) } }
        } }
        try await rig.engine.linkFolder(root, neverSend: true)
        await eventually { rig.store.ids.count == 1 }
        await rig.engine.coordinator.scheduler.idle()
        #expect(await rig.engine.linkedFolders().first?.neverSend == true && isPrivate.withLock { $0 } == [true])
        #expect(!rig.ai.heard.withLock { $0.contains { $0.contains("SECRET") } } && rig.ai.count("brief") == 0)
    }

    private func withBrief(_ ai: FakeAI = FakeAI { $0.brief = { _, _ in "SECRET brief" } }) async throws -> (Rig, LinkedFolder) {
        let rig = Rig(ai: ai)
        let root = temporaryFolder()
        try write("words", "a.md", in: root)
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.state.withLock { $0.brief } == "SECRET brief" }
        await rig.engine.coordinator.scheduler.idle()
        return (rig, await rig.engine.linkedFolders()[0])
    }

    @Test(arguments: [false, true]) func theBriefIsHeldBack(unlinked: Bool) async throws {
        var (rig, folder) = try await withBrief()
        #expect(await !rig.engine.briefUsesPrivateFolder())
        if unlinked { try await rig.engine.unlinkFolder(folder.id) } else { folder.neverSend = true; try await rig.engine.updateLinkedFolder(folder) }
        #expect(await rig.engine.briefUsesPrivateFolder())
        rig = rig.relaunched(ai: rig.ai)
        #expect(await rig.engine.briefUsesPrivateFolder())
        rig.ai.heard.withLock { $0 = [] }

        rig.fill(0..<8)
        let link = try await rig.add("https://example.com/a")
        let idea = try await rig.engine.add(.idea("An idea")).first!.id
        _ = try await rig.engine.add(.files([try note("My own", "own.md")]))
        await eventually { rig.isFinished(link) && rig.isFinished(idea) }
        await rig.settle()
        #expect(rig.ai.count("digest") == 1 && rig.ai.count("draft") == 1 && rig.ai.count("relevance") == 0)
        let state = try #require(rig.store.item(link)?.stages[.relevance])
        #expect(state.status != .failed && state.message?.isEmpty == false)
        await #expect(throws: AppFailure.self) { try await rig.engine.refreshOutdatedRelevance() }
        rig.ai.set { $0.brief = { _, current in "Clean brief, from \(current ?? "nothing")" } }
        #expect(try await rig.engine.rewriteBrief() == "Clean brief, from nothing")
        #expect(!rig.ai.heard.withLock { $0.contains { $0.contains("SECRET") } })
        #expect(await !rig.engine.briefUsesPrivateFolder())
        await eventually { rig.store.ai(link).relevance != nil && rig.isFinished(link) }
    }

    @Test func editingTheBriefIsEnough() async throws {
        var (rig, folder) = try await withBrief()
        folder.neverSend = true
        try await rig.engine.updateLinkedFolder(folder)
        let link = try await rig.add("https://example.com/a")
        await eventually { rig.isFinished(link) }
        #expect(rig.ai.count("relevance") == 0)
        try await rig.engine.saveBrief("SECRET brief", basedOn: "SECRET brief")
        #expect(await rig.engine.briefUsesPrivateFolder())
        try await rig.engine.saveBrief("What I wrote", basedOn: "SECRET brief")
        #expect(await !rig.engine.briefUsesPrivateFolder())
        await eventually { rig.ai.heard.withLock { $0.contains("What I wrote") } && rig.isFinished(link) }
        rig = rig.relaunched()
        #expect(await !rig.engine.briefUsesPrivateFolder())
    }

    @Test func allowingTheFolderAgainIsEnough() async throws {
        var (rig, folder) = try await withBrief()
        folder.neverSend = true
        try await rig.engine.updateLinkedFolder(folder)
        let link = try await rig.add("https://example.com/a")
        await eventually { rig.isFinished(link) }
        #expect(rig.store.ai(link).relevance == nil)
        folder.neverSend = false
        try await rig.engine.updateLinkedFolder(folder)
        #expect(await !rig.engine.briefUsesPrivateFolder())
        await eventually { rig.store.ai(link).relevance != nil }
        rig = rig.relaunched()
        #expect(await !rig.engine.briefUsesPrivateFolder())
    }

    @Test func otherFoldersDoNotStopTheDigest() async throws {
        let gate = Gate(), rig = Rig(ai: FakeAI { $0.digest = { _, _ in await gate.wait(); return LibraryDigest(text: "D", itemIDs: []) } })
        rig.store.state.withLock { $0.brief = "Mine"; $0.folders = [LinkedFolder(id: "a", name: "a", path: "/nowhere/a"), LinkedFolder(id: "b", name: "b", path: "/nowhere/b")] }
        rig.fill(0..<8)
        await rig.engine.resume()
        await eventually { gate.waiting == 1 }
        var folder = await rig.engine.linkedFolders()[0]
        folder.neverSend = true
        try await rig.engine.updateLinkedFolder(folder)
        try await rig.engine.unlinkFolder("b")
        gate.open()
        await eventually { rig.digest?.text == "D" }
        await rig.settle()
        #expect(rig.ai.count("digest") == 1)
    }

    @Test func aDigestWrittenWithThatBriefIsReplaced() async throws {
        let ai = FakeAI { $0.brief = { _, _ in "SECRET brief" }; $0.digest = { cards, _ in LibraryDigest(text: "SECRET digest", itemIDs: []) } }
        var (rig, folder) = try await withBrief(ai)
        rig.fill(0..<8)
        await rig.settle()
        #expect(rig.digest?.text == "SECRET digest")
        ai.set { $0.digest = { _, _ in LibraryDigest(text: "Clean digest", itemIDs: []) } }
        ai.heard.withLock { $0 = [] }
        folder.neverSend = true
        try await rig.engine.updateLinkedFolder(folder)
        await eventually { rig.digest?.text == "Clean digest" }
        let idea = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(idea) }
        await rig.settle()
        #expect(!ai.heard.withLock { $0.contains { $0.contains("SECRET") } } && ai.count("digest") == 2)
        rig = rig.relaunched(ai: ai)
        await rig.settle()
        #expect(ai.count("digest") == 2)
    }
}

// MARK: - Renamed Files

@Suite(.timeLimit(.minutes(2))) struct RenamedFiles {
    private let old = Date(timeIntervalSince1970: 1_700_000_000)

    private func linked(_ files: [(String, String)]) async throws -> (Rig, URL) {
        let rig = Rig(), root = temporaryFolder()
        for (path, text) in files { try write(text, path, in: root, at: old) }
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.ids.count == files.count }
        await rig.engine.coordinator.scheduler.idle()
        return (rig, root)
    }
    private func id(_ rig: Rig, _ path: String) -> ItemID? { rig.store.ids.first { rig.store.item($0)?.url?.path.hasSuffix("/" + path) == true } }
    private func notes(_ rig: Rig, _ path: String) -> String? { id(rig, path).flatMap { id in rig.store.state.withLock { $0.notes[id] } } }
    private func rescan(_ rig: Rig) async { await rig.engine.rescanLinkedFolders(); await rig.engine.coordinator.scheduler.idle() }

    @Test func keepWhatTheUserWrote() async throws {
        let (rig, root) = try await linked([("draft.md", "Speech words"), ("other.md", "Else")])
        let before = try #require(id(rig, "draft.md"))
        try await rig.engine.saveNotes(before, "My notes")
        try await rig.engine.setTags(before, ["speech"])
        rig.store.put(AIOutput(summary: Summary(tldr: "Paid for")), before)
        let link = try await rig.add("https://example.com/a")
        await eventually { rig.isFinished(link) }
        rig.store.put(AIOutput(summary: Summary(tldr: "s"), relevance: Relevance(level: .some, headline: "h", uses: [.init(text: "u", relatedItemIDs: [before])])), link)
        try FileManager.default.createDirectory(at: root.appending(path: "2026"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root.appending(path: "draft.md"), to: root.appending(path: "2026/final.md"))
        await rescan(rig)
        let after = try #require(id(rig, "2026/final.md"))
        #expect(after != before && rig.store.item(before) == nil)
        #expect(notes(rig, "2026/final.md") == "My notes" && rig.store.state.withLock { $0.users[after]?.tags } == ["speech"])
        #expect(rig.store.ai(after).summary?.tldr == "Paid for")
        #expect(rig.store.ai(link).relevance?.uses.first?.relatedItemIDs == [after])
        let log = rig.store.state.withLock { $0.log }
        #expect(try #require(log.firstIndex(of: "carryOver \(before)")) < #require(log.lastIndex(of: "delete")))
        #expect(notes(rig, "other.md") == nil)
    }

    @Test func recognisedByContentWhenTheDateChanged() async throws {
        let (rig, root) = try await linked([("a.md", "The very same words"), ("b.md", "Something else")])
        try await rig.engine.saveNotes(try #require(id(rig, "a.md")), "My notes")
        try FileManager.default.removeItem(at: root.appending(path: "a.md"))
        try write("The very same words", "moved/c.md", in: root)
        try write("New words", "d.md", in: root)
        await rescan(rig)
        #expect(notes(rig, "moved/c.md") == "My notes" && notes(rig, "d.md") == nil && id(rig, "a.md") == nil)
    }

    @Test func copiesTakeNothing() async throws {
        let (rig, root) = try await linked([("a.md", "Same")])
        try await rig.engine.saveNotes(try #require(id(rig, "a.md")), "My notes")
        try FileManager.default.copyItem(at: root.appending(path: "a.md"), to: root.appending(path: "a copy.md"))
        await rescan(rig)
        #expect(rig.store.ids.count == 2 && notes(rig, "a.md") == "My notes" && notes(rig, "a copy.md") == nil)
        try FileManager.default.removeItem(at: root.appending(path: "a.md"))
        await rescan(rig)
        #expect(rig.store.ids.count == 1 && notes(rig, "a copy.md") == nil)
    }

    @Test func movedAndCopiedAtOnce() async throws {
        let (rig, root) = try await linked([("x/a.md", "Same"), ("y/a.md", "Same")])
        try await rig.engine.saveNotes(try #require(id(rig, "x/a.md")), "Notes of x")
        try await rig.engine.saveNotes(try #require(id(rig, "y/a.md")), "Notes of y")
        try FileManager.default.moveItem(at: root.appending(path: "x"), to: root.appending(path: "z"))
        try FileManager.default.copyItem(at: root.appending(path: "z/a.md"), to: root.appending(path: "a copy.md"))
        await rescan(rig)
        #expect(notes(rig, "z/a.md") == "Notes of x" && notes(rig, "y/a.md") == "Notes of y" && notes(rig, "a copy.md") == nil)
    }

    @Test func pairing() {
        let one = Fingerprint(bytes: 1, seconds: 1), two = Fingerprint(bytes: 2, seconds: 1)
        func place(_ path: String, _ fingerprint: Fingerprint) -> FolderScan.Place { .init(id: path, path: path, fingerprint: fingerprint) }
        #expect(FolderScan.pairs([place("/a/x.md", one)], [place("/a/b.md", one), place("/z/x.md", one)]) == ["/z/x.md": "/a/x.md"])
        #expect(FolderScan.pairs([place("/a/x.md", one), place("/a/y.md", one)], [place("/b/y.md", one)]) == ["/b/y.md": "/a/y.md"])
        #expect(FolderScan.pairs([place("/a/x.md", one)], [place("/a/y.md", two)]).isEmpty)
        #expect(FolderScan.pairs([place("/a/1.md", one), place("/a/2.md", one)], [place("/a/3.md", one), place("/a/4.md", one)]) == ["/a/3.md": "/a/1.md", "/a/4.md": "/a/2.md"])
    }

    @Test func renamedNextToALockedFolder() async throws {
        let (rig, root) = try await linked([("a.md", "Same"), ("locked/b.md", "Other")])
        try await rig.engine.saveNotes(try #require(id(rig, "a.md")), "My notes")
        try FileManager.default.moveItem(at: root.appending(path: "a.md"), to: root.appending(path: "c.md"))
        let locked = root.appending(path: "locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        await rescan(rig)
        #expect(notes(rig, "c.md") == "My notes" && id(rig, "a.md") == nil && id(rig, "locked/b.md") != nil)
    }

    @Test func interruptedHalfway() async throws {
        let (rig, root) = try await linked([("a.md", "Same")])
        try await rig.engine.saveNotes(try #require(id(rig, "a.md")), "My notes")
        try FileManager.default.moveItem(at: root.appending(path: "a.md"), to: root.appending(path: "b.md"))
        rig.store.state.withLock { $0.failing = ["saveText"] }
        await rescan(rig)
        #expect(rig.store.ids.count == 2)
        let next = rig.relaunched()
        next.store.state.withLock { $0.failing = [] }
        await next.engine.resume()
        await next.engine.coordinator.scheduler.idle()
        #expect(next.store.ids.count == 1 && notes(next, "b.md") == "My notes")
    }
}
#endif

// MARK: - Paid Once

@Suite(.timeLimit(.minutes(2))) struct PaidOnce {
    @Test func aDigestThatFailedForGood() async throws {
        let ai = FakeAI { $0.digest = { _, _ in throw AppFailure(.refused, "No") } }
        var rig = Rig(ai: ai)
        rig.fill(0..<12)
        await rig.settle()
        for _ in 0..<3 { rig = rig.relaunched(ai: ai); await rig.settle() }
        #expect(ai.count("digest") == 1)
        rig.fill(12..<21)
        await rig.settle()
        #expect(ai.count("digest") == 1)
        rig.fill(21..<22)
        await rig.settle()
        #expect(ai.count("digest") == 2)
        rig = rig.relaunched(ai: ai)
        await rig.settle()
        #expect(ai.count("digest") == 2)
        ai.model.withLock { $0 = "another" }
        await rig.settle()
        #expect(ai.count("digest") == 3)
    }

    @Test func aDigestThatWaits() async throws {
        let ai = FakeAI { $0.digest = { _, _ in throw AppFailure(.quota, "No credit") } }
        var rig = Rig(ai: ai)
        rig.fill(0..<8)
        await rig.settle()
        rig = rig.relaunched(ai: ai)
        await rig.settle()
        #expect(ai.count("digest") == 1)
        try await rig.engine.setKey("sk", for: .anthropic)
        await eventually { ai.count("digest") == 2 }
    }

    @Test func deletedItemsAreForgottenByTheDigest() async throws {
        let rig = Rig(), sizes = Mutex<[Int]>([])
        rig.ai.set {
            $0.contextTokens = 1000 // force multi-batch updates
            $0.digest = { cards, _ in sizes.withLock { $0.append(cards.count) }; return LibraryDigest(text: "D", itemIDs: []) }
        }
        let ids = rig.fill(0..<30)
        await rig.settle()
        sizes.withLock { $0 = [] }
        for id in ids[0..<5] { try await rig.engine.delete(id) }
        let new = rig.fill(30..<35)
        await rig.settle()
        #expect(sizes.withLock { $0 } == [5] && rig.digest.map { Set($0.itemIDs) } == Set(ids[5...] + new))
        for number in 35..<40 { rig.fill(number..<number + 1); await rig.settle() }
        #expect(sizes.withLock { $0 } == [5])
        // Hold the queue busy so the digest runs once after all 10 deletions.
        let busy = Gate()
        await rig.engine.coordinator.scheduler.submit("busy", level: .low, date: .now) { await busy.wait() }
        for id in ids[5..<15] { try await rig.engine.delete(id) }
        busy.open()
        await rig.settle()
        #expect(Set(rig.digest?.itemIDs ?? []) == rig.store.ids)
        let calls = sizes.withLock { $0.count }
        for number in 40..<44 { rig.fill(number..<number + 1); await rig.settle() }
        #expect(sizes.withLock { $0.count } == calls)
    }

    @Test(arguments: ["updateAI", "updateItem"]) func aSummaryThatIsBeingSaved(at step: String) async throws {
        let rig = Rig(), isIn = Mutex(false)
        rig.ai.set { $0.summarize = { _, _, _ in isIn.withLock { $0 = true }; return Summary(tldr: "Paid for") } }
        rig.store.hook.withLock { $0 = { name in
            guard name == step, isIn.withLock({ let now = $0; if now { $0 = false }; return now }) else { return }
            rig.engine.pauseAll()
            await quiet(60)
        } }
        try await rig.add("https://example.com/a")
        let id = try #require(rig.store.ids.first)
        await eventually { rig.store.ai(id).summary != nil && rig.store.status(id)[.summary] == .done }
        await rig.engine.resume()
        await eventually { rig.isFinished(id) }
        #expect(rig.ai.count("summarize") == 1)
    }

    @Test func checkingAKeyDoesNotStoreIt() async throws {
        let rig = Rig()
        try await rig.engine.checkKey(" new ", for: .gemini)
        #expect(rig.ai.count("check new") == 1 && !rig.engine.hasKey(.gemini))
    }

    @Test func deletedItemsAreNotCited() async throws {
        let rig = Rig()
        let page = try await rig.add("https://example.com/page")
        await eventually { rig.isFinished(page) }
        let idea = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(idea) }
        #expect(rig.store.idea(idea)?.drafts.last?.references.map(\.id).contains(page) == true)
        try await rig.engine.delete(page)
        try await rig.engine.addToIdea(idea, .text("More"))
        await eventually { rig.isFinished(idea) && rig.store.idea(idea)?.drafts.count == 2 }
        #expect(rig.store.idea(idea)?.drafts.last?.references.map(\.id) == ["arxiv-2101.00001"])
    }
}
