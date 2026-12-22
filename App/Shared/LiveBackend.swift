import AppState
import Foundation
import MarginaliaAI
import MarginaliaCore
import MarginaliaEngine
import MarginaliaSources
import MarginaliaStore
import OSLog
import Synchronization

/// Production backend; created before a folder is open so AppModel persists across folder changes.
final class LiveBackend: LibraryBackend {
    private struct Open { var store: LibraryStore, engine: LibraryEngine, relay: Task<Void, Never> }
    private let current = Mutex<Open?>(nil)
    // In-flight open task; concurrent reads await this before checking isOpen.
    private let opening = Mutex<Task<Bool, Never>?>(nil)
    private let listeners = Mutex<[UUID: AsyncStream<LibraryChange>.Continuation]>([:])
    private let ai: AIWriter
    private let sources = SourceReader()
    nonisolated(unsafe) private let defaults: UserDefaults
    private let fixed: (folder: URL, index: URL)?
    private static let log = Logger(subsystem: "me.anugunj.marginalia", category: "app")

    init(ai: AIWriter = AIWriter(), defaults: UserDefaults = .standard, fixed: (folder: URL, index: URL)? = nil) {
        self.ai = ai; self.defaults = defaults; self.fixed = fixed
    }

    var isOpen: Bool { current.withLock { $0 != nil } }

    // MARK: - Opening

    private func openFolder() async -> Bool {
        guard let folder = fixed?.folder ?? LibraryFolder.resolve(defaults: defaults) else { return false }
        do { try await open(folder, index: fixed?.index ?? Self.index); return true } catch { Self.log.error("Couldn't open the library: \(error)"); return false }
    }

    /// Starts opening the saved folder early so initial UI queries wait instead of seeing an empty state.
    @discardableResult func beginOpening() -> Task<Bool, Never> {
        opening.withLock { task in
            if let task { return task }
            let new = Task { await openFolder() }
            task = new
            return new
        }
    }

    func openSaved() async -> Bool {
        if isOpen { return true }
        let task = beginOpening()
        defer { opening.withLock { if $0 == task { $0 = nil } } }
        return await task.value
    }

    private func isReady() async -> Bool {
        if !isOpen, let task = opening.withLock({ $0 }) { _ = await task.value }
        return isOpen
    }

    func open(_ folder: URL) async throws {
        try await open(folder, index: Self.index)
    }

    private static let index = URL.applicationSupportDirectory.appending(path: "Marginalia/Index", directoryHint: .isDirectory)

    private func open(_ folder: URL, index: URL) async throws {
        let store = try LibraryStore(folder: folder, indexDirectory: index, deviceID: deviceID)
        let engine = LibraryEngine(store: store, sources: sources, ai: ai, deviceID: deviceID) { await store.storage() }
        let relay = Task { [weak self] in for await change in engine.changes() { self?.send(change) } }
        let old = current.withLock { open in defer { open = Open(store: store, engine: engine, relay: relay) }; return open }
        old?.relay.cancel()
        old?.engine.pauseAll()
        send(.everything)
        try await store.refresh()
        send(.everything)
        await wake()
    }

