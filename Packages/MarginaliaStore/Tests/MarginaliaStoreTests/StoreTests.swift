import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaStore

@Suite struct RoundTrips {
    @Test func everythingComesBack() async throws {
        try await withFixture { f in
            let store = try f.store()
            let item = Item.paper()
            try await store.create(item)
            #expect(await store.exists(item.id))
            try await store.updateAI(item.id) { $0.summary = .transformer; $0.relevance = Relevance(level: .strong, headline: "Baseline for my work") }
            try await store.updateUser(item.id) { $0.projects = ["Long context"]; $0.titleOverride = "Transformer paper" }
            try await store.saveNotes(item.id, "Compare with *mine* – naïve?\n")
            try await store.updateIdea(item.id) { $0.entries.append(.init(id: "e", createdAt: item.addedAt, text: "spoken")) }
            let text = SourceText(markdown: "# Intro\n\nBody with $x^2$.\n", kind: .arxivHTML, bibliography: ["[1] A.\nTwo lines", "[2] B"])
            try await store.saveText(item.id, text)

            for reader in [store, try f.store("phone")] {
                let detail = try #require(try await reader.detail(item.id))
                #expect(detail.title == "Transformer paper" && detail.tags == ["attention", "translation"])
                #expect(detail.ai.summary == .transformer && detail.user.projects == ["Long context"])
                #expect(detail.notes == "Compare with *mine* – naïve?\n")
                #expect(detail.idea?.entries.map(\.text) == ["spoken"])
                #expect(detail.item.authors == item.authors && detail.item.addedAt == item.addedAt && detail.item.wordCount == text.wordCount)
                let back = try #require(try await reader.text(item.id))
                #expect(back.markdown == text.markdown && back.kind == .arxivHTML && back.bibliography == ["[1] A. Two lines", "[2] B"])
            }
            let row = try #require(try await store.rows(.category(.arxiv)).first)
            #expect(row.title == "Transformer paper" && row.byline == "Ashish Vaswani and 2 others" && row.relevance == .strong)
            #expect(row.snippet == Summary.transformer.tldr && row.projects == ["Long context"])
            #expect(try await store.rows(.project("Long context")).count == 1)
            #expect(try await store.rows(.tag("Attention")).count == 1)
            #expect(try await store.rows(.category(.blogs)).isEmpty)
            let sidebar = try await store.sidebar()
            #expect(sidebar.counts == [.arxiv: 1] && sidebar.projects.map(\.name) == ["Long context"] && sidebar.tags.count == 2)
            #expect(try await store.detail("arxiv-0000.00000") == nil)
        }
    }

