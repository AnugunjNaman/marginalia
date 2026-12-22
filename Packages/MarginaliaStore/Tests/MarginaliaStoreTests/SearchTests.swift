import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaStore

@Suite struct Searching {
    static let paragraph = "Rotary embeddings turn each pair of coordinates by an angle that grows with the position of the word in the sentence. "

    @Test func findsWordsEverywhereAndRanksTitlesFirst() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.create(.paper("1", title: "Naïve Bayes Revisited"))
            try await store.create(.paper("2", title: "Something Else"))
            try await store.saveText("arxiv-2", SourceText(markdown: "Long text. We compare with a naive approach called GPT-4 here.", kind: .pdfText))
            try await store.updateIdea("arxiv-2") { $0.entries.append(.init(text: "maybe combine quokkas with routing")) }
            #expect(try await store.search("naive", limit: 10).map(\.id) == ["arxiv-1", "arxiv-2"])
            #expect(try await store.search("NAÏVE", limit: 10).count == 2)
            #expect(try await store.search("quok", limit: 10).map(\.id) == ["arxiv-2"])
            #expect(try await store.search("quok ", limit: 10).isEmpty)
            #expect(try await store.search("vaswani revis", limit: 10).first?.id == "arxiv-1")
            #expect(try await store.search("1706.03762", limit: 10).isEmpty)
            #expect(try await store.search("quokkas gpt-4", limit: 10).first?.excerpt.contains("**quokkas**") == true)
            #expect(try await store.search("compare approaches", limit: 1).first?.excerpt.contains("**compare**") == true)
            #expect(try await store.search("\"naive approach\"", limit: 10).map(\.id) == ["arxiv-2"])
            try await store.saveText("arxiv-2", SourceText(markdown: "Replaced.", kind: .pdfText))
            #expect(try await store.search("compare", limit: 10).isEmpty)
        }
    }

    @Test(arguments: ["\"", "\"\"", "\"open", "AND", "OR NOT", "NEAR(a b)", "title:x", "*", "a*", "(", ")", "{x} : y", "-", "^a", "'; DROP TABLE item; --", "a\0b", "+++", "🤖", "\\", "C++ (a OR", "col : \"", "%", ""])
    func strangeQueriesAreSafe(_ query: String) async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.create(.paper(title: "A and b or not near title x col y"))
            _ = try await store.search(query, limit: 5)
            _ = try await store.passages(for: query, in: Set(Category.allCases), excluding: [], limit: 5)
            #expect(try await store.rows(.all).count == 1)
        }
    }

    @Test func meaningAddsItemsWithoutTheWords() async throws {
        try await withFixture { f in
            let store = try f.store()
            for i in 0..<30 { try await store.create(.paper("\(i)", title: "Paper \(i)")); try await store.updateAI("arxiv-\(i)") { $0.summary = Summary(tldr: "Topic\(i) about subject\(i) and field\(i).") } }
            try await store.updateAI("arxiv-7") { $0.summary = Summary(tldr: "Inexpensive image synthesis.") }
            await store.meaning.settle()
            _ = await store.meaning.closest(to: "warm up", within: nil, limit: 1)
            let hits = try await store.search("cheap pictures", limit: 5)
            #expect(hits.first?.id == "arxiv-7" && hits.first?.excerpt == "Inexpensive image synthesis.")
            #expect(try await store.search("zzqx", limit: 5).isEmpty)
            #expect(try store.index.readNow { try Int.fetchOne($0, sql: "SELECT count(*) FROM item WHERE meaning IS NOT embedded") } == 0)
            await store.meaning.releaseEverything()
            #expect(try await store.passages(for: "low-cost photo", in: [.arxiv], excluding: [], limit: 1).map(\.itemID) == ["arxiv-7"])
        }
    }

    @Test(arguments: [1, 2, 12]) func smallLibrariesGetNoUnrelatedResults(_ count: Int) async throws {
        try await withFixture { f in
            let store = try f.store()
            for i in 0..<count { try await store.create(.paper("\(i)")) }
            try await store.saveNotes("arxiv-0", "typed in another editor")
            await store.meaning.settle()
            _ = await store.meaning.closest(to: "warm up", within: nil, limit: 1)
            #expect(try await store.search("another editor", limit: 20).map(\.id) == ["arxiv-0"])
            #expect(try await store.search("sourdough bread recipe", limit: 20).isEmpty)
            let passages = try await store.passages(for: "recurrent models", in: [.arxiv], excluding: [], limit: 5)
            #expect(!passages.isEmpty)
        }
    }

    @Test func worksWithoutAModel() async throws {
        try await withFixture { f in
            let store = try f.store { $0.embedder = { nil } }
            try await store.create(.paper())
            await store.meaning.settle()
            #expect(try await store.search("attention need", limit: 5).count == 1)
            #expect(try await store.passages(for: "recurrent sequence models", in: [.arxiv], excluding: [], limit: 5).count == 1)
        }
    }

    @Test func privateFoldersStayOutOfAIRequests() async throws {
        try await withFixture { f in
            let store = try f.store()
            let open = LinkedFolder(id: "open", name: "Papers", path: "/p"), secret = LinkedFolder(id: "secret", name: "Reviews", path: "/r", neverSend: true)
            try await store.setLinkedFolders([open, secret])
            for (id, folder) in [("own", nil), ("open", "open"), ("secret", "secret"), ("orphan", "unknown")] as [(String, String?)] {
                try await store.create(Item(id: id, category: .research, title: "Draft \(id)", linkedFolderID: folder))
                try await store.saveText(id, SourceText(markdown: "Copy \(id). " + String(repeating: Self.paragraph, count: 6), kind: .importedFile))
                try await store.updateAI(id) { $0.summary = Summary(tldr: "Rotary thing", keyTerms: ["term-" + id]) }
            }
            await store.meaning.settle()
            #expect(Set(try await store.search("rotary", limit: 10).map(\.id)) == ["own", "open", "secret", "orphan"])
            let passages = try await store.passages(for: "rotary embeddings angle position", in: [.research], excluding: [], limit: 20)
            #expect(Set(passages.map(\.itemID)) == ["own", "open"])
            #expect(Set(try await store.keyTerms(limit: 10)) == ["term-own", "term-open"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.appending(path: "My Research").path) == ["own"])
            try await store.setLinkedFolders([open, LinkedFolder(id: "secret", name: "Reviews", path: "/r", neverSend: false)])
            #expect(try await store.passages(for: "rotary", in: [.research], excluding: ["own"], limit: 20).map(\.itemID).contains("secret"))
            try await store.setLinkedFolders([open])
            #expect(await !store.exists("secret"))
            #expect(await store.exists("orphan"))
            let again = try f.store()
            try await again.refresh()
            #expect(try await again.rows(.category(.research)).count == 3)
            #expect(await again.linkedFolders().map(\.id) == ["open"])
        }
    }

    @Test func passagesAreWholeParagraphsFromSeveralItems() async throws {
        try await withFixture { f in
            let store = try f.store()
            for i in 0..<6 {
                try await store.create(.paper("\(i)", title: "Paper \(i)"))
                let sections = (0..<12).map { "## Section \($0)\n\nPart\(i)x\($0). " + String(repeating: Self.paragraph, count: 5) }
                try await store.saveText("arxiv-\(i)", SourceText(markdown: sections.joined(separator: "\n\n"), kind: .arxivHTML))
            }
            let passages = try await store.passages(for: "rotary coordinates and the angle of a position", in: [.arxiv], excluding: ["arxiv-0"], limit: 8)
            #expect(passages.count == 8 && Set(passages.map(\.itemID)).count >= 4 && !passages.contains { $0.itemID == "arxiv-0" })
            for passage in passages { #expect((80...260).contains(Chunker.count(passage.text)), "\(Chunker.count(passage.text)) words") }
            #expect(try await store.passages(for: "rotary", in: [.ideas], excluding: [], limit: 8).isEmpty)
        }
    }

    @Test func excerpts() {
        let units = Query("Attention heads").units
        #expect(Excerpt.make("Intro here. The **attention** of many Heads matters.", units) == "The **attention** of many **Heads** matters.")
        #expect(Excerpt.make("Überraschung naïve", Query("naive").units) == "Überraschung **naïve**")
        #expect(Excerpt.make("nothing", units) == nil)
        #expect(Excerpt.make(String(repeating: "filler words ", count: 5000) + "one attention head", units)?.contains("**attention**") == true)
        #expect(Excerpt.make("inattention only", Query("attention").units) == nil)
    }

    @Test func realModel() async throws {
        let clock = ContinuousClock(), start = clock.now
        guard let model = ContextualEmbedder() else { return }
        print("model ready after", clock.now - start)
        defer { print("whole model test", clock.now - start) }
        let query = try #require(try model.embed("training with less memory on a graphics card"))
        let near = try #require(try model.embed("We reduce the GPU memory needed to train large networks.")), far = try #require(try model.embed("The recipe needs two eggs, flour and a warm oven."))
        var vectors = Vectors(dimension: model.dimension)
        vectors.append(item: 1, hash: 1, data: Vectors.pack(near)); vectors.append(item: 2, hash: 2, data: Vectors.pack(far))
        let scores = vectors.scores(query)
        #expect(scores[0] > scores[1])
        #expect(try model.embed("") == nil)
        #expect(try model.embed(String(repeating: "attention is all you need ", count: 400)) != nil)
    }
}