    private var deviceID: String {
        if let id = defaults.string(forKey: "device.id") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "device.id")
        return id
    }

    // MARK: - Lifecycle

    func wake() async {
        guard let open = current.withLock({ $0 }) else { return }
        try? await open.store.refresh()
        #if os(iOS)
        if let inbox = SharedInbox.directory { await open.engine.importShared(from: inbox) }
        #endif
        await open.engine.resume()
        let last = defaults.object(forKey: "evicted.at") as? Date ?? .distantPast
        if last.timeIntervalSinceNow < -86_400 {
            defaults.set(Date.now, forKey: "evicted.at")
            Task(priority: .background) { _ = try? await open.store.evict(unopenedFor: 30) }
        }
    }

    func finish(by deadline: Date) async -> Bool {
        guard let engine = current.withLock({ $0?.engine }) else { return true }
        return await engine.drain(deadline: deadline)
    }

    func pause() { current.withLock { $0?.engine }?.pauseAll() }

    // MARK: - LibraryBackend

    private func engine() async throws -> LibraryEngine {
        _ = await isReady()
        guard let engine = current.withLock({ $0?.engine }) else { throw AppFailure(.notFound, "Choose your Research folder first.") }
        return engine
    }
    private func send(_ change: LibraryChange) { listeners.withLock { for listener in $0.values { listener.yield(change) } } }

    func changes() -> AsyncStream<LibraryChange> {
        AsyncStream { continuation in
            let key = UUID()
            listeners.withLock { $0[key] = continuation }
            continuation.onTermination = { [weak self] _ in self?.listeners.withLock { $0[key] = nil } }
        }
    }

    func rows(_ filter: LibraryFilter) async throws -> [ItemRow] { await isReady() ? try await self.engine().rows(filter) : [] }
    func sidebar() async throws -> SidebarInfo { await isReady() ? try await self.engine().sidebar() : SidebarInfo() }
    func detail(_ id: ItemID) async throws -> ItemDetail? { await isReady() ? try await self.engine().detail(id) : nil }
    func search(_ query: String) async throws -> [SearchHit] { await isReady() ? try await self.engine().search(query) : [] }
    func brief() async throws -> String { await isReady() ? try await self.engine().brief() : "" }
    func digest() async throws -> LibraryDigest? { await isReady() ? try await self.engine().digest() : nil }
    func outdatedRelevanceCount() async throws -> Int { await isReady() ? try await self.engine().outdatedRelevanceCount() : 0 }
    func linkedFolders() async -> [LinkedFolder] { await (try? await engine())?.linkedFolders() ?? [] }
    func storage() async -> StorageInfo { await (try? await engine())?.storage() ?? StorageInfo() }

    func sourceText(_ id: ItemID) async throws -> SourceText? { try await self.engine().sourceText(id) }
    func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL { try await self.engine().fileURL(id, fileName) }
    func add(_ input: AddInput) async throws -> [AddResult] { try await self.engine().add(input) }
    func rename(_ id: ItemID, to title: String?) async throws { try await self.engine().rename(id, to: title) }
    func setTags(_ id: ItemID, _ tags: [String]?) async throws { try await self.engine().setTags(id, tags) }
    func setProjects(_ id: ItemID, _ projects: [String]) async throws { try await self.engine().setProjects(id, projects) }
    func saveNotes(_ id: ItemID, _ text: String, basedOn: String?) async throws { try await self.engine().saveNotes(id, text, basedOn: basedOn) }
    func delete(_ id: ItemID) async throws { try await self.engine().delete(id) }
    func retry(_ id: ItemID) async throws { try await self.engine().retry(id) }
    func redo(_ id: ItemID, from stage: Stage) async throws { try await self.engine().redo(id, from: stage) }
    func addToIdea(_ id: ItemID, _ input: IdeaInput) async throws { try await self.engine().addToIdea(id, input) }
    func addReferenceToLibrary(_ reference: Reference) async throws -> AddResult { try await self.engine().addReferenceToLibrary(reference) }
    func saveBrief(_ text: String, basedOn: String?) async throws { try await self.engine().saveBrief(text, basedOn: basedOn) }
    func briefUsesPrivateFolder() async -> Bool { await (try? await engine())?.briefUsesPrivateFolder() ?? false }
    func rewriteBrief() async throws -> String { try await self.engine().rewriteBrief() }
    func refreshOutdatedRelevance() async throws { try await self.engine().refreshOutdatedRelevance() }
    func linkFolder(_ url: URL, neverSend: Bool) async throws { try await self.engine().linkFolder(url, neverSend: neverSend) }
    func updateLinkedFolder(_ folder: LinkedFolder) async throws { try await self.engine().updateLinkedFolder(folder) }
    func unlinkFolder(_ id: String) async throws { try await self.engine().unlinkFolder(id) }
    func setPrompt(_ text: String?, for kind: PromptKind) async throws { try await self.engine().setPrompt(text, for: kind) }
    func freeUpSpace() async throws -> Int64 { try await self.engine().freeUpSpace() }
    func prompts() async throws -> [PromptInfo] { await isReady() ? try await self.engine().prompts() : ai.prompts(with: [:]) }

    // Keys and models work without an open folder; routing through engine wakes items waiting on a key.
    func hasKey(_ provider: Provider) -> Bool { ai.hasKey(provider) }
    func setKey(_ key: String?, for provider: Provider) async throws {
        if let engine = try? await engine() { try await engine.setKey(key, for: provider) } else { try ai.setKey(key, for: provider) }
    }
    func checkKey(_ key: String, for provider: Provider) async throws { try await ai.checkKey(key, for: provider) }
    func models(for provider: Provider) async throws -> [ModelInfo] { try await ai.models(for: provider) }
    func choice(for task: AITask) -> ModelChoice? { ai.choice(for: task) }
    func setChoice(_ choice: ModelChoice?, for task: AITask) async {
        if let engine = try? await engine() { await engine.setChoice(choice, for: task) } else { ai.setChoice(choice, for: task) }
    }
}