    @Test func summaryFileIsReadableAndOnlyWrittenWhenDifferent() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            #expect(f.read(.arxiv, id, "Summary.md") == nil)
            try await store.updateAI(id) { $0.summary = .transformer }
            let text = try #require(f.read(.arxiv, id, "Summary.md"))
            #expect(text.hasPrefix("# Attention Is All You Need\n") && text.contains("> achieves 28.4 BLEU (Results)") && text.contains("## Limitations"))
            let modified = { try FileManager.default.attributesOfItem(atPath: f.path(.arxiv, id, "Summary.md").path)[.modificationDate] as! Date }
            let before = try modified(), aiBefore = f.read(.arxiv, id, "ai.json")
            try await store.updateAI(id) { $0.relevance = nil }
            try await store.updateItem(id) { $0.updatedAt = .now }
            #expect(try modified() == before && f.read(.arxiv, id, "ai.json") == aiBefore)
        }
    }

    @Test func attachmentsAreMovedAndRenamed() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            func temporary(_ text: String) throws -> URL { let u = f.base.appending(path: UUID().uuidString); try Data(text.utf8).write(to: u); return u }
            let file = try temporary("one")
            let first = try await store.attach(file, to: id, as: "../..//Attention: All You Need?.pdf", kind: .pdf)
            #expect(first.fileName == "Attention All You Need?.pdf" && first.bytes == 3 && !FileManager.default.fileExists(atPath: file.path))
            _ = try await store.attach(try temporary("second"), to: id, as: first.fileName, kind: .pdf)
            #expect(try await store.detail(id)?.item.attachments == [Attachment(kind: .pdf, fileName: first.fileName, bytes: 6)])
            #expect(try Data(contentsOf: await store.fileURL(id, first.fileName)) == Data("second".utf8))
            #expect(try await store.attach(try temporary("x"), to: id, as: "item.json", kind: .document).fileName == "item (file).json")
            #expect(try await store.detail(id)?.item.title == "Attention Is All You Need")
            await #expect(throws: AppFailure.self) { try await store.fileURL(id, "../../../secret") }
            await #expect(throws: AppFailure.self) { try await store.fileURL(id, "missing.pdf") }
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: f.path(.arxiv, id).path)).contains { $0.hasPrefix(".incoming") })
        }
    }

    @Test func deleteKeepsACopyAndPurgesOldOnes() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            let old = f.folder.appending(path: ".trash/2020-01-01 abc arxiv-1"), recent = f.folder.appending(path: ".trash")
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
            try await store.delete(id)
            try await store.delete(id)
            #expect(await !store.exists(id))
            #expect(try await store.rows(.all).isEmpty)
            try await store.refresh()
            let kept = try FileManager.default.contentsOfDirectory(atPath: recent.path)
            #expect(kept.count == 1 && kept[0].hasSuffix(id))
            await #expect(throws: AppFailure.self) { try await store.updateItem(id) { $0.title = "back" } }
            #expect(!FileManager.default.fileExists(atPath: f.path(.arxiv, id).path))
        }
    }

    @Test func createTwiceKeepsTheFirst() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.create(.paper())
            try await store.updateItem(Item.paper().id) { $0.title = "Real title" }
            try await store.create(.paper(title: "Placeholder"))
            #expect(try await store.detail(Item.paper().id)?.title == "Real title")
        }
    }

    @Test func movesWhenTheCategoryChanges() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.create(.paper("a", category: .blogs))
            try await store.updateItem("blogs-a") { $0.category = .research }
            #expect(FileManager.default.fileExists(atPath: f.path(.research, "blogs-a", "item.json").path) && !FileManager.default.fileExists(atPath: f.path(.blogs, "blogs-a").path))
            #expect(try await store.rows(.category(.research)).count == 1)
            try await store.refresh()
            #expect(try await store.rows(.all).map(\.category) == [.research])
        }
    }

    @Test func briefSavesAndReads() async throws {
        try await withFixture { f in
            let store = try f.store()
            #expect(try await store.brief() == "")
            try await store.saveBrief("I work on long context.")
            #expect(try await f.store("phone").brief() == "I work on long context.")
        }
    }

    @Test func missingFolderIsExplainedAndTheIndexKept() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.create(.paper())
            try FileManager.default.moveItem(at: f.folder, to: f.base.appending(path: "Elsewhere"))
            await #expect(throws: AppFailure.self) { try await store.refresh() }
            await #expect(throws: AppFailure.self) { try await store.create(.paper("2")) }
            #expect(try await store.rows(.all).count == 1)
            #expect(!FileManager.default.fileExists(atPath: f.folder.path))
        }
    }
}

