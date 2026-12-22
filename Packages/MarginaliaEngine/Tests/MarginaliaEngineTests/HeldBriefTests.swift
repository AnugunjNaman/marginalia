import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

@Suite(.timeLimit(.minutes(2))) struct HeldBrief {
    private struct Devices { var mac: Rig, phone: Rig, folder: LinkedFolder }
    // Trailing newline tests exact-text hold hashing.
    private static let brief = "SECRET brief\n"

    private func devices() async throws -> Devices {
        let mac = Rig(ai: FakeAI { $0.brief = { _, _ in Self.brief } }, device: "mac")
        let phone = Rig(time: mac.time, store: FakeStore(sharing: mac.store), device: "phone")
        let folder = LinkedFolder(id: "f", name: "f", path: "/nowhere/f")
        mac.store.state.withLock { $0.folders = [folder] }
        for id in mac.fill(900..<902, .research, folder: "f", name: "Linked") { mac.store.state.withLock { $0.texts[id] = SourceText(markdown: "words", kind: .importedFile) } }
        #expect(try await mac.engine.rewriteBrief() == Self.brief)
        #expect(await phone.engine.linkedFolders().isEmpty)
        return Devices(mac: mac, phone: phone, folder: folder)
    }
    private func hide(_ d: Devices, unlinked: Bool = false) async throws {
        if unlinked { return try await d.mac.engine.unlinkFolder("f") }
        var folder = d.folder
        folder.neverSend = true
        try await d.mac.engine.updateLinkedFolder(folder)
    }
    private func hears(_ rig: Rig) -> Bool { rig.ai.heard.withLock { $0.contains { $0.contains("SECRET") } } }
    private var held: String { Coding.hash(Self.brief) }

    @Test(arguments: [false, true]) func thePhoneHoldsItBackToo(unlinked: Bool) async throws {
        let d = try await devices()
        #expect(await !d.phone.engine.briefUsesPrivateFolder())
        try await hide(d, unlinked: unlinked)
        #expect(d.mac.store.state.withLock { $0.held } == held)
        #expect(await d.mac.engine.briefUsesPrivateFolder())
        #expect(await d.phone.engine.briefUsesPrivateFolder())
        d.phone.fill(0..<8)
        let link = try await d.phone.add("https://example.com/a")
        let idea = try await d.phone.engine.add(.idea("An idea")).first!.id
        await eventually { d.phone.isFinished(link) && d.phone.isFinished(idea) }
        await d.phone.settle()
        await d.mac.settle()
        #expect(!hears(d.phone) && !hears(d.mac))
        #expect(d.phone.ai.count("draft") == 1)
        #expect(d.phone.ai.count("relevance") == 0)
        #expect(d.phone.ai.count("digest") + d.mac.ai.count("digest") == 1)
        #expect(d.phone.store.item(link)?.stages[.relevance]?.status == .skipped)
        try await d.phone.engine.saveBrief("What I wrote", basedOn: Self.brief)
        #expect(d.mac.store.state.withLock { $0.held } == nil)
        #expect(await !d.phone.engine.briefUsesPrivateFolder())
        #expect(await !d.mac.engine.briefUsesPrivateFolder())
        await eventually { d.phone.store.ai(link).relevance != nil }
        #expect(d.phone.ai.heard.withLock { $0.contains("What I wrote") } && !hears(d.phone))
    }

    @Test func rewritingReleasesIt() async throws {
        let d = try await devices()
        try await hide(d)
        let own = try await d.mac.engine.add(.files([try makeFile("My own words", "md")]))[0].id
        await eventually { d.mac.isFinished(own) }
        d.mac.ai.set { $0.brief = { _, _ in "Clean" } }
        #expect(try await d.mac.engine.rewriteBrief() == "Clean")
        #expect(d.mac.store.state.withLock { $0.held } == nil)
        #expect(await !d.phone.engine.briefUsesPrivateFolder())
    }

    @Test func allowingTheFolderReleasesIt() async throws {
        let d = try await devices()
        try await hide(d)
        let link = try await d.phone.add("https://example.com/a")
        await eventually { d.phone.isFinished(link) }
        #expect(d.phone.ai.count("relevance") == 0)
        try await d.mac.engine.updateLinkedFolder(d.folder)
        #expect(d.mac.store.state.withLock { $0.held } == nil)
        #expect(await !d.phone.engine.briefUsesPrivateFolder())
        await d.phone.engine.resume()
        await eventually { d.phone.store.ai(link).relevance != nil }
    }

    @Test func anUnreadableMarkerCountsAsHeld() async throws {
        let d = try await devices()
        d.mac.store.state.withLock { $0.heldFailure = AppFailure(.temporary, "Still in iCloud.") }
        #expect(await d.phone.engine.briefUsesPrivateFolder())
        d.phone.fill(0..<8)
        let link = try await d.phone.add("https://example.com/a")
        let idea = try await d.phone.engine.add(.idea("An idea")).first!.id
        await eventually { d.phone.store.status(link)[.relevance] == .failed && d.phone.store.status(idea)[.draft] == .failed }
        await d.phone.settle()
        #expect(d.phone.store.item(link)?.stages[.relevance]?.failure?.retriesAutomatically == true)
        #expect(!hears(d.phone) && d.phone.ai.count("draft") == 0 && d.phone.ai.count("digest") == 0)
        d.mac.store.state.withLock { $0.heldFailure = nil }
        d.phone.time.advance(3600)
        await d.phone.engine.resume()
        await eventually { d.phone.isFinished(link) && d.phone.isFinished(idea) }
        #expect(hears(d.phone))
    }

    // Hold marker for an unsynced brief must not be cleared by another device.
    @Test func onlyAnEditReleasesIt() async throws {
        let d = try await devices()
        d.mac.store.state.withLock { $0.held = Coding.hash("A brief that is still on its way") }
        await d.phone.engine.resume()
        await d.mac.engine.resume()
        #expect(d.mac.store.state.withLock { $0.held } == Coding.hash("A brief that is still on its way"))
        try await hide(d)
        try await d.phone.engine.saveBrief(Self.brief, basedOn: Self.brief)
        #expect(d.mac.store.state.withLock { $0.held } == held)
        // Trimming whitespace keeps the hold and updates its hash.
        try await d.phone.engine.saveBrief("SECRET brief", basedOn: Self.brief)
        #expect(d.mac.store.state.withLock { $0.held } == Coding.hash("SECRET brief"))
        #expect(await d.phone.engine.briefUsesPrivateFolder())
        #expect(await d.mac.engine.briefUsesPrivateFolder())
    }

    @Test func markedAtTheNextLaunchIfItWasInterrupted() async throws {
        let d = try await devices()
        d.mac.store.state.withLock { $0.failing = ["holdBrief"] }
        try await hide(d)
        #expect(d.mac.store.state.withLock { $0.held } == nil)
        #expect(await d.mac.engine.briefUsesPrivateFolder())
        d.mac.store.state.withLock { $0.failing = [] }
        await d.mac.engine.resume()
        #expect(d.mac.store.state.withLock { $0.held } == held)
        #expect(await d.phone.engine.briefUsesPrivateFolder())
    }

    @Test(arguments: [false, true]) func theDigestOfTheOtherDevice(editedAtOnce: Bool) async throws {
        let d = try await devices()
        d.phone.ai.set { $0.digest = { _, _ in LibraryDigest(text: "SECRET digest", itemIDs: []) } }
        d.mac.ai.set { $0.digest = { _, _ in LibraryDigest(text: "Clean, by the Mac", itemIDs: []) } }
        d.phone.fill(0..<8)
        await d.phone.settle()
        #expect(d.phone.digest?.text == "SECRET digest")
        d.phone.ai.set { $0.digest = { _, _ in LibraryDigest(text: "Clean, by the phone", itemIDs: []) } }
        for rig in [d.mac, d.phone] { rig.ai.heard.withLock { $0 = [] } }
        try await hide(d)
        if editedAtOnce { try await d.mac.engine.saveBrief("Mine", basedOn: Self.brief) }
        for _ in 0..<3 { await d.mac.settle(); await d.phone.settle() }
        #expect(d.mac.digest?.text.hasPrefix("Clean") == true)
        #expect(d.mac.ai.count("digest") + d.phone.ai.count("digest") == 2)
        for rig in [d.mac, d.phone] {
            let idea = try await rig.engine.add(.idea("An idea on \(rig.engine.coordinator.device)")).first!.id
            await eventually { rig.isFinished(idea) }
            #expect(!hears(rig))
        }
    }
}