@Suite struct Pieces {
    let spot = Spot(id: "arxiv-1706.03762", category: .arxiv)

    @Test func fileNames() {
        #expect(Layout.fileName("a/b:c.pdf") == "a b c.pdf")
        #expect(Layout.fileName("...hidden.pdf") == "hidden.pdf")
        #expect(Layout.fileName("  ") == "File" && Layout.fileName(".pdf") == "pdf" && Layout.fileName("Notes.MD") == "Notes (file).MD")
        #expect(Layout.fileName(String(repeating: "é", count: 400) + ".pdf").utf8.count <= 180)
        #expect(Layout.fileName(String(repeating: "x", count: 400) + ".pdf").hasSuffix("x.pdf"))
        #expect(Layout.original(ofDuplicate: "arxiv-1706.03762 2") == "arxiv-1706.03762" && Layout.original(ofDuplicate: "notes 3.md") == "notes.md")
        #expect(Layout.original(ofDuplicate: "notes.md") == nil)
    }

    @Test func mergingGivesTheSameResultOnBothDevices() throws {
        var a = Item.paper(), b = Item.paper()
        a.stages = [.metadata: StageState(.done, at: nil), .text: StageState(.running, at: nil)]; a.attachments = [Attachment(kind: .pdf, fileName: "a.pdf", bytes: 1)]
        b.stages = [.metadata: StageState(.done, at: nil), .text: StageState(.done, at: nil), .summary: StageState(.done, at: nil)]; b.abstract = nil; b.addedAt = .distantPast
        let merged = Merge.item(a, b)
        #expect(merged == Merge.item(b, a) && merged.stages[.text]?.status == .done && merged.abstract == a.abstract && merged.attachments.count == 1 && merged.addedAt == .distantPast)

        let full = AIOutput(summary: .transformer), thin = AIOutput(summary: Summary(tldr: "x"), relevance: Relevance(level: .some, headline: "h"))
        #expect(Merge.ai(full, thin) == Merge.ai(thin, full) && Merge.ai(full, thin).summary == .transformer && Merge.ai(full, thin).relevance?.headline == "h")

        let day = Date(timeIntervalSince1970: 86_400)
        let old = UserFields(titleOverride: "T", tags: ["LLM"], projects: ["p"], updatedAt: .distantPast), new = UserFields(tags: ["llm", "vision"], projects: ["q"], updatedAt: day)
        #expect(Merge.user(old, new) == Merge.user(new, old))
        #expect(Merge.user(old, new) == UserFields(titleOverride: "T", tags: ["llm", "vision"], projects: ["q", "p"], updatedAt: day))
        #expect(Merge.user(UserFields(updatedAt: day), UserFields(updatedAt: .distantPast)).tags == nil)

        let x = Idea(entries: [.init(id: "1", createdAt: day, audioFile: "a.m4a"), .init(id: "2", createdAt: day, text: "two")], drafts: [IdeaDraft(id: "d", createdAt: day, title: "t", pitch: "p")])
        let y = Idea(entries: [.init(id: "1", createdAt: day, text: "transcribed"), .init(id: "0", createdAt: .distantPast, text: "zero")])
        #expect(Merge.idea(x, y) == Merge.idea(y, x))
        #expect(Merge.idea(x, y).entries.map(\.text) == ["zero", "transcribed", "two"] && Merge.idea(x, y).entries[1].audioFile == "a.m4a" && Merge.idea(x, y).drafts.count == 1)
    }

