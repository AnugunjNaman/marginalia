import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaStore

@Suite(.timeLimit(.minutes(3))) struct UserText {
    typealias FakeCloud = InTheCloud.FakeCloud
    func briefFile(_ f: Fixture) -> URL { f.folder.appending(path: "Research Brief.md") }
    func inTrash(_ f: Fixture, _ trash: String = "Research/.trash") -> [URL] {
        let folder = f.base.appending(path: trash)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { folder.appending(path: $0) }
    }
    func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    // MARK: - Folder

    #if os(macOS)
    /// Re-executes under `sandbox-exec` with parent directory access denied to simulate iOS document picker scoping.
    @Test func onlyThePickedFolderIsVisible() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["MARGINALIA_PICKED"] {
            let picked = URL(filePath: path, directoryHint: .isDirectory), parent = picked.deletingLastPathComponent()
            #expect(!FileManager.default.fileExists(atPath: parent.path), "the sandbox should hide the parent")
            let defaults = try #require(UserDefaults(suiteName: parent.path + "-defaults"))
            let folder = try LibraryFolder.choose(picked, defaults: defaults)
            #expect(folder.path == picked.path && LibraryFolder.resolve(defaults: defaults)?.path == picked.path)
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: "My Research").path) && FileManager.default.fileExists(atPath: folder.appending(path: ".marginalia/library.json").path))
            var options = LibraryStore.Options(); options.embedder = { nil }
            let store = try LibraryStore(folder: folder, indexDirectory: URL(filePath: parent.path + "-index"), deviceID: "phone", options: options)
            try await store.refresh()
            try await store.create(.paper())
            try await store.saveNotes(Item.paper().id, "note")
            try await store.saveBrief("brief")
            #expect(try await store.detail(Item.paper().id)?.notes == "note")
            #expect(try await store.brief() == "brief")
            return
        }
        let arguments = CommandLine.arguments
        let flag = try #require(arguments.firstIndex(of: "--test-bundle-path"), "run with swift test")
        let bundle = arguments[flag + 1], helper = try #require(Bundle.main.executablePath)
        try await withFixture { f in
            defer { for name in ["-index", "-defaults.plist"] { try? FileManager.default.removeItem(atPath: f.base.path + name) } }
            for name in ["Research", "Empty/Research"] {
                let picked = f.base.appending(path: name).resolvingSymlinksInPath()
                try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
                let real = try #require(realpath(picked.path, nil).map { String(cString: $0) }), parent = (real as NSString).deletingLastPathComponent
                let process = Process(), output = Pipe()
                process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
                process.arguments = ["-p", "(version 1)(allow default)(deny file-read* file-write* (literal \"\(parent)\"))", "/usr/bin/env"]
                    // Pass DYLD_* through `/usr/bin/env` since SIP strips them on system binaries.
                    + environment.filter { $0.key.hasPrefix("DYLD_") }.map { "\($0.key)=\($0.value)" }
                    + [helper, "--test-bundle-path", bundle, bundle, "--testing-library", "swift-testing", "--filter", "onlyThePickedFolderIsVisible"]
                process.environment = environment.merging(["MARGINALIA_PICKED": real]) { $1 }
                process.standardOutput = output; process.standardError = output
                try process.run()
                let log = try await offPool { String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) }
                process.waitUntilExit()
                #expect(process.terminationStatus == 0 && log.contains("1 test"), "\(log.suffix(1500))")
            }
        }
    }
    #endif

    @Test func aFolderInsideThePickedOneIsFoundAgain() throws {
        let f = try Fixture(); defer { f.clean() }
        let defaults = try #require(UserDefaults(suiteName: f.base.appending(path: "defaults").path))
        let picked = f.base.appending(path: "Documents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
        _ = try LibraryFolder.choose(picked, defaults: defaults)
        var stale = false
        let remembered = try URL(resolvingBookmarkData: try #require(defaults.data(forKey: "library.folder.bookmark")), bookmarkDataIsStale: &stale)
        #expect(remembered.lastPathComponent == "Documents")
        #expect(LibraryFolder.resolve(defaults: defaults)?.lastPathComponent == "Research")
    }

    // MARK: - Brief

    @Test func anOpenBriefDoesNotReplaceAnotherDevicesChanges() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone")
            let start = "# Brief\n\nI study attention.\n\nGoals: speed."
            try await mac.saveBrief(start)
            try await phone.saveBrief("# Brief\n\nI study attention and memory.\n\nGoals: speed.\n\nWritten on the phone.", basedOn: start)
            try await mac.saveBrief("# Brief\n\nI study attention.\n\nGoals: speed and size.", basedOn: start)
            #expect(try await mac.brief() == "# Brief\n\nI study attention and memory.\n\nGoals: speed and size.\n\nWritten on the phone.")
            _ = try await mac.brief()
            try await phone.saveBrief("# Brief\n\nI study attention and memory.\n\nGoals: speed and size.\n\nWritten on the phone.\n\nMore from the phone.", basedOn: try await phone.brief())
            try await mac.saveBrief("# Brief\n\nI study attention and memory!\n\nGoals: speed and size.\n\nWritten on the phone.")
            let merged = try await mac.brief()
            #expect(merged.contains("memory!") && merged.contains("More from the phone."))
        }
    }

    // MARK: - Notes

    @Test func notesUseTheTextTheEditStartedFrom() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone"), id = Item.paper().id
            try await mac.create(.paper())
            try await mac.saveNotes(id, "One\n\nTwo\n\nThree", basedOn: "")
            try await phone.saveNotes(id, "One\n\nTwo, changed on the phone\n\nThree", basedOn: "One\n\nTwo\n\nThree")
            _ = try await mac.detail(id)
            try await mac.saveNotes(id, "One\n\nTwo\n\nThree, changed on the Mac", basedOn: "One\n\nTwo\n\nThree")
            let merged = "One\n\nTwo, changed on the phone\n\nThree, changed on the Mac"
            #expect(try await mac.detail(id)?.notes == merged)
            try await mac.saveNotes(id, "One\n\nTwo\n\nThree, changed on the Mac, again", basedOn: "One\n\nTwo\n\nThree, changed on the Mac")
            #expect(try await mac.detail(id)?.notes == merged + ", again")
            try await mac.saveNotes(id, "Only this", basedOn: merged + ", again")
            #expect(try await mac.detail(id)?.notes == "Only this")
            try await phone.saveNotes(id, "Only this, says the phone", basedOn: "Only this")
            try await mac.saveNotes(id, "Only this, says the Mac", basedOn: "Only this")
            #expect(try await mac.detail(id)?.notes == "Only this, says the Mac\nOnly this, says the phone")
        }
    }

    @Test func aBriefThatCannotBeReadIsNotAnEmptyOne() async throws {
        try await withFixture { f in
            let fake = FakeCloud()
            try Data("In iCloud".utf8).write(to: briefFile(f))
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["Research Brief.md"] }
            let store = try f.store { $0.cloud = fake.cloud }
            await #expect(throws: AppFailure.stillInCloud) { try await store.brief() }
            await #expect(throws: AppFailure.stillInCloud) { try await store.saveBrief("new", basedOn: "") }
            let slow = try f.store("slow") { $0.cloud = fake.cloud; $0.cloud.waitForDownload = { _ in try await Task.sleep(for: .seconds(3600)) }; $0.settingWait = .milliseconds(150) }
            await #expect(throws: AppFailure.stillInCloud) { try await slow.brief() }
            let empty = try f.store("empty") { $0.cloud = fake.cloud; $0.cloud.waitForDownload = { _ in } }
            await #expect(throws: AppFailure.stillInCloud) { try await empty.brief() }
            fake.online.withLock { $0 = true }
            #expect(try await store.brief() == "In iCloud")

            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: briefFile(f).path)
            await #expect(throws: AppFailure.self) { try await store.brief() }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: briefFile(f).path)
            try FileManager.default.removeItem(at: briefFile(f))
            #expect(try await store.brief() == "")
            try FileManager.default.moveItem(at: f.folder, to: f.base.appending(path: "Elsewhere"))
            await #expect(throws: AppFailure.self) { try await store.brief() }
        }
    }

    @Test func briefChangesFromOutsideAreAnnouncedOnce() async throws {
        try await withFixture { f in
            let fake = FakeCloud()
            try Data("In iCloud".utf8).write(to: briefFile(f))
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["Research Brief.md"] }
            let store = try f.store { $0.cloud = fake.cloud; $0.watches = true }, changes = Mutex<[StoreChange]>([])
            try await store.refresh()
            let listener = Task { for await change in store.changes() { changes.withLock { $0.append(change) } } }
            defer { listener.cancel() }
            try await Task.sleep(for: .seconds(1))
            await #expect(throws: AppFailure.self) { try await store.brief() }
            fake.online.withLock { $0 = true }
            changes.withLock { $0 = [] }
            try await store.refresh()
            #expect(try await eventually { changes.withLock { $0 == [.everything] } })
            #expect(try await store.brief() == "In iCloud")

            changes.withLock { $0 = [] }
            try Data("Edited elsewhere".utf8).write(to: briefFile(f), options: .atomic)
            #expect(try await store.brief() == "Edited elsewhere")
            #expect(try await eventually { changes.withLock { $0 == [.everything] } })
            for _ in 0..<3 { _ = try await store.brief(); try await store.refresh() }
            try await store.saveBrief("Edited here", basedOn: "Edited elsewhere")
            try await Task.sleep(for: .seconds(3))
            #expect(changes.withLock { $0 } == [.everything])
        }
    }

    // MARK: - Brief hold

    func holdFile(_ f: Fixture) -> URL { f.folder.appending(path: ".marginalia/brief-hold.json") }

    @Test func aHeldBriefIsKnownOnEveryDevice() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone")
            #expect(try await mac.heldBrief() == nil)
            try await mac.holdBrief("abc")
            #expect(try await mac.heldBrief() == "abc")
            #expect(try await phone.heldBrief() == "abc")
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: holdFile(f))) as? [String: Any])
            #expect(json["schema"] as? Int == 1 && json["hash"] as? String == "abc" && json.count == 2)
            try await phone.holdBrief(nil)
            #expect(try await mac.heldBrief() == nil)
            #expect(!FileManager.default.fileExists(atPath: holdFile(f).path))
            try await phone.holdBrief(nil)
            try FileManager.default.moveItem(at: f.folder, to: f.base.appending(path: "Elsewhere"))
            await #expect(throws: AppFailure.self) { try await mac.heldBrief() }
        }
    }

    @Test func aHoldThatCannotBeReadIsNeverNone() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), store = try f.store { $0.cloud = fake.cloud }
            #expect(try await store.heldBrief() == nil)
            try Data(#"{"schema": 1, "hash": "abc"}"#.utf8).write(to: holdFile(f))
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["brief-hold.json"] }
            await #expect(throws: AppFailure.stillInCloud) { try await store.heldBrief() }
            await #expect(throws: AppFailure.stillInCloud) { try await store.holdBrief(nil) }
            fake.away.withLock { $0 = [] }
            #expect(try await store.heldBrief() == "abc")
            try FileManager.default.setAttributes([.posixPermissions: 0, .modificationDate: Date.distantPast], ofItemAtPath: holdFile(f).path)
            await #expect(throws: AppFailure.self) { try await store.heldBrief() }
            try FileManager.default.removeItem(at: holdFile(f))
            let future = Data(#"{"schema": 2, "hash": "def"}"#.utf8)
            try future.write(to: holdFile(f))
            #expect(try await store.heldBrief() == "def")
            await #expect(throws: AppFailure.newerBriefHold) { try await store.holdBrief(nil) }
            #expect(try Data(contentsOf: holdFile(f)) == future)
            try Data(#"{"schema": 3, "hashes": ["x"]}"#.utf8).write(to: holdFile(f))
            await #expect(throws: AppFailure.newerBriefHold) { try await store.heldBrief() }
        }
    }

    @Test func aDamagedHoldHoldsTheCurrentBriefUntilItIsEdited() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.saveBrief("Private things")
            try await store.holdBrief("old hash")
            #expect(try await store.heldBrief() == "old hash")
            try Data(#"{"schema": 1, "ha"#.utf8).write(to: holdFile(f))
            #expect(try await store.heldBrief() == Coding.hash("Private things"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: holdFile(f).deletingLastPathComponent().path).contains { $0.hasPrefix("brief-hold (damaged") })
            try await store.saveBrief("Reviewed", basedOn: "Private things")
            #expect(try await store.heldBrief() != Coding.hash("Reviewed"))
        }
    }

    @Test func combiningAHeldBriefKeepsItHeld() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), mac = try f.store("mac") { $0.cloud = fake.cloud }, phone = try f.store("phone")
            try await mac.saveBrief("Public")
            try await mac.holdBrief(Coding.hash("Private"))
            fake.conflicts.withLock { $0 = ["Research Brief.md": [Data("Private".utf8)]] }
            try await mac.refresh()
            let merged = try await mac.brief()
            #expect(merged.contains("Public") && merged.contains("Private"))
            #expect(try await mac.heldBrief() == Coding.hash(merged))
            try await phone.saveBrief("Public, edited on the phone", basedOn: "Public")
            let again = try await phone.brief()
            #expect(again.contains("edited on the phone") && again.contains("Private"))
            #expect(try await phone.heldBrief() == Coding.hash(again))
            try await phone.saveBrief(again + " Done.", basedOn: again)
            #expect(try await phone.heldBrief() == Coding.hash(again))
            #expect(try await phone.brief() == again + " Done.")
        }
    }

    @Test func theHoldForTheCurrentBriefWinsAConflict() async throws {
        try await withFixture { f in
            let now = Date(timeIntervalSince1970: 1_760_000_000)
            for (mine, theirs, copy, expected) in [(("x", 60.0), Coding.hash("Brief"), ("z", 90.0), Coding.hash("Brief")), (("newest", 60), "older", ("oldest", -90), "newest"),
                                                   (("oldest", -60), "older", ("newest", 60), "newest")] {
                let waiting = Mutex(true)
                let store = try f.store(UUID().uuidString) {
                    $0.cloud.isInCloud = { _ in true }
                    $0.cloud.conflicts = { url in
                        guard url.lastPathComponent == "brief-hold.json", waiting.withLock({ $0 }) else { return [] }
                        return [Cloud.Conflict(read: { Data("{\"schema\": 1, \"hash\": \"\(theirs)\"}".utf8) }, resolve: { waiting.withLock { $0 = false } }, modified: now)]
                    }
                }
                try Data("Brief".utf8).write(to: briefFile(f))
                let second = holdFile(f).deletingLastPathComponent().appending(path: "brief-hold 2.json")
                for (hash, file, offset) in [(mine.0, holdFile(f), mine.1), (copy.0, second, copy.1)] {
                    try Data("{\"schema\": 1, \"hash\": \"\(hash)\"}".utf8).write(to: file)
                    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(offset)], ofItemAtPath: file.path)
                }
                try await store.refresh()
                #expect(try await store.heldBrief() == expected)
                #expect(!FileManager.default.fileExists(atPath: second.path) && !waiting.withLock { $0 })
            }
        }
    }

    @Test func holdsFromOutsideAreAnnouncedOnce() async throws {
        try await withFixture { f in
            let store = try f.store { $0.watches = true }, changes = Mutex<[StoreChange]>([])
            try await store.refresh()
            #expect(try await store.heldBrief() == nil)
            let listener = Task { for await change in store.changes() { changes.withLock { $0.append(change) } } }
            defer { listener.cancel() }
            try await Task.sleep(for: .seconds(1))
            changes.withLock { $0 = [] }
            try Data(#"{"schema": 1, "hash": "abc"}"#.utf8).write(to: holdFile(f), options: .atomic)
            #expect(try await eventually { changes.withLock { $0 == [.everything] } })
            #expect(try await store.heldBrief() == "abc")
            for _ in 0..<3 { try await store.refresh(); _ = try await store.heldBrief() }
            try await store.holdBrief(nil)
            try await Task.sleep(for: .seconds(2))
            #expect(changes.withLock { $0 } == [.everything])
        }
    }

    // MARK: - Renamed files

    @Test func notesAndTagsMoveWithARenamedFile() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.setLinkedFolders([LinkedFolder(id: "open", name: "Papers", path: "/p")])
            for id in ["old", "new", "other"] { try await store.create(Item(id: id, category: .research, title: id, linkedFolderID: "open")) }
            try await store.saveNotes("old", "My thoughts")
            try await store.updateUser("old") { $0.tags = ["llm"]; $0.projects = ["Thesis"]; $0.titleOverride = "Better title" }
            try await store.carryOver(from: "old", to: "new")
            let new = try #require(try await store.detail("new"))
            #expect(new.notes == "My thoughts" && new.user.tags == ["llm"] && new.user.projects == ["Thesis"] && new.title == "Better title")
            let old = try #require(try await store.detail("old"))
            #expect(old.notes == "" && old.user.projects == [] && old.user.tags == nil)
            #expect(try await store.rows(.project("Thesis")).map(\.id) == ["new"])
            try await store.carryOver(from: "old", to: "new")
            try await store.carryOver(from: "missing", to: "new")
            #expect(try await store.detail("new")?.notes == "My thoughts")
            try await store.saveNotes("other", "Already here")
            try await store.updateUser("other") { $0.tags = ["vision"] }
            try await store.carryOver(from: "new", to: "other")
            let both = try #require(try await store.detail("other"))
            #expect(both.notes.hasPrefix("Already here") && both.notes.contains("My thoughts"))
            #expect(Set(both.user.tags ?? []) == ["llm", "vision"] && both.user.projects == ["Thesis"] && both.title == "Better title")
            await #expect(throws: AppFailure.notInLibrary) { try await store.carryOver(from: "other", to: "missing") }
            #expect(try await store.detail("other")?.notes == both.notes)
        }
    }

    // MARK: - Linked items

    @Test func linkedItemsWithNotesGoToTheTrash() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.setLinkedFolders([LinkedFolder(id: "a", name: "A", path: "/a"), LinkedFolder(id: "b", name: "B", path: "/b")])
            for (id, folder) in [("plain-a", "a"), ("notes-a", "a"), ("plain-b", "b"), ("notes-b", "b"), ("tags-b", "b"), ("project-b", "b"), ("title-b", "b"), ("damaged-b", "b")] {
                try await store.create(Item(id: id, category: .research, title: id, linkedFolderID: folder))
                try await store.saveText(id, SourceText(markdown: "Private text of \(id)", kind: .importedFile))
            }
            for id in ["notes-a", "notes-b"] { try await store.saveNotes(id, "Thoughts on \(id)") }
            try await store.updateUser("tags-b") { $0.tags = ["t"] }
            try await store.updateUser("project-b") { $0.projects = ["p"] }
            try await store.updateUser("title-b") { $0.titleOverride = "Mine" }
            try Data("{\"projects\": [".utf8).write(to: f.base.appending(path: "index-mac/Linked/damaged-b/user.json"))
            try await store.delete("plain-a"); try await store.delete("notes-a")
            try await store.setLinkedFolders([LinkedFolder(id: "a", name: "A", path: "/a")])
            let trash = "index-mac/Linked/.trash"
            #expect(Set(inTrash(f, trash).map { $0.lastPathComponent.split(separator: " ").last.map(String.init) ?? "" }) == ["notes-a", "notes-b", "tags-b", "project-b", "title-b", "damaged-b"])
            #expect(inTrash(f, trash).compactMap { text($0.appending(path: "notes.md")) }.sorted() == ["Thoughts on notes-a", "Thoughts on notes-b"])
            #expect(try await store.rows(.all).isEmpty)
            #expect(inTrash(f).isEmpty)
            try await store.refresh()
            #expect(try await store.rows(.all).isEmpty)
        }
    }

    // MARK: - Device values

    @Test func deviceValuesOutliveTheIndex() async throws {
        try await withFixture { f in
            do {
                let store = try f.store()
                #expect(await store.deviceValue("failed") == nil)
                await withTaskGroup(of: Void.self) { group in for i in 0..<30 { group.addTask { await store.setDeviceValue("v\(i)", for: "k\(i)") } } }
                await store.setDeviceValue("arxiv-1, é", for: "failed")
                await store.setDeviceValue(nil, for: "k3")
            }
            try Data("garbage".utf8).write(to: f.base.appending(path: "index-mac/Library.sqlite"))
            let store = try f.store()
            #expect(await store.deviceValue("failed") == "arxiv-1, é")
            #expect(await store.deviceValue("k3") == nil)
            #expect(await store.deviceValue("k29") == "v29")
            #expect(try await f.store("phone").deviceValue("failed") == nil)
        }
    }

    // MARK: - Other writes

    @Test func textInAnotherEncodingIsKeptWhenReplaced() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            let latin = Data([0x4E, 0x61, 0xEF, 0x76, 0x65])    // "Naïve" in Latin-1
            try latin.write(to: f.path(.arxiv, id, "notes.md"))
            try latin.write(to: briefFile(f))
            let shown = try #require(try await store.detail(id)).notes
            try await store.saveNotes(id, shown + " edited", basedOn: shown)
            try await store.saveBrief("New", basedOn: try await store.brief())
            for folder in [f.path(.arxiv, id), f.folder] {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("(damaged") }
                #expect(names.count == 1 && (try? Data(contentsOf: folder.appending(path: names.first ?? "none"))) == latin)
            }
        }
    }

    @Test func editsInGeneratedFilesGoToTheTrash() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            try await store.updateAI(id) { $0.summary = .transformer }
            try await store.saveDigest(LibraryDigest(text: "one", itemIDs: []))
            try await store.updateAI(id) { $0.summary?.tldr = "Shorter." }
            try await store.saveDigest(LibraryDigest(text: "two", itemIDs: []))
            #expect(inTrash(f).isEmpty)
            let summary = f.path(.arxiv, id, "Summary.md"), digest = f.folder.appending(path: "Library Digest.md")
            for file in [summary, digest] { try Data((try #require(text(file)) + "\nMy own remark").utf8).write(to: file) }
            try await store.updateAI(id) { $0.summary?.tldr = "Shorter still." }
            try await store.saveDigest(LibraryDigest(text: "three", itemIDs: []))
            #expect(inTrash(f).count { text($0)?.contains("My own remark") == true } == 2)
            #expect(text(summary)?.contains("Shorter still.") == true && text(summary)?.contains("My own remark") == false && text(digest)?.contains("three") == true)
            try Data("Remark only".utf8).write(to: digest)
            try await store.saveDigest(nil)
            #expect(text(digest) == nil && inTrash(f).contains { text($0) == "Remark only" })
        }
    }

    @Test func theLosingSideOfAConflictIsKept() async throws {
        try await withFixture { f in
            let fake = FakeCloud(), id = Item.paper().id, store = try f.store { $0.cloud = fake.cloud }
            try await store.create(.paper())
            try await store.updateUser(id) { $0.titleOverride = "Title from the Mac" }
            try await store.updateIdea(id) { $0.entries = [.init(id: "e", createdAt: .distantPast, text: "A longer text, corrected on the Mac")] }
            try await store.saveCustomPrompts([.paper: "Prompt from the Mac"])
            let user = UserFile(UserFields(titleOverride: "Title from the phone", updatedAt: .distantPast)), same = UserFile(UserFields(projects: ["P"], updatedAt: .distantPast))
            let idea = Idea(entries: [.init(id: "e", createdAt: .distantPast, text: "Corrected on the phone")])
            fake.conflicts.withLock { $0 = ["user.json": [try! user.data, try! same.data], "idea.json": [try! idea.data], "prompts.json": [try! PromptsFile(["paper": "Prompt from the phone"]).data]] }
            try await store.refresh()
            let detail = try #require(try await store.detail(id))
            #expect(detail.title == "Title from the Mac" && detail.user.projects == ["P"] && detail.idea?.entries.map(\.text) == ["A longer text, corrected on the Mac"])
            #expect(try await store.customPrompts() == [.paper: "Prompt from the Mac"])
            func kept(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("(replaced") }.compactMap { text(folder.appending(path: $0)) } }
            let beside = try kept(f.path(.arxiv, id))
            #expect(beside.count == 2 && beside.contains { $0.contains("Title from the phone") } && beside.contains { $0.contains("Corrected on the phone") })
            #expect(try kept(f.folder.appending(path: ".marginalia")).contains { $0.contains("Prompt from the phone") })
        }
    }

    @Test func aReplacedAttachmentGoesToTheTrash() async throws {
        try await withFixture { f in
            let store = try f.store(), id = Item.paper().id
            try await store.create(.paper())
            func attach(_ text: String) async throws {
                let file = f.base.appending(path: UUID().uuidString)
                try Data(text.utf8).write(to: file)
                _ = try await store.attach(file, to: id, as: "Paper.pdf", kind: .pdf)
            }
            try await attach("downloaded")
            try await attach("downloaded")
            #expect(inTrash(f).isEmpty)
            try f.write("downloaded, with my highlights", .arxiv, id, "Paper.pdf")
            try await attach("downloaded")
            #expect(inTrash(f).compactMap(text) == ["downloaded, with my highlights"])
            #expect(f.read(.arxiv, id, "Paper.pdf") == "downloaded")
        }
    }

    @Test func promptsChangedElsewhereAreNotUndone() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone")
            try await mac.saveCustomPrompts([.paper: "p1", .idea: "i1"])
            _ = try await mac.customPrompts()
            try await phone.saveCustomPrompts([.paper: "p1", .idea: "i2, long and careful", .brief: "b1"])
            try await mac.saveCustomPrompts([.paper: "p2", .idea: "i1"])
            #expect(try await mac.customPrompts() == [.paper: "p2", .idea: "i2, long and careful", .brief: "b1"])
            try await phone.saveCustomPrompts([.paper: "p3 from the phone"])
            try await mac.saveCustomPrompts([.paper: "p4 from the Mac"])
            #expect(try await mac.customPrompts() == [.paper: "p4 from the Mac"])
            let folder = f.folder.appending(path: ".marginalia")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { $0 != "prompts.json" && text(folder.appending(path: $0))?.contains("p3 from the phone") == true })
        }
    }
}
