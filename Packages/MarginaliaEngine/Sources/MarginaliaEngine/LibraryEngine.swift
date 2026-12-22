import Foundation
import MarginaliaCore
import Synchronization

/// Concrete `LibraryBackend` managing storage, ingestion, and background processing.
public final class LibraryEngine: LibraryBackend {
    let coordinator: Coordinator
    private let store: any LibraryStoring
    private let ai: any AIWriting
    private let hub = ChangeHub()
    private let clock: EngineClock
    private let storageInfo: @Sendable () async -> StorageInfo
    private let listeners: [Task<Void, Never>]
    // Serializes `pauseAll()` so a following `resume()`/`drain()` waits for it.
    private let pausing = Mutex<Task<Void, Never>?>(nil)

    public convenience init(store: any LibraryStoring, sources: any SourceReading, ai: any AIWriting, deviceID: String,
                            storageInfo: @escaping @Sendable () async -> StorageInfo) {
        #if os(iOS)
        let limit = 2
        #else
        let limit = 3
        #endif
        self.init(store: store, sources: sources, ai: ai, deviceID: deviceID, storageInfo: storageInfo,
                  clock: .system, network: NetworkState.live(), limit: limit)
    }

    init(store: any LibraryStoring, sources: any SourceReading, ai: any AIWriting, deviceID: String,
         storageInfo: @escaping @Sendable () async -> StorageInfo, clock: EngineClock, network: AsyncStream<NetworkState>, limit: Int) {
        self.store = store; self.ai = ai; self.storageInfo = storageInfo; self.clock = clock
        let coordinator = Coordinator(store: store, sources: sources, ai: ai, device: deviceID, clock: clock, hub: hub, limit: limit)
        self.coordinator = coordinator
        let changes = store.changes()
        listeners = [
            Task { for await state in network { await coordinator.networkChanged(state) } },
            Task { for await change in changes { await coordinator.storeChanged(change) } },
        ]
    }

    deinit { listeners.forEach { $0.cancel() } }

    // MARK: - Lifecycle

    public func resume() async {
        await pausing.withLock { $0 }?.value
        await coordinator.resume()
    }

    /// Runs background work until idle or `deadline`; returns true if no finishable work remains.
    /// Cancelling or calling `resume()` stops waiting without cancelling in-flight work.
    public func drain(deadline: Date) async -> Bool {
        await pausing.withLock { $0 }?.value
        return await coordinator.drain(deadline: deadline)
    }

    /// Cancels running work and releases this device's stage claims.
    public func pauseAll() {
        pausing.withLock { previous in
            previous = Task { [previous, coordinator] in await previous?.value; await coordinator.pause() }
        }
    }

    /// Imports JSON notes left by the share extension, removing each file only after it is saved.
    public func importShared(from directory: URL) async {
        struct Shared: Decodable { var text: String; var addedAt: Date }
        _ = try? await coordinator.lock.run("shared") { [coordinator] in
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            let shared = files.filter { $0.pathExtension.lowercased() == "json" }.compactMap { file -> (URL, Shared)? in
                // Leave unreadable files for a later pass in case they are still being written.
                guard let data = try? Data(contentsOf: file), let note = try? Self.sharedDecoder.decode(Shared.self, from: data) else { return nil }
                return (file, note)
            }
            await withTaskGroup(of: Void.self) { group in
                for (file, note) in shared.sorted(by: { $0.1.addedAt < $1.1.addedAt }) {
                    group.addTask {
                        do {
                            switch AddPreview(note.text) {
                            case .empty: break
                            case .link: _ = try await coordinator.addLinks(note.text, at: note.addedAt, level: .normal)
                            case .idea(let text):
                                let key = Coding.hash(file.lastPathComponent + text)
                                _ = try await coordinator.addIdea(.text(text), at: note.addedAt, level: .normal, key: key)
                            }
                            try FileManager.default.removeItem(at: file)
                        } catch { coordinator.log.error("A shared note stays for the next launch: \(error.localizedDescription, privacy: .private)") }
                    }
                }
            }
        }
    }

