import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaStore

@Suite struct Context {
    static let day = Date(timeIntervalSince1970: 1_760_000_000)
    func json(_ f: Fixture, _ name: String = "digest.json") -> URL { f.folder.appending(path: ".marginalia/" + name) }
    func readable(_ f: Fixture, _ name: String = "Library Digest.md") -> String? { 
        (try? Data(contentsOf: f.folder.appending(path: name))).map { String(decoding: $0, as: UTF8.self).components(separatedBy: "\n<!-- Written by Marginalia")[0] }
    }

    @Test func cardsAreCompactAndInAStableOrder() async throws {
        try await withFixture { f in
            let store = try f.store()
            func add(_ id: String, _ category: MarginaliaCore.Category, at seconds: Double, abstract: String? = nil, folder: String? = nil, year: Double? = nil) async throws {
                try await store.create(Item(id: id, category: category, title: "Title \(id)", publishedAt: year.map { Date(timeIntervalSince1970: $0) },
                                            addedAt: Date(timeIntervalSince1970: seconds), abstract: abstract, linkedFolderID: folder))
            }
            try await store.setLinkedFolders([LinkedFolder(id: "open", name: "o", path: "/o"), LinkedFolder(id: "secret", name: "s", path: "/s", neverSend: true)])
            try await add("late", .arxiv, at: 300, year: 1_735_689_599)    // one second before 2025, UTC
            try await store.updateAI("late") { $0.summary = Summary(tldr: "One\n sentence.", keyTerms: ["a", "b", " ", "c", "d", "e", "f"]) }
            try await store.updateUser("late") { $0.projects = ["Thesis"]; $0.titleOverride = "My title" }
            try await add("tie-b", .blogs, at: 100, abstract: "Short abstract.")
            try await add("tie-a", .blogs, at: 100, abstract: String(repeating: "This sentence of the abstract has a number of words in it. ", count: 20))
            try await add("nothing", .blogs, at: 50)
            try await add("idea", .ideas, at: 200)
            try await store.updateIdea("idea") { $0.entries = [.init(text: "spoken")]; $0.drafts = [IdeaDraft(title: "t", pitch: "Old pitch"), IdeaDraft(title: "t", pitch: "The pitch")] }
            try await add("undrafted", .ideas, at: 210)
            for (id, folder) in [("l-open", "open"), ("l-secret", "secret"), ("l-unknown", "gone")] { try await add(id, .research, at: 400, abstract: "Linked.", folder: folder) }

            let cards = try await store.cards()
            #expect(cards.map(\.id) == ["tie-a", "tie-b", "idea", "late", "l-open"])
            #expect(cards.last { $0.id == "late" } == LibraryCard(id: "late", category: .arxiv, title: "My title", gist: "One sentence.", keyTerms: ["a", "b", "c", "d", "e"], year: 2024, projects: ["Thesis"]))
            #expect(cards[1].gist == "Short abstract." && cards[2].gist == "The pitch")
            #expect((120...320).contains(cards[0].gist.count) && cards[0].gist.hasSuffix("in it."))
            let again = try f.store("other")
            try await again.refresh()
            #expect(try await again.cards() == cards.filter { $0.id != "l-open" })
            try await store.setLinkedFolders([LinkedFolder(id: "open", name: "o", path: "/o", neverSend: true)])
            #expect(try await store.cards().map(\.id) == ["tie-a", "tie-b", "idea", "late"])
        }
    }

    @Test func gistsOfOddAbstracts() {
        #expect(Index.opening("Tiny.") == "Tiny.")
        let endless = String(repeating: "word ", count: 300)
        #expect(Index.opening(endless).count <= 322 && Index.opening(endless).hasSuffix("word…"))
    }

    @Test func anOlderIndexIsRebuilt() async throws {
        try await withFixture { f in
            do {
                let store = try f.store()
                try await store.create(.paper())
                try store.index.writeNow { try $0.execute(sql: "PRAGMA user_version = 1") }
            }
            let store = try f.store()
            try await store.refresh()
            #expect(try await store.cards().count == 1)
        }
    }