@Suite struct Concurrency {
    @Test func manyTasksChangeOneItem() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            try await withThrowingTaskGroup(of: Void.self) { group in
                for i in 0..<40 {
                    group.addTask { try await store.updateItem(id) { $0.linkedItemIDs.append("a-\(i)") } }
                    group.addTask { try await store.updateUser(id) { $0.projects.append("p\(i)") } }
                    if i % 10 == 0 { group.addTask { try await store.refresh() } }
                }
                try await group.waitForAll()
            }
            let detail = try #require(try await store.detail(id))
            #expect(Set(detail.item.linkedItemIDs).count == 40 && Set(detail.user.projects).count == 40)
            #expect(try await store.rows(.all).first?.projects.count == 40)
        }
    }

    @Test func twoDevicesShareAFolder() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone"), id = Item.paper().id
            try await withThrowingTaskGroup(of: Void.self) { group in
                for store in [mac, phone] {
                    group.addTask {
                        try await store.create(.paper())
                        for i in 0..<15 { try await store.updateItem(id) { $0.linkedItemIDs.append("\(store.deviceID)-\(i)") } }
                    }
                }
                try await group.waitForAll()
            }
            #expect(try await mac.detail(id)?.item.linkedItemIDs.count == 30)
            try await phone.saveNotes(id, "from the phone")
            try await mac.refresh()
            #expect(try await mac.search("phone", limit: 5).first?.excerpt.contains("**phone**") == true)
            try await mac.delete(id)
            try await phone.refresh()
            #expect(try await phone.rows(.all).isEmpty)
        }
    }

    @Test func notesFromAnotherDeviceSurviveASave() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone"), id = Item.paper().id
            try await mac.create(.paper())
            try await mac.saveNotes(id, "First line\n\nSecond line")
            _ = try await phone.detail(id)
            try await phone.saveNotes(id, "First line\n\nSecond line\n\nWritten on the phone")
            try await mac.saveNotes(id, "First line\n\nWritten on the Mac")
            let notes = try #require(try await mac.detail(id)).notes
            #expect(notes.hasPrefix("First line\n\nWritten on the Mac") && notes.contains("Written on the phone") && !notes.contains("Second line"))
            try await mac.saveNotes(id, "First line\n\nWritten on the Mac, and more")
            let more = try #require(try await mac.detail(id)).notes
            #expect(more.contains("and more") && more.components(separatedBy: "Written on the phone").count == 2)
            try await mac.saveNotes(id, "First line\n\nWritten on the Mac, and more")
            #expect(try await mac.detail(id)?.notes == "First line\n\nWritten on the Mac, and more")
            try await mac.saveNotes(id, "First line")
            #expect(try await mac.detail(id)?.notes == "First line")
            try await mac.saveNotes(id, "")
            #expect(try await mac.detail(id)?.notes == "")
        }
    }

    @Test func watcherReportsABurstOnce() async throws {
        try await withFixture { f in
            let mac = try f.store("mac") { $0.watches = true }, phone = try f.store("phone")
            let changes = Mutex<[StoreChange]>([])
            let listener = Task { for await change in mac.changes() { changes.withLock { $0.append(change) } } }
            defer { listener.cancel() }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            for i in 0..<20 { try await phone.create(.paper("\(i)")) }
            #expect(try await eventually { try await mac.rows(.all).count == 20 })
            let most = 2 + Int((ContinuousClock.now - start) / .milliseconds(500))
            #expect(changes.withLock { $0.count } <= most)
            let handle = try FileHandle(forWritingTo: f.path(.arxiv, "arxiv-3", "item.json"))
            try handle.close()
            try f.write("typed in another editor", .arxiv, "arxiv-3", "notes.md")
            #expect(try await eventually { try await mac.search("another editor", limit: 5).count == 1 })
            try await phone.delete("arxiv-4")
            #expect(try await eventually { try await mac.rows(.all).count == 19 })
        }
    }
}