    @Test func mergingNotesLosesNothing() {
        let a = "# Notes\n\nShared line\n\nOnly in A\n", b = "# Notes\n\nShared line\n\nOnly in B\n\nAlso B"
        let merged = Merge.text(a, b)
        #expect(merged == Merge.text(b, a))
        for line in ["Shared line", "Only in A", "Only in B", "Also B"] { #expect(merged.components(separatedBy: line).count == 2) }
        #expect(Merge.text(merged, a) == merged && Merge.text(b, merged) == merged)
        #expect(Merge.text("", "x") == Merge.text("x", "") && Merge.text("x", "").contains("x"))
    }

    @Test func editsAreMatchedToTheVersionTheyStartedFrom() {
        var trail: NotesTrail? = NotesTrail("one\ntwo")
        trail?.read("one\ntwo\nthree")
        #expect(NotesTrail.save("one\ntwo\nthre", over: "one\ntwo\nthree", &trail) == "one\ntwo\nthre")
        var other: NotesTrail? = NotesTrail("one\ntwo")
        other?.read("one\ntwo\nthree")
        #expect(NotesTrail.save("one\ntwo!", over: "one\ntwo\nthree", &other).contains("three"))
        var own: NotesTrail? = NotesTrail("a")
        #expect(NotesTrail.save("a\nb", over: "a", &own) == "a\nb" && NotesTrail.save("a", over: "a\nb", &own) == "a")
        var unknown: NotesTrail?
        #expect(NotesTrail.save("new", over: "never shown", &unknown).contains("never shown"))
    }

    @Test func mergingBytes() throws {
        let good = try Item.paper().data, bad = Data("{".utf8)
        var newer = Item.paper(); newer.schema = 2
        #expect(try Merge.data(.item, bad, good, in: spot) == good && Merge.data(.item, good, bad, in: spot) == good)
        #expect(try Merge.data(.item, good, newer.data, in: spot) == nil)
        #expect(try Merge.data(.source, Data("short".utf8), Data("much longer".utf8), in: spot) == Data("much longer".utf8))
    }

    @Test func chunks() {
        let words = { (n: Int) in (0..<n).map { "w\($0)" }.joined(separator: " ") + "." }
        let text = "# Title\n\n\(words(30))\n\n\(words(70))\n\n![image](x.png)\n\n## Next\n\n\(words(900))\n\n```\ncode\n\nmore\n```\n\n\(words(10))"
        let chunks = Chunker.chunks(text)
        #expect(chunks.allSatisfy { (80...260).contains(Chunker.count($0)) } && !chunks.joined().contains("image"))
        #expect(chunks.first?.hasPrefix("# Title") == true)
        #expect(Chunker.chunks("A short note about one thing.") == ["A short note about one thing."] && Chunker.chunks("").isEmpty)
    }

    @Test func folderChoice() throws {
        let f = try Fixture(); defer { f.clean() }
        // A path as the name keeps the settings file inside the temporary folder.
        let name = f.base.appending(path: "defaults").path, defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(LibraryFolder.library(in: f.folder) == f.folder && LibraryFolder.library(in: f.base).lastPathComponent == "Research")
        let picked = f.base.appending(path: "Drive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
        let folder = try LibraryFolder.choose(picked, defaults: defaults)
        #expect(folder.lastPathComponent == "Research" && FileManager.default.fileExists(atPath: folder.appending(path: "My Research").path))
        #expect(LibraryFolder.resolve(defaults: defaults)?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        try FileManager.default.moveItem(at: picked, to: f.base.appending(path: "Renamed"))
        #expect(LibraryFolder.resolve(defaults: defaults)?.path.contains("Renamed") == true)
        #expect(throws: AppFailure.self) { try LibraryFolder.create(at: f.base.appending(path: "no/such/Research")) }
    }
}