    private static let sharedDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        return decoder
    }()

    public func rescanLinkedFolders() async { await coordinator.rescanFolders() }

    // MARK: - Reading

    public func rows(_ filter: LibraryFilter) async throws -> [ItemRow] { try await store.rows(filter) }
    public func sidebar() async throws -> SidebarInfo { try await store.sidebar() }
    public func detail(_ id: ItemID) async throws -> ItemDetail? { try await store.detail(id) }
    public func sourceText(_ id: ItemID) async throws -> SourceText? { try await store.text(id) }
    public func changes() -> AsyncStream<LibraryChange> { hub.stream() }

    public func search(_ query: String) async throws -> [SearchHit] {
        guard let query = query.nonBlank?.trimmed else { return [] }
        return try await store.search(query, limit: 60)
    }

    public func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL {
        // Linked files are stored in place; open the original URL.
        if let item = try await store.detail(id)?.item, item.linkedFolderID != nil, let url = item.url {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw AppFailure(.notFound, "\(url.lastPathComponent) is in a folder on your Mac and can't be opened here.")
            }
            return url
        }
        return try await store.fileURL(id, fileName)
    }

    // MARK: - Adding

    public func add(_ input: AddInput) async throws -> [AddResult] {
        await coordinator.scheduler.unpause()
        switch input {
        case .link(let text): return try await coordinator.addLinks(text, at: clock.now(), level: .user)
        case .idea(let text):
            guard !text.isBlank else { throw AppFailure(.other, "Write something first.") }
            return [try await coordinator.addIdea(.text(text), at: clock.now(), level: .user)]
        case .recording(let file, let duration):
            return [try await coordinator.addIdea(.recording(file, duration: duration), at: clock.now(), level: .user)]
        case .files(let urls): return try await coordinator.addFiles(urls)
        }
    }

    public func addToIdea(_ id: ItemID, _ input: IdeaInput) async throws {
        await coordinator.scheduler.unpause()
        try await coordinator.addToIdea(id, input)
    }

    public func addReferenceToLibrary(_ reference: Reference) async throws -> AddResult {
        await coordinator.scheduler.unpause()
        return try await coordinator.addReference(reference)
    }

    // MARK: - Editing

    public func rename(_ id: ItemID, to title: String?) async throws {
        try await edit(id) { [now = clock.now()] in $0.titleOverride = title?.nonBlank?.trimmed; $0.updatedAt = now }
    }

    public func setTags(_ id: ItemID, _ tags: [String]?) async throws {
        try await edit(id) { [now = clock.now()] in $0.tags = tags.map(Self.tidy); $0.updatedAt = now }
    }

    public func setProjects(_ id: ItemID, _ projects: [String]) async throws {
        try await edit(id) { [now = clock.now()] in $0.projects = Self.tidy(projects); $0.updatedAt = now }
    }

    public func saveNotes(_ id: ItemID, _ text: String, basedOn: String?) async throws {
        try await whileItExists(id) { try await $0.saveNotes(id, text, basedOn: basedOn) }
    }

    private func edit(_ id: ItemID, _ change: @escaping @Sendable (inout UserFields) -> Void) async throws {
        try await whileItExists(id) { try await $0.updateUser(id, change) }
    }

    // Prevent late editor saves from recreating deleted items.
    private func whileItExists(_ id: ItemID, _ write: @escaping @Sendable (any LibraryStoring) async throws -> Void) async throws {
        try await coordinator.lock.run(id) { [store] in
            guard await store.exists(id) else { throw Coordinator.gone }
            try await write(store)
        }
        await coordinator.changed([id])
    }

    private static func tidy(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.map(\.trimmed).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    public func delete(_ id: ItemID) async throws { try await coordinator.delete(id) }

    // MARK: - Work

    public func retry(_ id: ItemID) async throws {
        await coordinator.scheduler.unpause()
        try await coordinator.retry(id)
    }

    public func redo(_ id: ItemID, from stage: Stage) async throws {
        await coordinator.scheduler.unpause()
        try await coordinator.redo(id, from: stage)
    }

    // MARK: - Research

    public func brief() async throws -> String { try await store.brief() }
    public func saveBrief(_ text: String, basedOn: String?) async throws { try await coordinator.saveBrief(text, basedOn: basedOn) }
    public func briefUsesPrivateFolder() async -> Bool { await coordinator.briefUsesPrivateFolder() }
    public func rewriteBrief() async throws -> String { try await coordinator.rewriteBrief() }
    public func digest() async throws -> LibraryDigest? { try await store.digest().flatMap { $0.text.isBlank ? nil : $0 } }
    public func outdatedRelevanceCount() async throws -> Int { try await coordinator.outdated().count }
    public func refreshOutdatedRelevance() async throws {
        await coordinator.scheduler.unpause()
        try await coordinator.refreshOutdated()
    }

    public func linkedFolders() async -> [LinkedFolder] { await store.linkedFolders() }
    public func linkFolder(_ url: URL, neverSend: Bool) async throws { try await coordinator.linkFolder(url, neverSend: neverSend) }
    public func updateLinkedFolder(_ folder: LinkedFolder) async throws { try await coordinator.updateFolder(folder) }
    public func unlinkFolder(_ id: String) async throws { try await coordinator.unlinkFolder(id) }

    // MARK: - Settings

    public func hasKey(_ provider: Provider) -> Bool { ai.hasKey(provider) }

    public func checkKey(_ key: String, for provider: Provider) async throws { try await ai.checkKey(key.trimmed, for: provider) }

    public func setKey(_ key: String?, for provider: Provider) async throws {
        try ai.setKey(key?.nonBlank?.trimmed, for: provider)
        if key?.nonBlank != nil { await coordinator.keyChanged(for: nil) }
    }

    public func models(for provider: Provider) async throws -> [ModelInfo] { try await ai.models(for: provider) }
    public func choice(for task: AITask) -> ModelChoice? { ai.choice(for: task) }

    public func setChoice(_ choice: ModelChoice?, for task: AITask) async {
        ai.setChoice(choice, for: task)
        if choice != nil { await coordinator.keyChanged(for: task) }
    }

    public func prompts() async throws -> [PromptInfo] { ai.prompts(with: try await store.customPrompts()) }

    public func setPrompt(_ text: String?, for kind: PromptKind) async throws {
        var custom = try await store.customPrompts()
        let standard = ai.prompts(with: [:]).first { $0.kind == kind }?.defaultText
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Clear custom override when equal to default so future default prompt updates apply.
        custom[kind] = text == nil || text == "" || text == standard ? nil : text
        try await store.saveCustomPrompts(custom)
        ai.usePrompts(custom)
    }

    public func storage() async -> StorageInfo { await storageInfo() }
    public func freeUpSpace() async throws -> Int64 { try await store.evict(unopenedFor: 1) }
}
