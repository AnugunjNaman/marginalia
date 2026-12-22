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

@Suite(.timeLimit(.minutes(2))) struct Research {
    private func note(_ text: String, _ name: String = "My notes.md") throws -> URL {
        let folder = temporaryFolder()
        try write(text, name, in: folder)
        return folder.appending(path: name)
    }

    @Test func filesAreCopiedAndRead() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "Work" }
        let file = try note("Speech and control")
        let result = try await rig.engine.add(.files([file]))[0]
        #expect(result.category == .research && !result.existed && FileManager.default.fileExists(atPath: file.path))
        await eventually { rig.isFinished(result.id) }
        let item = try #require(rig.store.item(result.id))
        #expect(item.title == "My notes" && item.attachments.map(\.fileName) == ["My notes.md"] && item.attachments.first?.kind == .document)
        #expect(Set(item.stages.keys) == [.text] && rig.ai.calls.withLock { $0 }.isEmpty)
        #expect(try await rig.engine.add(.files([try note("Speech and control", "copy.md")])) == [AddResult(id: result.id, category: .research, existed: true)])
        try await rig.engine.redo(result.id, from: .summary)
        await eventually { rig.isFinished(result.id) && rig.ai.count("summarize") == 1 }
        #expect(rig.ai.count("relevance") == 0)
        await #expect(throws: AppFailure.self) { try await rig.engine.add(.files([try note("x", "photo.heic")])) }
        #expect(rig.store.ids.count == 1)
    }

    @Test func editedPromptsReachTheAI() async throws {
        let rig = Rig()
        try await rig.engine.setPrompt("  Mention the robot. ", for: .paper)
        #expect(try await rig.engine.prompts().filter(\.isCustom).map(\.text) == ["Mention the robot."])
        rig.store.state.withLock { $0.prompts = [.article: "From the iPhone"] }
        let id = try await rig.engine.add(.link("https://arxiv.org/abs/1706.03762"))[0].id
        await eventually { rig.isFinished(id) }
        #expect(rig.ai.prompts.withLock { $0 } == [.article: "From the iPhone"])
        try await rig.engine.setPrompt("Default", for: .idea)
        try await rig.engine.setPrompt(" \n", for: .article)
        #expect(rig.store.state.withLock { $0.prompts }.isEmpty)
    }

    @Test func resumesAnImportAfterKill() async throws {
        let gate = Gate()
        let rig = Rig(sources: FakeSources { $0.file = { _ in await gate.wait(); throw CancellationError() } })
        let id = try await rig.engine.add(.files([try note("Words")]))[0].id
        await eventually { gate.waiting == 1 }
        let next = rig.relaunched()
        await next.engine.resume()
        await eventually { next.isFinished(id) }
        #expect(next.store.state.withLock { $0.texts[id]?.markdown } == "Words")
        gate.open()
    }

    @Test func writesTheFirstBriefOnce() async throws {
        let rig = Rig()
        _ = try await rig.engine.add(.files([try note("One", "1.md"), try note("Two", "2.md"), try note("Three", "3.md")]))
        await eventually { rig.store.state.withLock { $0.brief } == "## Written brief" }
        #expect(rig.ai.count("brief") == 1)
        try await rig.engine.saveBrief("")
        _ = try await rig.engine.add(.files([try note("Four", "4.md")]))
        await eventually { rig.store.ids.allSatisfy(rig.isFinished) }
        await quiet()
        #expect(rig.ai.count("brief") == 1 && rig.store.state.withLock { $0.brief } == "")
    }

    @Test func firstBriefWaitsForAKey() async throws {
        let rig = Rig()
        rig.ai.keys.withLock { $0 = [] }
        _ = try await rig.engine.add(.files([try note("One")]))
        await eventually { rig.store.ids.allSatisfy(rig.isFinished) }
        await quiet()
        #expect(rig.ai.count("brief") == 0)
        let next = rig.relaunched()
        try await next.engine.setKey("sk", for: .gemini)
        await eventually { next.store.state.withLock { $0.brief } == "## Written brief" }
    }

    @Test func neverReplacesWhatTheUserWrote() async throws {
        let gate = Gate()
        let rig = Rig(ai: FakeAI { $0.brief = { _, _ in await gate.wait(); return "AI" } })
        _ = try await rig.engine.add(.files([try note("One")]))
        await eventually { gate.waiting == 1 }
        try await rig.engine.saveBrief("Mine")
        gate.open()
        await quiet()
        #expect(rig.store.state.withLock { $0.brief } == "Mine")
        #expect(try await rig.engine.rewriteBrief() == "AI")
        #expect(rig.store.state.withLock { $0.brief } == "AI" && rig.ai.heard.withLock { $0.contains("Mine") })
        await #expect(throws: AppFailure.self) { try await Rig().engine.rewriteBrief() }
    }

    @Test func refreshesOutdatedRelevance() async throws {
        let rig = Rig()
        rig.store.state.withLock { $0.brief = "Old" }
        for i in 1...4 { try await rig.add("https://example.com/\(i)") }
        await eventually { rig.store.ids.allSatisfy(rig.isFinished) }
        #expect(try await rig.engine.outdatedRelevanceCount() == 0)
        try await rig.engine.saveBrief("New")
        #expect(try await rig.engine.outdatedRelevanceCount() == 4)
        let calls = Mutex(0)
        rig.ai.set { $0.relevance = { title, _ in
            if calls.withLock({ $0 += 1; return $0 }) == 2 { throw AppFailure(.quota, "No credit") }
            return Relevance(level: .strong, headline: title)
        } }
        await #expect(throws: AppFailure(.quota, "No credit")) { try await rig.engine.refreshOutdatedRelevance() }
        #expect(calls.withLock { $0 } == 2)
        #expect(try await rig.engine.outdatedRelevanceCount() == 3)
        #expect(rig.store.ids.allSatisfy { rig.isFinished($0) && rig.store.ai($0).relevance != nil })
        async let one: Void = rig.engine.refreshOutdatedRelevance()
        async let two: Void = rig.engine.refreshOutdatedRelevance()
        _ = try await (one, two)
        #expect(try await rig.engine.outdatedRelevanceCount() == 0)
        #expect(calls.withLock { $0 } == 5 && rig.ai.count("summarize") == 4)
    }

    @Test func relevanceSkippedForLackOfABriefCounts() async throws {
        let rig = Rig()
        let id = try await rig.add("https://example.com/1")
        await eventually { rig.isFinished(id) }
        #expect(try await rig.engine.outdatedRelevanceCount() == 0)
        try await rig.engine.saveBrief("Work")
        #expect(try await rig.engine.outdatedRelevanceCount() == 1)
        try await rig.engine.refreshOutdatedRelevance()
        #expect(rig.store.status(id)[.relevance] == .done)
    }

    @Test func privateFoldersNeverReachTheAI() async throws {
        let rig = Rig()
        rig.store.state.withLock {
            $0.brief = "Work"
            $0.folders = [LinkedFolder(id: "private", name: "p", path: "/nowhere/p", neverSend: true), LinkedFolder(id: "open", name: "o", path: "/nowhere/o")]
            for (id, folder) in [("research-secret", "private"), ("research-stranger", "unknown"), ("research-open", "open")] {
                $0.texts[id] = SourceText(markdown: folder == "open" ? "OPEN words" : "SECRET words of \(id)", kind: .importedFile)
                $0.users[id] = UserFields(tags: [folder == "open" ? "opentag" : "SECRET tag"])
            }
        }
        for (id, folder) in [("research-secret", "private"), ("research-stranger", "unknown"), ("research-open", "open")] {
            rig.store.put(Item(id: id, category: .research, title: folder == "open" ? "OPEN title" : "SECRET title", addedAt: rig.time.now, stages: [.text: .init(.done)], linkedFolderID: folder))
        }
        let queued = Item(id: "research-queued", category: .research, title: "SECRET queued", addedAt: rig.time.now, stages: [.text: .init(.done), .summary: .init(.pending)], linkedFolderID: "private")
        rig.store.state.withLock { $0.texts[queued.id] = SourceText(markdown: "SECRET text", kind: .importedFile) }
        rig.store.put(queued)
        await rig.engine.resume()
        await eventually { rig.store.status(queued.id)[.summary] == .skipped }

        let link = try await rig.add("https://example.com/1")
        await eventually { rig.isFinished(link) }
        let idea = try await rig.engine.add(.idea("An idea")).first!.id
        await eventually { rig.isFinished(idea) }
        _ = try await rig.engine.rewriteBrief()
        await #expect(throws: AppFailure.self) { try await rig.engine.redo("research-secret", from: .summary) }
        rig.store.state.withLock { $0.terms = ["RoPE", "SECRET term", "OPEN"] }
        try await rig.engine.addToIdea(idea, .recording(try makeFile("a", "m4a"), duration: 1))
        await eventually { rig.isFinished(idea) && rig.store.idea(idea)?.drafts.count == 2 }
        let heard = rig.ai.heard.withLock { $0 }
        #expect(!heard.contains { $0.contains("SECRET") })
        #expect(heard.contains { $0.contains("OPEN words") } && heard.contains("opentag") && heard.contains("OPEN"))
        #expect(rig.store.idea(idea)?.drafts.last?.references.contains { $0.id == "research-secret" } == false)
        #expect(["summarize", "relevance", "brief", "queries", "draft", "transcribe"].allSatisfy { rig.ai.count($0) > 0 })
    }
}