    @Test func digestSavesReadsAndIsReadable() async throws {
        try await withFixture { f in
            let store = try f.store()
            #expect(try await store.digest() == nil)
            try await store.create(.paper())
            try await store.create(.paper("2", title: "Second [draft]"))
            let digest = LibraryDigest(text: "## Attention\n\nIt works [arxiv-1706.03762], twice [arxiv-1706.03762, arxiv-2]. See [this](https://x.y) and [arxiv-9], [sic].",
                                       itemIDs: ["arxiv-1706.03762", "arxiv-2"], at: Self.day)
            try await store.saveDigest(digest)
            #expect(try await store.digest() == digest)
            #expect(try await f.store("phone").digest() == digest)
            #expect(readable(f) == """
                # Library Digest

                ## Attention

                It works [Attention Is All You Need], twice [Attention Is All You Need; Second [draft]]. See [this](https://x.y) and [arxiv-9], [sic].

                """)
            try await store.saveDigest(nil)
            #expect(try await store.digest() == nil)
            #expect(readable(f) == nil && !FileManager.default.fileExists(atPath: json(f).path))
            try await store.saveDigest(nil)
        }
    }

    @Test func digestFollowsTheRulesForSettings() async throws {
        try await withFixture { f in
            let fake = InTheCloud.FakeCloud(), good = LibraryDigest(text: "good", itemIDs: ["a"], at: Self.day)
            let store = try f.store { $0.cloud = fake.cloud }
            try await store.saveDigest(good)
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["digest.json"] }
            let phone = try f.store("phone") { $0.cloud = fake.cloud }
            await #expect(throws: AppFailure.stillInCloud) { try await phone.digest() }
            await #expect(throws: AppFailure.stillInCloud) { try await phone.saveDigest(nil) }
            #expect(try await store.digest() == good)
            fake.away.withLock { $0 = [] }
            try Data(#"{"text": "half a dig"#.utf8).write(to: json(f))
            #expect(try await store.digest() == good)
            #expect(try await phone.digest() == nil)
            try await store.saveDigest(LibraryDigest(text: "next", itemIDs: [], at: Self.day))
            #expect(try FileManager.default.contentsOfDirectory(atPath: json(f).deletingLastPathComponent().path).contains { $0.hasPrefix("digest (damaged") })
            var future = good; future.schema = 2; future.text = "future"
            try future.data.write(to: json(f))
            #expect(try await store.digest()?.text == "future")
            await #expect(throws: AppFailure.newerDigest) { try await store.saveDigest(good) }
            await #expect(throws: AppFailure.newerDigest) { try await store.saveDigest(nil) }
            #expect(try Data(contentsOf: json(f)) == future.data && readable(f)?.contains("next") == true)
        }
    }

    @Test func theFullerDigestWinsAConflict() async throws {
        try await withFixture { f in
            let fake = InTheCloud.FakeCloud(), store = try f.store { $0.cloud = fake.cloud }
            try await store.create(.paper())
            try await store.saveDigest(LibraryDigest(text: "newest, one item twice", itemIDs: ["a", "a", "a"], at: Self.day.addingTimeInterval(500)))
            let old = LibraryDigest(text: "two items, older", itemIDs: ["a", "b"], at: Self.day), new = LibraryDigest(text: "two items [arxiv-1706.03762]", itemIDs: ["a", "c"], at: Self.day.addingTimeInterval(60))
            fake.conflicts.withLock { $0 = ["digest.json": [try! old.data], "Library Digest.md": [Data("theirs".utf8)]] }
            try new.data.write(to: json(f, "digest 2.json"))
            try Data("a copy".utf8).write(to: f.folder.appending(path: "Library Digest 2.md"))
            try await store.refresh()
            #expect(try await store.digest() == new)
            #expect(readable(f) == "# Library Digest\n\ntwo items [Attention Is All You Need]\n" && readable(f, "Library Digest 2.md") == nil)
            #expect(!FileManager.default.fileExists(atPath: json(f, "digest 2.json").path) && fake.conflicts.withLock { $0.values.allSatisfy(\.isEmpty) })
            #expect(LibraryDigest.best([(old, Self.day), (new, Self.day)]) == LibraryDigest.best([(new, Self.day), (old, Self.day)]))
        }
    }

    @Test func savingInTheRootDoesNotCauseScansOrChanges() async throws {
        try await withFixture { f in
            let store = try f.store { $0.watches = true }, changes = Mutex<[StoreChange]>([])
            try await store.create(.paper())
            try await store.refresh()
            let listener = Task { for await change in store.changes() { changes.withLock { $0.append(change) } } }
            defer { listener.cancel() }
            try await Task.sleep(for: .seconds(2))
            changes.withLock { $0 = [] }
            let before = store.state.withLock { $0.scans }
            for i in 0..<3 {
                try await store.saveBrief("Brief \(i)")
                try await store.saveDigest(LibraryDigest(text: "Digest \(i)", itemIDs: ["a"]))
                try await store.saveCustomPrompts([.idea: "Prompt \(i)"])
                try await store.holdBrief("hash \(i)")
                try await Task.sleep(for: .milliseconds(900))
            }
            try await Task.sleep(for: .seconds(3))
            let after = store.state.withLock { $0.scans }
            print("SCANS after 12 saves in the root: whole +\(after.whole - before.whole), partial +\(after.partial - before.partial), changes \(changes.withLock { $0.count })")
            #expect(after.whole == before.whole && after.partial - before.partial <= 3)
            #expect(changes.withLock { $0.isEmpty })
            try Data("Edited elsewhere".utf8).write(to: f.folder.appending(path: "Research Brief.md"))
            #expect(try await eventually { changes.withLock { $0 == [.everything] } })
            try await Task.sleep(for: .seconds(2))
            #expect(changes.withLock { $0.count } == 1)
        }
    }
}