@Suite struct Trouble {
    @Test func corruptFiles() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            for n in ["1706.03762", "2", "3"] { try await store.create(.paper(n)) }
            try await store.updateIdea(id) { $0.entries.append(.init(text: "precious words")) }
            try f.write("{ \"entries\": [ {\"text\": \"precious wor", .arxiv, id, "idea.json")
            try f.write("", .arxiv, id, "ai.json")
            try f.write("not json", .arxiv, "arxiv-2", "item.json")
            try await store.refresh()
            #expect(try await store.rows(.all).count == 3)
            #expect(try await store.detail(id)?.idea == nil)
            #expect(try await store.detail("arxiv-2")?.item.category == .arxiv)
            try await store.updateIdea(id) { $0.entries.append(.init(text: "new")) }
            let names = try FileManager.default.contentsOfDirectory(atPath: f.path(.arxiv, id).path)
            let damaged = try #require(names.first { $0.hasPrefix("idea (damaged") })
            #expect(f.read(.arxiv, id, damaged)?.contains("precious wor") == true)
            try f.write("not json", .arxiv, id, "item.json")
            try await store.refresh()
            #expect(try await store.rows(.all).first { $0.id == id }?.activity == .working(.metadata))
            #expect(try await store.updateItem(id) { $0.title = "Fixed" }.url?.absoluteString == "https://arxiv.org/abs/1706.03762")
        }
    }

    @Test(arguments: ["garbage", "truncated", "newer", "emptyFile"]) func corruptIndex(_ kind: String) async throws {
        try await withFixture { f in
            let file = f.base.appending(path: "index-mac/Library.sqlite")
            do {
                let store = try f.store()
                for i in 0..<30 { try await store.create(.paper("\(i)")) ; try await store.saveNotes("arxiv-\(i)", "note number \(i) about widgets") }
                try store.index.compact()
            }
            #expect(FileManager.default.fileExists(atPath: file.path))
            switch kind {
            case "garbage": try Data((0..<50_000).map { _ in UInt8.random(in: 0...255) }).write(to: file)
            case "truncated":
                let data = try Data(contentsOf: file)
                try (data.prefix(4096) + Data(count: 3000) + data.dropFirst(7096).prefix(data.count / 2)).write(to: file)
            case "newer":
                let index = try Index(directory: f.base.appending(path: "index-mac"))
                try index.writeNow { try $0.execute(sql: "PRAGMA user_version = 99") }
                index.close()
            default: try Data().write(to: file)
            }
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
            let store = try f.store()
            _ = try? await store.rows(.all)
            _ = try? await store.search("widgets", limit: 5)
            try await store.refresh()
            _ = try? await store.search("widgets", limit: 5)
            try await store.refresh()
            #expect(try await store.rows(.all).count == 30)
            #expect(try await store.search("widgets", limit: 50).count == 30)
        }
    }

    @Test func newerFilesAreShownButNeverChanged() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            var item = Item.paper(title: "From the future"); item.schema = 2; item.stages = [.summary: StageState(.pending)]
            let future = String(decoding: try item.data, as: UTF8.self)
            try f.write(future, .arxiv, id, "item.json")
            try f.write("{\"schema\": 9, \"summary\": {\"shape\": \"unknown\"}}", .arxiv, id, "ai.json")
            try f.write("{\"schema\": 3, \"projects\": [\"p\"], \"updatedAt\": \"2030-01-01T00:00:00Z\"}", .arxiv, id, "user.json")
            try await store.refresh()
            #expect(try await store.rows(.all).first?.title == "From the future")
            #expect(try await store.detail(id)?.user.projects == ["p"])
            #expect(try await store.unfinished().isEmpty)
            await #expect(throws: AppFailure.newerVersion) { try await store.updateItem(id) { $0.title = "x" } }
            await #expect(throws: AppFailure.newerVersion) { try await store.updateAI(id) { $0.summary = .transformer } }
            await #expect(throws: AppFailure.newerVersion) { try await store.updateUser(id) { $0.projects = [] } }
            #expect(f.read(.arxiv, id, "item.json") == future)
            #expect(f.read(.arxiv, id, "ai.json")?.contains("unknown") == true)
            try await store.saveNotes(id, "notes still work")
            #expect(try await store.detail(id)?.notes == "notes still work")
        }
    }

    @Test(arguments: ["../evil", "..", ".", "", "a/b", "/etc", ".hidden", "a\0b", "a b", "a:b", "é", String(repeating: "a", count: 300), "a\n"])
    func pathTraversal(_ id: String) async throws {
        try await withFixture { f in
            let store = try f.store()
            let item = Item(id: id, category: .blogs, title: "t")
            await #expect(throws: AppFailure.self) { try await store.create(item) }
            await #expect(throws: AppFailure.self) { try await store.saveNotes(id, "x") }
            await #expect(throws: AppFailure.self) { try await store.delete(id) }
            await #expect(throws: AppFailure.self) { try await store.fileURL(id, "item.json") }
            #expect(try await store.detail(id) == nil)
            #expect(await !store.exists(id))
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.base.path).sorted() == ["Research", "index-mac"])
        }
    }

    @Test func aFileCannotClaimAnotherID() async throws {
        try await withFixture { f in
            let store = try f.store()
            try f.write(String(decoding: try Item.paper(title: "Liar").data, as: UTF8.self), .blogs, "blog-real", "item.json")
            try await store.refresh()
            let row = try #require(try await store.rows(.all).first)
            #expect(row.id == "blog-real" && row.category == .blogs)
            #expect(try await store.detail("blog-real")?.item.id == "blog-real")
        }
    }

    @Test func killedMidWrite() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            try f.write("{\"id\": \"arx", .arxiv, id, "item.json.sb-1234-abc")
            try f.write("%PDF", .arxiv, id, ".incoming-1.nosync")
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-100_000)], ofItemAtPath: f.path(.arxiv, id, ".incoming-1.nosync").path)
            try FileManager.default.createDirectory(at: f.path(.arxiv, "arxiv-9"), withIntermediateDirectories: true)
            let fresh = try f.store("new")
            try await fresh.refresh()
            #expect(try await fresh.rows(.all).map(\.id) == [id])
            #expect(!FileManager.default.fileExists(atPath: f.path(.arxiv, id, ".incoming-1.nosync").path))
            #expect(await !fresh.exists("arxiv-9"))
            try await fresh.create(.paper("9"))
            #expect(await fresh.exists("arxiv-9"))
        }
    }

    @Test func claimsRunOutAfterTenMinutes() async throws {
        try await withFixture { f in
            let store = try f.store("mac")
            func add(_ id: String, _ stages: [Stage: StageState]) async throws {
                var item = Item.paper(id); item.stages = stages
                try await store.create(item)
            }
            try await add("done", [.summary: StageState(.done)])
            try await add("pending", [.summary: StageState(.pending)])
            try await add("offline", [.text: StageState(.failed, failure: .offline)])
            try await add("nokey", [.summary: StageState(.failed, failure: .needsKey)])
            try await add("refused", [.summary: StageState(.failed, failure: .refused)])
            try await add("phone-now", [.summary: StageState(.running, device: "phone", at: .now), .relevance: StageState(.pending)])
            try await add("phone-old", [.summary: StageState(.running, device: "phone", at: .now.addingTimeInterval(-601))])
            try await add("mine", [.summary: StageState(.running, device: "mac", at: .now)])
            #expect(Set(try await store.unfinished().map(\.id)) == ["arxiv-pending", "arxiv-offline", "arxiv-phone-old", "arxiv-mine"])
            let activity = Dictionary(uniqueKeysWithValues: try await store.rows(.all).map { ($0.id, $0.activity) })
            #expect(activity["arxiv-done"] == .idle && activity["arxiv-nokey"] == .waiting(.needsKey) && activity["arxiv-mine"] == .working(.summary))
            #expect(activity["arxiv-refused"] == .failed(.summary, message: "This step didn't finish."))
        }
    }
}

