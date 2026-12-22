import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaStore

@Suite struct CustomPrompts {
    func file(_ f: Fixture, _ name: String = "prompts.json") -> URL { f.folder.appending(path: ".marginalia/" + name) }
    func text(_ f: Fixture, _ name: String = "prompts.json") -> String? { (try? Data(contentsOf: file(f, name))).map { String(decoding: $0, as: UTF8.self) } }
    func put(_ text: String, _ f: Fixture, _ name: String = "prompts.json", at date: Date? = nil) throws {
        try Data(text.utf8).write(to: file(f, name), options: .atomic)
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file(f, name).path) }
    }

    @Test func savesReadsAndSyncs() async throws {
        try await withFixture { f in
            let mac = try f.store("mac"), phone = try f.store("phone")
            #expect(try await mac.customPrompts() == [:])
            let mine: [PromptKind: String] = [.paper: "Focus on \"proofs\".\nBe brief – naïve is fine.", .idea: "Challenge me."]
            try await mac.saveCustomPrompts(mine)
            #expect(try await mac.customPrompts() == mine)
            #expect(try await phone.customPrompts() == mine)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file(f))) as? [String: Any])
            #expect(json["schema"] as? Int == 1 && (json["prompts"] as? [String: String])?["paper"] == mine[.paper])
            try await phone.saveCustomPrompts([.paper: "Other"])
            #expect(try await mac.customPrompts() == [.paper: "Other"])
            try await mac.saveCustomPrompts([:])
            #expect(text(f) == nil)
            #expect(try await phone.customPrompts() == [:])
            try await mac.saveCustomPrompts([:])
        }
    }

    @Test func promptsOfANewerAppAreKept() async throws {
        try await withFixture { f in
            let store = try f.store()
            try put(#"{"schema": 1, "prompts": {"paper": "p", "podcast": "later"}}"#, f)
            #expect(try await store.customPrompts() == [.paper: "p"])
            try await store.saveCustomPrompts([.brief: "b"])
            #expect(try Decoded<PromptsFile>(Data(contentsOf: file(f))).value?.prompts == ["brief": "b", "podcast": "later"])
            try await store.saveCustomPrompts([:])
            #expect(try Decoded<PromptsFile>(Data(contentsOf: file(f))).value?.prompts == ["podcast": "later"])

            let future = #"{"schema": 2, "prompts": {"paper": "p2"}}"#
            try put(future, f)
            #expect(try await store.customPrompts() == [.paper: "p2"])
            await #expect(throws: AppFailure.newerPrompts) { try await store.saveCustomPrompts([.paper: "x"]) }
            #expect(text(f) == future)
            try put(#"{"schema": 3, "prompts": ["new shape"]}"#, f)
            await #expect(throws: AppFailure.newerPrompts) { try await store.customPrompts() }
        }
    }

    @Test func damagedTextIsKept() async throws {
        try await withFixture { f in
            let store = try f.store()
            try await store.saveCustomPrompts([.paper: "good"])
            try put(#"{"prompts": {"paper": "words I care ab"#, f)
            #expect(try await store.customPrompts() == [.paper: "good"])
            #expect(try await f.store("fresh").customPrompts() == [:])
            #expect(text(f)?.contains("words I care ab") == true)
            try await store.saveCustomPrompts([.paper: "new"])
            try put(#"{"prompts": {"paper": "words I care of"#, f)
            try await store.saveCustomPrompts([.paper: "newer"])
            let kept = try FileManager.default.contentsOfDirectory(atPath: f.folder.appending(path: ".marginalia").path).filter { $0.hasPrefix("prompts (damaged") }
            #expect(Set(kept.compactMap { text(f, $0)?.suffix(2) }) == ["ab", "of"])
            #expect(try await store.customPrompts() == [.paper: "newer"])
        }
    }

    @Test func aFileStillInICloudIsNotAnEmptyOne() async throws {
        try await withFixture { f in
            let fake = InTheCloud.FakeCloud()
            let mac = try f.store("mac") { $0.cloud = fake.cloud }
            try await mac.saveCustomPrompts([.paper: "p"])
            fake.online.withLock { $0 = false }
            fake.away.withLock { $0 = ["prompts.json"] }
            let phone = try f.store("phone") { $0.cloud = fake.cloud }
            await #expect(throws: AppFailure.stillInCloud) { try await phone.customPrompts() }
            await #expect(throws: AppFailure.stillInCloud) { try await phone.saveCustomPrompts([.idea: "i"]) }
            #expect(try await mac.customPrompts() == [.paper: "p"])
            fake.online.withLock { $0 = true }
            #expect(try await phone.customPrompts() == [.paper: "p"])
            fake.away.withLock { $0 = ["prompts.json"] }
            let slow = try f.store("slow") { $0.cloud = fake.cloud; $0.cloud.waitForDownload = { _ in try await Task.sleep(for: .seconds(60)) }; $0.settingWait = .milliseconds(150) }
            let took = await ContinuousClock().measure { await #expect(throws: AppFailure.stillInCloud) { try await slow.customPrompts() } }
            #expect(took < .seconds(5))
        }
    }

    @Test func aMissingLibraryIsNotAnEmptyOne() async throws {
        try await withFixture { f in
            let store = try f.store()
            try FileManager.default.moveItem(at: f.folder, to: f.base.appending(path: "Elsewhere"))
            await #expect(throws: AppFailure.self) { try await store.customPrompts() }
            await #expect(throws: AppFailure.self) { try await store.saveCustomPrompts([.paper: "p"]) }
        }
    }

    @Test func conflictsAreSettledPerPromptByDate() async throws {
        try await withFixture { f in
            let fake = InTheCloud.FakeCloud(), now = Date(timeIntervalSince1970: 1_760_000_000)
            var cloud = fake.cloud
            let waiting = Mutex([
                (#"{"schema": 1, "prompts": {"paper": "newest", "relevance": "only here"}}"#, now),
                (#"{"schema": 1, "prompts": {"paper": "oldest", "queries": "oldest", "podcast": "unknown"}}"#, now.addingTimeInterval(-900)),
            ])
            cloud.conflicts = { url in
                guard url.lastPathComponent == "prompts.json" else { return [] }
                return waiting.withLock { $0 }.map { text, date in Cloud.Conflict(read: { Data(text.utf8) }, resolve: { waiting.withLock { _ = $0.removeFirst() } }, modified: date) }
            }
            let store = try f.store { $0.cloud = cloud }
            try put(#"{"schema": 1, "prompts": {"paper": "older", "queries": "older"}}"#, f, at: now.addingTimeInterval(-60))
            try put(#"{"schema": 1, "prompts": {"idea": "from the copy", "queries": "copy"}}"#, f, "prompts 2.json", at: now.addingTimeInterval(-30))
            try await store.refresh()
            #expect(try await store.customPrompts() == [.paper: "newest", .relevance: "only here", .queries: "copy", .idea: "from the copy"])
            #expect(text(f)?.contains("podcast") == true && text(f, "prompts 2.json") == nil)
            #expect(waiting.withLock { $0.isEmpty })
        }
    }

    @Test func otherDevicesChangesAreNoticed() async throws {
        try await withFixture { f in
            let store = try f.store { $0.watches = true }
            try await store.refresh()
            try put(#"{"schema": 1, "prompts": {"idea": "copy"}}"#, f, "prompts 2.json")
            #expect(try await eventually { try await store.customPrompts() == [.idea: "copy"] })
        }
    }
}