#if os(macOS)
@Suite(.timeLimit(.minutes(2))) struct Folders {
    private let old = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func scanPicksPapersAndNotes() async throws {
        let root = temporaryFolder()
        try write("n", "notes.md", in: root)
        try write("x", "code.swift", in: root)
        try write("x", ".hidden/a.md", in: root)
        try write("x", "node_modules/pkg/readme.md", in: root)
        try write("x", "build/out.txt", in: root)
        try write("x", "Thing.app/Contents/info.txt", in: root)
        try write("", "empty.md", in: root)
        try write("% \\documentclass{article}\n\\documentclass[11pt]{article}\n\\input{sections/intro}", "paper/main.tex", in: root, at: old)
        try write("intro", "paper/sections/intro.tex", in: root, at: old)
        try write("x", "paper/main.pdf", in: root)
        try write("x", "paper/figures/plot.pdf", in: root)
        try write("x", "paper/related/other.pdf", in: root)
        try write("x", "paper/refs.bib", in: root)
        try write("loose", "loose/only.tex", in: root)
        try write("\\documentclass{standalone}", "loose/figure.tex", in: root)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link.md"), withDestinationURL: root.appending(path: "notes.md"))
        let scan = try #require(await FolderScan.list(root))
        #expect(scan.isComplete)
        #expect(scan.files.map(\.path) == ["loose/figure.tex", "loose/only.tex", "notes.md", "paper/main.tex", "paper/refs.bib", "paper/related/other.pdf"])
        let before = scan.files.first { $0.path == "paper/main.tex" }!.fingerprint
        try write("longer intro", "paper/sections/intro.tex", in: root)
        let after = try #require(await FolderScan.list(root, mainTex: scan.mainTex)).files.first { $0.path == "paper/main.tex" }!.fingerprint
        #expect(before != after && before.seconds == 1_700_000_000)
        #expect(await FolderScan.list(root.appending(path: "missing")) == nil)
    }

    @Test func followsAFolder() async throws {
        let rig = Rig()
        let root = temporaryFolder()
        try write("one", "one.md", in: root, at: old)
        try write("two", "sub/two.txt", in: root, at: old)
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.ids.count == 2 && rig.store.ids.allSatisfy(rig.isFinished) }
        let folder = try #require(await rig.engine.linkedFolders().first)
        await eventually { rig.store.state.withLock { $0.folders.first?.lastIndexed } != nil }
        #expect(folder.fileCount == 2)
        let items = rig.store.ids.compactMap(rig.store.item)
        #expect(items.allSatisfy { $0.linkedFolderID == folder.id && $0.publishedAt == old && $0.siteName == folder.name })
        let one = try #require(items.first { $0.title == "one" })
        #expect(try await rig.engine.fileURL(one.id, "one.md").resolvingSymlinksInPath().path == root.appending(path: "one.md").resolvingSymlinksInPath().path)
        #expect(!FileManager.default.fileExists(atPath: rig.store.folder.appending(path: one.id + "|one.md").path))

        await rig.engine.resume()
        await rig.engine.coordinator.scheduler.idle()
        let next = rig.relaunched()
        await next.engine.resume()
        await next.engine.coordinator.scheduler.idle()
        #expect(rig.sources.count("file") == 2 && next.sources.count("file") == 0)

        try write("one, longer", "one.md", in: root)
        try FileManager.default.removeItem(at: root.appending(path: "sub/two.txt"))
        try write("three", "three.md", in: root)
        await next.engine.rescanLinkedFolders()
        await eventually { Set(next.store.ids.compactMap { next.store.item($0)?.title }) == ["one", "three"] }
        await next.engine.coordinator.scheduler.idle()
        #expect(next.sources.count("file") == 2 && next.store.state.withLock { $0.texts[one.id]?.markdown } == "one, longer")
        #expect(await next.engine.linkedFolders().first?.fileCount == 2)

        await #expect(throws: AppFailure.self) { try await next.engine.delete(one.id) }
        await #expect(throws: AppFailure.self) { try await next.engine.linkFolder(root) }
        await #expect(throws: AppFailure.self) { try await next.engine.linkFolder(root.appending(path: "sub")) }

        let away = root.deletingLastPathComponent().appending(path: UUID().uuidString)
        try FileManager.default.moveItem(at: root, to: away)
        await next.engine.resume()
        await next.engine.coordinator.scheduler.idle()
        #expect(next.store.ids.count == 2)

        try await next.engine.unlinkFolder(folder.id)
        #expect(next.store.ids.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: away.path).sorted() == ["one.md", "sub", "three.md"])
    }

    @Test func unreadableFilesAreListedOnce() async throws {
        let rig = Rig(sources: FakeSources { $0.file = { _ in throw AppFailure(.unreadable, "Scanned") } })
        let root = temporaryFolder()
        try write("x", "scan.pdf", in: root)
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.ids.count == 1 && rig.store.ids.allSatisfy { rig.store.status($0)[.text] == .skipped } }
        await rig.engine.resume()
        await rig.engine.coordinator.scheduler.idle()
        #expect(rig.sources.count("file") == 1)
        try await rig.engine.redo(rig.store.ids.first!, from: .text)
        await eventually { rig.sources.count("file") == 2 }
    }

    @Test func filesWithoutATitleAreNamedAfterTheirFolder() async throws {
        let rig = Rig(sources: FakeSources { $0.file = { url in
            let stem = url.deletingPathExtension().lastPathComponent
            return SourceText(markdown: "x", kind: .importedFile, metadata: SourceMetadata(title: stem == "titled" ? "A real title" : stem))
        } })
        let root = temporaryFolder()
        try write("\\documentclass{article}", "dialect/main.tex", in: root)
        try write("x", "titled.md", in: root)
        try write("x", "speech.md", in: root)
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.ids.count == 3 && rig.store.ids.allSatisfy { rig.store.item($0)?.attachments.isEmpty == false } }
        #expect(Set(rig.store.ids.compactMap { rig.store.item($0)?.title }) == ["dialect: main", "A real title", "speech"])
    }

    @Test func unlinkingDuringTheScan() async throws {
        let root = temporaryFolder()
        for i in 0..<60 { try write("\(i)", "\(i).md", in: root) }
        for _ in 0..<5 {
            let rig = Rig()
            try await rig.engine.linkFolder(root)
            try await Task.sleep(for: .milliseconds(Int.random(in: 1...40)))
            try await rig.engine.unlinkFolder(await rig.engine.linkedFolders()[0].id)
            await quiet(60)
            #expect(rig.store.ids.isEmpty && rig.store.state.withLock { $0.ghosts }.isEmpty)
        }
    }

    @Test func tooManyFiles() async throws {
        let rig = Rig()
        let root = temporaryFolder()
        for i in 0..<(FolderScan.maxFiles + 3) { FileManager.default.createFile(atPath: root.appending(path: "\(i).md").path, contents: Data("n".utf8)) }
        do { try await rig.engine.linkFolder(root); Issue.record("No message") } catch {
            #expect((error as? AppFailure)?.message.contains("first 5,000") == true)
        }
        #expect(await rig.engine.linkedFolders().count == 1)
        try await rig.engine.unlinkFolder(await rig.engine.linkedFolders()[0].id)
        try FileManager.default.removeItem(at: root)
    }

    @Test func refusesTheLibraryItself() async throws {
        let rig = Rig()
        let root = temporaryFolder()
        try write("{}", "Research/.marginalia/settings.json", in: root)
        try write("a", "Research/arXiv/source.md", in: root)
        try write("b", "b.md", in: root)
        await #expect(throws: AppFailure.self) { try await rig.engine.linkFolder(root.appending(path: "Research/arXiv")) }
        try await rig.engine.linkFolder(root)
        await eventually { rig.store.ids.count == 1 }
        await rig.engine.coordinator.scheduler.idle()
        #expect(rig.store.ids.count == 1)
    }
}
#endif