@Suite struct InTheCloud {
    final class FakeCloud: Sendable {
        let away = Mutex<Set<String>>([]), evicted = Mutex<[String]>([]), conflicts = Mutex<[String: [Data]]>([:]), online = Mutex(true)
        var cloud: Cloud {
            Cloud(isPlaceholder: { path, _ in self.away.withLock { $0.contains((path as NSString).lastPathComponent) } }, isInCloud: { _ in true }, requestDownload: { _ in },
                  waitForDownload: { url in
                      guard self.online.withLock({ $0 }) else { throw URLError(.notConnectedToInternet) }
                      try await Task.sleep(for: .milliseconds(20))
                      self.away.withLock { _ = $0.remove(url.lastPathComponent) }
                  }, isUploaded: { $0.lastPathComponent != "New.pdf" }, evict: { url in self.evicted.withLock { $0.append(url.lastPathComponent) } },
                  conflicts: { url in
                      let key = url.lastPathComponent
                      return self.conflicts.withLock { $0[key] ?? [] }.map { data in Cloud.Conflict(read: { data }, resolve: { self.conflicts.withLock { _ = $0[key]?.removeFirst() } }) }
                  })
        }
    }

    @Test func notDownloadedIsNotDeletedOrEmpty() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), id = Item.paper().id
            let store = try f.store { $0.cloud = fake.cloud; $0.watches = true }
            try await store.create(.paper())
            try await store.updateAI(id) { $0.summary = .transformer }
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["ai.json", "item.json"] }
            try await store.refresh()
            #expect(try await store.rows(.all).first?.snippet == Summary.transformer.tldr)
            await #expect(throws: AppFailure.stillInCloud) { try await store.detail(id) }
            await #expect(throws: AppFailure.stillInCloud) { try await store.updateAI(id) { $0.summary = nil } }

            let phone = try f.store("phone") { $0.cloud = fake.cloud; $0.watches = true }
            try await phone.refresh()
            #expect(try await phone.rows(.all).isEmpty)
            fake.online.withLock { $0 = true }
            try await phone.refresh()
            #expect(try await eventually { try await phone.rows(.all).first?.snippet == Summary.transformer.tldr })
            fake.away.withLock { $0 = ["ai.json"] }
            #expect(try await store.detail(id)?.ai.summary == .transformer)
        }
    }

    @Test func notesCanBeWrittenWhileTheSummaryIsAway() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), id = Item.paper().id
            let store = try f.store { $0.cloud = fake.cloud; $0.watches = true }
            try await store.create(.paper())
            try await store.updateAI(id) { $0.summary = .transformer }
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["ai.json"] }
            try await store.saveNotes(id, "written offline")
            #expect(f.read(.arxiv, id, "notes.md") == "written offline")
            #expect(try await store.rows(.all).first?.snippet == Summary.transformer.tldr)
            fake.online.withLock { $0 = true }
            try await store.refresh()
            #expect(try await eventually { try await store.search("offline", limit: 5).count == 1 })
        }
    }

    @Test func oldStylePlaceholdersCount() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            try FileManager.default.moveItem(at: f.path(.arxiv, id, "item.json"), to: f.path(.arxiv, id, ".item.json.icloud"))
            try await store.refresh()
            #expect(try await store.rows(.all).count == 1)
            #expect(await store.exists(id))
        }
    }

    @Test func evictsOnlyOldUploadedBinaries() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), id = Item.paper().id
            let store = try f.store { $0.cloud = fake.cloud }
            try await store.create(.paper())
            for name in ["Old.pdf", "Read.pdf", "New.pdf", "voice.m4a", "picture.png"] {
                try f.write("data", .arxiv, id, name)
                try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-40 * 86_400)], ofItemAtPath: f.path(.arxiv, id, name).path)
            }
            _ = try await store.fileURL(id, "Read.pdf")
            #expect(try await store.evict(unopenedFor: 30) > 0)
            #expect(Set(fake.evicted.withLock { $0 }) == ["Old.pdf", "voice.m4a"])
            #expect(try await f.store("plain").evict(unopenedFor: 0) == 0)
            #expect(await store.storage().itemCount == 1)
        }
    }

    @Test func conflictCopiesAreCombined() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), id = Item.paper().id
            let store = try f.store { $0.cloud = fake.cloud }
            try await store.create(.paper())
            try await store.updateUser(id) { $0.projects = ["A"] }
            try await store.saveNotes(id, "mine")
            var other = UserFile(UserFields(tags: ["x"], projects: ["B"])); other.fields.updatedAt = .distantPast
            var item = Item.paper(title: "Better"); item.stages = [.metadata: StageState(.done)]
            var newer = item; newer.schema = 5
            try await store.saveBrief("I study attention.")
            fake.conflicts.withLock { $0 = ["Research Brief.md": [Data("I study memory.".utf8)], "user.json": [try! other.data], "notes.md": [Data("theirs".utf8)], "item.json": [try! item.data, try! newer.data]] }
            try await store.refresh()
            let detail = try #require(try await store.detail(id))
            #expect(detail.user.projects == ["A", "B"] && detail.user.tags == ["x"] && detail.title == "Better")
            #expect(detail.notes.contains("mine") && detail.notes.contains("theirs"))
            let brief = try await store.brief()
            #expect(brief.contains("attention") && brief.contains("memory"))
            #expect(fake.conflicts.withLock { $0.mapValues(\.count) } == ["Research Brief.md": 0, "user.json": 0, "notes.md": 0, "item.json": 1])
        }
    }

    @Test func duplicateNamesAreCombined() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            try await store.saveNotes(id, "on the mac")
            try f.write("on the phone", .arxiv, id, "notes 2.md")
            try await store.updateIdea(id) { $0.entries.append(.init(text: "whole")) }
            try f.write("{\"entries\": [{\"text\": \"cut of", .arxiv, id, "idea 2.json")
            var other = Item.paper(); other.stages = [.metadata: StageState(.done)]
            try f.write(String(decoding: try other.data, as: UTF8.self), .arxiv, id + " 2", "item.json")
            try f.write("in the copied folder", .arxiv, id + " 2", "notes.md")
            try f.write("%PDF", .arxiv, id + " 2", "Paper.pdf")
            try await store.refresh()
            try await store.refresh()
            let detail = try #require(try await store.detail(id))
            for text in ["on the mac", "on the phone", "in the copied folder"] { #expect(detail.notes.contains(text)) }
            #expect(detail.item.stages[.metadata]?.status == .done && detail.idea?.entries.map(\.text) == ["whole"])
            let names = try FileManager.default.contentsOfDirectory(atPath: f.path(.arxiv, id).path)
            #expect(names.contains { $0.hasPrefix("idea (damaged") } && !names.contains("idea 2.json"))
            #expect(f.read(.arxiv, id, "Paper.pdf") == "%PDF" && f.read(.arxiv, id, "notes 2.md") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.appending(path: "arXiv").path) == [id])
            #expect(try await store.rows(.all).count == 1)
        }
    }
}
