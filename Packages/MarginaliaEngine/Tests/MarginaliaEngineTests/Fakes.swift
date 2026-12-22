import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaEngine

let scratch = URL(filePath: "/private/tmp/claude-501/s/630656031214/scratchpad/engine/tests", directoryHint: .isDirectory)

func temporaryFolder() -> URL {
    let folder = scratch.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

func eventually(_ what: String = "", within seconds: Double = 20, sourceLocation: SourceLocation = #_sourceLocation,
                _ condition: () async throws -> Bool) async rethrows {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end {
        if try await condition() { return }
        try? await Task.sleep(for: .milliseconds(3))
    }
    Issue.record("Timed out waiting: \(what)", sourceLocation: sourceLocation)
}

func quiet(_ milliseconds: Int = 120) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

final class ManualClock: Sendable {
    private struct Sleeper { var due: Date; var continuation: CheckedContinuation<Void, any Error> }
    private struct State { var now = Date(timeIntervalSince1970: 1_800_000_000); var sleepers: [UUID: Sleeper] = [:]; var cancelled: Set<UUID> = [] }
    private let state = Mutex(State())

    var now: Date { state.withLock { $0.now } }
    var sleeping: Int { state.withLock { $0.sleepers.count } }
    var clock: EngineClock { EngineClock(now: { self.now }, sleep: { try await self.sleep($0) }) }

    private func sleep(_ seconds: TimeInterval) async throws {
        // Random jitter surfaces tests that advance the clock before a timer registers.
        try? await Task.sleep(for: .microseconds(Int.random(in: 0...3000)))
        let key = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelled.remove(key) != nil { return .failure(CancellationError()) }
                    if seconds <= 0 { return .success(()) }
                    state.sleepers[key] = Sleeper(due: state.now.addingTimeInterval(seconds), continuation: continuation)
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: key) { return sleeper }
                state.cancelled.insert(key); return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due = state.withLock { state in
            state.now += seconds
            let due = state.sleepers.filter { $0.value.due <= state.now }
            due.keys.forEach { state.sleepers[$0] = nil }
            return due.values.sorted { $0.due < $1.due }
        }
        due.forEach { $0.continuation.resume() }
    }
}

/// Uncancellable barrier for simulating hung async operations.
final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    var waiting: Int { state.withLock { $0.waiting.count } }
    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }
    func open() {
        let all = state.withLock { state in defer { state = (true, []) }; return state.waiting }
        all.forEach { $0.resume() }
    }
}

// MARK: - Store

/// In-memory store using JSON round-tripping so date precision matches disk.
final class FakeStore: LibraryStoring {
    struct State: Sendable {
        var items: [ItemID: Data] = [:]
        var users: [ItemID: UserFields] = [:]
        var outputs: [ItemID: Data] = [:]
        var ideas: [ItemID: Data] = [:]
        var notes: [ItemID: String] = [:]
        var texts: [ItemID: SourceText] = [:]
        var brief = ""
        var prompts: [PromptKind: String] = [:]
        var folders: [LinkedFolder] = []
        var digest: LibraryDigest?
        var hits: [ItemID] = []
        // Writes attempted against deleted item IDs.
        var ghosts: [String] = []
        var failing: Set<String> = []
        var briefFailure: AppFailure?
        var held: String?
        var heldFailure: AppFailure?
        var basedOn: [String: String?] = [:]
        var deviceValues: [String: String] = [:]
        var createDelay = Duration.zero
        var terms = ["RoPE", "QLoRA"]
        var log: [String] = []
        var history: [ItemID: [[Stage: StageState.Status]]] = [:]
    }
    final class Library: Sendable {
        private let state: Mutex<State>
        let listeners = Mutex<[AsyncStream<StoreChange>.Continuation]>([])
        init(_ state: State) { self.state = Mutex(state) }
        func withLock<T: Sendable>(_ body: (inout sending State) throws -> sending T) rethrows -> T { try state.withLock(body) }
    }
    let state: Library
    // Per-device linked folders and device values for secondary devices (nil on primary).
    private let own: Mutex<(folders: [LinkedFolder], values: [String: String])>?
    let folder: URL
    let now: @Sendable () -> Date
    // Invoked before cancellation check at the start of each store call.
    let hook = Mutex<(@Sendable (String) async -> Void)?>(nil)

    init(_ state: State = State(), folder: URL = temporaryFolder(), now: @escaping @Sendable () -> Date) {
        self.state = Library(state); self.folder = folder; self.now = now; own = nil
    }
    init(sharing store: FakeStore) {
        state = store.state; folder = store.folder; now = store.now
        own = Mutex(([], [:]))
    }
    func afterKill() -> FakeStore {
        let copy = temporaryFolder()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            try? FileManager.default.copyItem(at: folder.appending(path: name), to: copy.appending(path: name))
        }
        return FakeStore(state.withLock { $0 }, folder: copy, now: now)
    }

    private func pass(_ name: String) async throws {
        if Bool.random() { await Task.yield() } else { try? await Task.sleep(for: .microseconds(Int.random(in: 0...300))) }
        if let hook = hook.withLock({ $0 }) { await hook(name) }
        // Match real store cancellation behavior.
        try Task.checkCancellation()
        if state.withLock({ $0.log.append(name); return $0.failing.contains(name) }) { throw AppFailure(.other, "\(name) failed") }
    }
    private func send(_ id: ItemID) { state.listeners.withLock { for listener in $0 { listener.yield(.items([id])) } } }
    private static func encode(_ value: some Encodable) -> Data { try! Coding.encoder().encode(value) }
    private static func decode<T: Decodable>(_ data: Data) -> T { try! Coding.decoder().decode(T.self, from: data) }

    private func existing(_ id: ItemID, _ name: String, _ change: @Sendable (inout State) -> Void) async throws {
        try await pass(name)
        let isThere = state.withLock { state in
            if state.items[id] == nil { state.ghosts.append("\(name) \(id)"); return false }
            change(&state); return true
        }
        guard isThere else { throw AppFailure(.notFound, "gone") }
        send(id)
    }

    func item(_ id: ItemID) -> Item? { state.withLock { $0.items[id].map(Self.decode) } }
    func ai(_ id: ItemID) -> AIOutput { state.withLock { $0.outputs[id].map(Self.decode) } ?? AIOutput() }
    func idea(_ id: ItemID) -> Idea? { state.withLock { $0.ideas[id].map(Self.decode) } }
    func status(_ id: ItemID) -> [Stage: StageState.Status] { item(id)?.stages.mapValues(\.status) ?? [:] }
    var ids: Set<ItemID> { state.withLock { Set($0.items.keys) } }
    func put(_ item: Item) { state.withLock { $0.items[item.id] = Self.encode(item) }; send(item.id) }
    func put(_ output: AIOutput, _ id: ItemID) { state.withLock { $0.outputs[id] = Self.encode(output) }; send(id) }

    func detail(_ id: ItemID) async throws -> ItemDetail? {
        try await pass("detail")
        return state.withLock { state in
            state.items[id].map {
                ItemDetail(item: Self.decode($0), user: state.users[id] ?? .init(), ai: state.outputs[id].map(Self.decode) ?? .init(),
                           idea: state.ideas[id].map(Self.decode), notes: state.notes[id] ?? "")
            }
        }
    }
    func exists(_ id: ItemID) async -> Bool { state.withLock { $0.items[id] != nil } }
    @discardableResult func updateItem(_ id: ItemID, _ change: @Sendable (inout Item) -> Void) async throws -> Item {
        try await pass("updateItem")
        let new = state.withLock { state -> Item? in
            guard let data = state.items[id] else { state.ghosts.append("updateItem \(id)"); return nil }
            var item: Item = Self.decode(data)
            change(&item)
            state.items[id] = Self.encode(item)
            state.history[id, default: []].append(item.stages.mapValues(\.status))
            return Self.decode(state.items[id]!)
        }
        guard let new else { throw AppFailure(.notFound, "gone") }
        send(id)
        return new
    }
    func create(_ item: Item) async throws {
        try await pass("create")
        try await Task.sleep(for: state.withLock { $0.createDelay })
        state.withLock {
            if $0.items[item.id] != nil { Issue.record("Created twice: \(item.id)") }
            $0.items[item.id] = Self.encode(item)
        }
        send(item.id)
    }
    func updateUser(_ id: ItemID, _ change: @Sendable (inout UserFields) -> Void) async throws {
        try await existing(id, "updateUser") { var user = $0.users[id] ?? .init(); change(&user); $0.users[id] = user }
    }
    func updateAI(_ id: ItemID, _ change: @Sendable (inout AIOutput) -> Void) async throws {
        try await existing(id, "updateAI") { state in
            var output: AIOutput = state.outputs[id].map(Self.decode) ?? .init(); change(&output); state.outputs[id] = Self.encode(output)
        }
    }
    func updateIdea(_ id: ItemID, _ change: @Sendable (inout Idea) -> Void) async throws {
        try await existing(id, "updateIdea") { state in
            var idea: Idea = state.ideas[id].map(Self.decode) ?? .init(); change(&idea); state.ideas[id] = Self.encode(idea)
        }
    }
    func saveNotes(_ id: ItemID, _ text: String, basedOn: String?) async throws { try await existing(id, "saveNotes") { $0.notes[id] = text; $0.basedOn[id] = basedOn } }
    func carryOver(from old: ItemID, to new: ItemID) async throws {
        try await existing(new, "carryOver \(old)") { state in
            if (state.notes[new] ?? "").isEmpty { state.notes[new] = state.notes.removeValue(forKey: old) }
            if state.users[new] == nil { state.users[new] = state.users.removeValue(forKey: old) }
        }
    }
    func deviceValue(_ key: String) async -> String? { own?.withLock { $0.values[key] } ?? (own == nil ? state.withLock { $0.deviceValues[key] } : nil) }
    func setDeviceValue(_ value: String?, for key: String) async {
        if own != nil { own!.withLock { $0.values[key] = value } } else { state.withLock { $0.deviceValues[key] = value } }
    }
    func heldBrief() async throws -> String? {
        try await pass("heldBrief")
        return try state.withLock { if let failure = $0.heldFailure { throw failure }; return $0.held }
    }
    func holdBrief(_ hash: String?) async throws { try await pass("holdBrief"); state.withLock { $0.held = hash } }
    func saveText(_ id: ItemID, _ text: SourceText) async throws {
        var text = text; text.metadata = nil; text.pdf = nil
        try await existing(id, "saveText") { [text] in $0.texts[id] = text }
    }
    func text(_ id: ItemID) async throws -> SourceText? { try await pass("text"); return state.withLock { $0.texts[id] } }
    func attach(_ file: URL, to id: ItemID, as name: String, kind: MarginaliaCore.Attachment.Kind) async throws -> MarginaliaCore.Attachment {
        try await pass("attach")
        let place = folder.appending(path: id + "|" + name)
        try? FileManager.default.removeItem(at: place)
        try FileManager.default.moveItem(at: file, to: place)
        let bytes = try FileManager.default.attributesOfItem(atPath: place.path)[.size] as? Int64 ?? 0
        let attachment = MarginaliaCore.Attachment(kind: kind, fileName: name, bytes: bytes)
        try await existing(id, "attached") { state in
            var item: Item = Self.decode(state.items[id]!)
            item.attachments.removeAll { $0.fileName == name }
            item.attachments.append(attachment)
            state.items[id] = Self.encode(item)
        }
        return attachment
    }
    func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL {
        let place = folder.appending(path: id + "|" + fileName)
        guard FileManager.default.fileExists(atPath: place.path) else { throw AppFailure(.notFound, "no file") }
        return place
    }
    func delete(_ id: ItemID) async throws {
        try await existing(id, "delete") { $0.items[id] = nil; $0.outputs[id] = nil; $0.ideas[id] = nil; $0.texts[id] = nil; $0.notes[id] = nil; $0.users[id] = nil }
    }

    func rows(_ filter: LibraryFilter) async throws -> [ItemRow] {
        try await pass("rows")
        return state.withLock { state in
            state.items.values.map { Self.decode($0) as Item }.filter { if case .category(let c) = filter { $0.category == c } else { true } }.map { item in
                var activity = ItemRow.Activity.idle
                for stage in Stage.allCases.reversed() {
                    guard let state = item.stages[stage] else { continue }
                    switch state.status {
                    case .running, .pending: activity = .working(stage)
                    case .failed: activity = [.offline, .needsKey].contains(state.failure) ? .waiting(state.failure!) : .failed(stage, message: state.message ?? "")
                    case .done, .skipped: break
                    }
                }
                let tags = state.users[item.id]?.tags ?? state.outputs[item.id].flatMap { (Self.decode($0) as AIOutput).summary?.tags } ?? []
                return ItemRow(id: item.id, category: item.category, title: item.title, date: item.publishedAt, addedAt: item.addedAt, tags: tags,
                               activity: activity, linkedFolderID: item.linkedFolderID)
            }.sorted { $0.addedAt > $1.addedAt }
        }
    }
    func sidebar() async throws -> SidebarInfo {
        let rows = try await rows(.all)
        return SidebarInfo(tags: Set(rows.flatMap(\.tags)).sorted().map { ($0, 1) })
    }
    func search(_ query: String, limit: Int) async throws -> [SearchHit] {
        try await pass("search")
        let hits = state.withLock { $0.hits }
        return hits.prefix(limit).map { SearchHit(row: ItemRow(id: $0, category: .arxiv, title: ""), excerpt: "") }
    }
    // Intentionally includes private items to test engine filtering.
    func cards() async throws -> [LibraryCard] {
        try await pass("cards")
        return state.withLock { state in
            state.items.values.map { Self.decode($0) as Item }.sorted { ($0.addedAt, $0.id) < ($1.addedAt, $1.id) }.compactMap { item in
                let summary = state.outputs[item.id].flatMap { (Self.decode($0) as AIOutput).summary }
                let pitch = state.ideas[item.id].flatMap { (Self.decode($0) as Idea).drafts.last?.pitch }
                guard let gist = pitch ?? summary?.tldr ?? item.abstract else { return nil }
                return LibraryCard(id: item.id, category: item.category, title: item.title, gist: gist, keyTerms: summary?.keyTerms ?? [], projects: state.users[item.id]?.projects ?? [])
            }
        }
    }
    func digest() async throws -> LibraryDigest? { try await pass("digest"); return state.withLock { $0.digest } }
    func saveDigest(_ digest: LibraryDigest?) async throws { try await pass("saveDigest"); state.withLock { $0.digest = digest } }
    // Intentionally includes private items to test engine filtering.
    func passages(for query: String, in categories: Set<MarginaliaCore.Category>, excluding: Set<ItemID>, limit: Int) async throws -> [Passage] {
        try await pass("passages")
        return state.withLock { state in
            return state.items.values.map { Self.decode($0) as Item }.sorted { $0.id < $1.id }.filter { categories.contains($0.category) && !excluding.contains($0.id) }
                .compactMap { item in state.texts[item.id].map { Passage(itemID: item.id, title: item.title, category: item.category, text: $0.markdown) } }
        }
    }
    func keyTerms(limit: Int) async throws -> [String] { try await pass("keyTerms"); return state.withLock { $0.terms } }
    func unfinished() async throws -> [Item] {
        try await pass("unfinished")
        let now = now()
        return state.withLock { state in
            state.items.values.map { Self.decode($0) as Item }.filter { item in
                item.stages.values.contains { stage in
                    stage.status == .pending || (stage.status == .failed && stage.failure?.retriesAutomatically == true)
                        || (stage.status == .running && now.timeIntervalSince(stage.at ?? .distantPast) > 600)
                }
            }
        }
    }
    func brief() async throws -> String {
        try await pass("brief")
        return try state.withLock { if let failure = $0.briefFailure { throw failure }; return $0.brief }
    }
    func saveBrief(_ text: String, basedOn: String?) async throws { try await pass("saveBrief"); state.withLock { $0.brief = text; $0.basedOn["brief"] = basedOn } }
    func customPrompts() async throws -> [PromptKind: String] { try await pass("customPrompts"); return state.withLock { $0.prompts } }
    func saveCustomPrompts(_ prompts: [PromptKind: String]) async throws { try await pass("saveCustomPrompts"); state.withLock { $0.prompts = prompts } }
    func linkedFolders() async -> [LinkedFolder] { own?.withLock { $0.folders } ?? state.withLock { $0.folders } }
    func setLinkedFolders(_ folders: [LinkedFolder]) async throws { try await pass("setLinkedFolders"); if own != nil { own!.withLock { $0.folders = folders } } else { state.withLock { $0.folders = folders } } }
    func refresh() async throws { try await pass("refresh") }
    func changes() -> AsyncStream<StoreChange> { AsyncStream { continuation in state.listeners.withLock { $0.append(continuation) } } }
    func evict(unopenedFor days: Int) async throws -> Int64 { 0 }
}

// MARK: - Sources and AI

final class FakeSources: SourceReading {
    struct Handlers: Sendable {
        var resolve: @Sendable (URL) async throws -> URL = { $0 }
        var metadata: @Sendable (Link) async throws -> SourceMetadata = { link in
            switch link {
            case .arxiv(let id, _): SourceMetadata(title: "Paper \(id)", authors: ["A. Author"], abstract: "Abstract of \(id).", arxiv: ArxivInfo(id: id))
            case .tweet(let id, _): SourceMetadata(title: "Tweet \(id)", tweet: TweetInfo(authorName: "T", handle: "t", posts: [.init(id: id, text: "hello")]))
            case .web: SourceMetadata(title: "Page")
            }
        }
        var text: @Sendable (Link) async throws -> SourceText = { SourceText(markdown: "# Text\n\nWords of \($0.itemID)", kind: .article) }
        var pdf: @Sendable (Link) async throws -> URL = { _ in try makeFile("pdf bytes", "pdf") }
        var image: @Sendable (URL) async throws -> Data = { _ in Data([0x89, 0x50, 0x4E, 0x47, 1]) }
        var search: @Sendable (String) async throws -> [Reference] = { _ in [Reference(id: "arxiv-2101.00001", title: "Found on arXiv", url: URL(string: "https://arxiv.org/abs/2101.00001"))] }
        var file: @Sendable (URL) async throws -> SourceText = { SourceText(markdown: try String(contentsOf: $0, encoding: .utf8), kind: .importedFile) }
    }
    let handlers: Mutex<Handlers>
    let calls = Mutex<[String]>([])
    init(_ change: (inout Handlers) -> Void = { _ in }) { var h = Handlers(); change(&h); handlers = Mutex(h) }
    func set(_ change: (inout Handlers) -> Void) { handlers.withLock { change(&$0) } }
    private func note(_ call: String) -> Handlers { calls.withLock { $0.append(call) }; return handlers.withLock { $0 } }
    func count(_ prefix: String) -> Int { calls.withLock { $0.filter { $0.hasPrefix(prefix) }.count } }

    func resolve(_ url: URL) async throws -> URL { try await note("resolve \(url)").resolve(url) }
    func metadata(for link: Link) async throws -> SourceMetadata { try await note("metadata \(link.itemID)").metadata(link) }
    func text(for link: Link) async throws -> SourceText { try await note("text \(link.itemID)").text(link) }
    func pdf(for link: Link) async throws -> URL { try await note("pdf \(link.itemID)").pdf(link) }
    func image(at url: URL) async throws -> Data { try await note("image \(url)").image(url) }
    func searchArxiv(_ query: String, limit: Int) async throws -> [Reference] { try await note("search \(query) \(limit)").search(query) }
    func arxivEntries(ids: [String]) async throws -> [Reference] { [] }
    func text(ofFile url: URL) async throws -> SourceText { try await note("file \(url.lastPathComponent)").file(url) }
}

@Sendable func makeFile(_ text: String, _ type: String) throws -> URL {
    let file = temporaryFolder().appending(path: "download.\(type)")
    try Data(text.utf8).write(to: file)
    return file
}

final class FakeAI: AIWriting {
    typealias Partial<T> = (@Sendable (T) -> Void)?
    struct Handlers: Sendable {
        var summarize: @Sendable (String, SourceText, Partial<Summary>) async throws -> Summary = { title, _, _ in Summary(tldr: "Summary of \(title)", tags: ["tag"]) }
        var relevance: @Sendable (String, ResearchContext) async throws -> Relevance = { title, _ in Relevance(level: .some, headline: "Use of \(title)") }
        var digest: @Sendable ([LibraryCard], String?) async throws -> LibraryDigest = { cards, _ in LibraryDigest(text: "Digest of \(cards.count)", itemIDs: []) }
        var contextTokens = 1_000_000
        var brief: @Sendable ([Passage], String?) async throws -> String = { _, _ in "## Written brief" }
        var queries: @Sendable () async throws -> [String] = { ["one", "two"] }
        var draft: @Sendable (IdeaRequest, Partial<IdeaDraft>) async throws -> IdeaDraft = { request, _ in
            IdeaDraft(title: "Draft of \(request.entries.count)", pitch: "Pitch", references: request.candidates)
        }
        var transcribe: @Sendable (URL) async throws -> Transcript = { _ in Transcript(text: "spoken words", by: "fake") }
    }
    let handlers: Mutex<Handlers>
    let calls = Mutex<[String]>([])
    let heard = Mutex<[String]>([])
    let keys = Mutex<Set<Provider>>([.anthropic])
    init(_ change: (inout Handlers) -> Void = { _ in }) { var h = Handlers(); change(&h); handlers = Mutex(h) }
    func set(_ change: (inout Handlers) -> Void) { handlers.withLock { change(&$0) } }
    private func note(_ call: String, _ words: [String]) throws -> Handlers {
        calls.withLock { $0.append(call) }
        heard.withLock { $0 += words }
        if keys.withLock({ $0.isEmpty }) { throw AppFailure(.needsKey, "Add an API key.") }
        return handlers.withLock { $0 }
    }
    func count(_ prefix: String) -> Int { calls.withLock { $0.filter { $0.hasPrefix(prefix) }.count } }

    func summarize(title: String, category: MarginaliaCore.Category, text: SourceText, knownTags: [String], onPartial: (@Sendable (Summary) -> Void)?) async throws -> Summary {
        try await note("summarize \(title)", [title, text.markdown] + knownTags).summarize(title, text, onPartial)
    }
    private func words(_ context: ResearchContext) -> [String] {
        [context.brief, context.digest] + (context.passages + context.summaries).flatMap { [$0.title, $0.text] } + words(context.cards)
    }
    private func words(_ cards: [LibraryCard]) -> [String] { cards.flatMap { [$0.title, $0.gist] + $0.keyTerms + $0.projects } }
    func relevance(title: String, category: MarginaliaCore.Category, summary: Summary, context: ResearchContext) async throws -> Relevance {
        try await note("relevance \(title)", [title, summary.tldr] + words(context)).relevance(title, context)
    }
    func libraryDigest(cards: [LibraryCard], brief: String, current: String?) async throws -> LibraryDigest {
        try await note("digest", words(cards) + [brief, current ?? ""]).digest(cards, current)
    }
    func contextTokens(for task: AITask) -> Int { handlers.withLock { $0.contextTokens } }
    func researchBrief(from passages: [Passage], current: String?) async throws -> String {
        try await note("brief", passages.flatMap { [$0.title, $0.text] } + [current ?? ""]).brief(passages, current)
    }
    func searchQueries(for idea: [Idea.Entry], brief: String) async throws -> [String] { try await note("queries", idea.map(\.text) + [brief]).queries() }
    func ideaDraft(_ request: IdeaRequest, onPartial: (@Sendable (IdeaDraft) -> Void)?) async throws -> IdeaDraft {
        try await note("draft", request.entries.map(\.text) + words(request.context) + request.candidates.map(\.title)
            + (request.previous?.references.map(\.title) ?? [])).draft(request, onPartial)
    }
    func transcribe(_ audio: URL, keywords: [String]) async throws -> Transcript { try await note("transcribe \(audio.lastPathComponent)", keywords).transcribe(audio) }
    func hasKey(_ provider: Provider) -> Bool { keys.withLock { $0.contains(provider) } }
    func checkKey(_ key: String, for provider: Provider) async throws { calls.withLock { $0.append("check \(key)") } }
    func setKey(_ key: String?, for provider: Provider) throws { _ = keys.withLock { if key == nil { $0.remove(provider) != nil } else { $0.insert(provider).inserted } } }
    func models(for provider: Provider) async throws -> [ModelInfo] { [] }
    let model = Mutex("m")
    func choice(for task: AITask) -> ModelChoice? { keys.withLock { $0.sorted { $0.rawValue < $1.rawValue }.first }.map { ModelChoice(provider: $0, modelID: model.withLock { $0 }) } }
    func setChoice(_ choice: ModelChoice?, for task: AITask) {}
    let prompts = Mutex<[PromptKind: String]>([:])
    func prompts(with custom: [PromptKind: String]) -> [PromptInfo] {
        PromptKind.allCases.map { PromptInfo(kind: $0, text: custom[$0] ?? "Default", defaultText: "Default", alwaysAdded: "Safety") }
    }
    func usePrompts(_ custom: [PromptKind: String]) { prompts.withLock { $0 = custom } }
}

// MARK: - Rig

struct Rig: Sendable {
    let time: ManualClock
    let store: FakeStore
    let sources: FakeSources
    let ai: FakeAI
    let engine: LibraryEngine
    let network: AsyncStream<NetworkState>.Continuation

    init(time: ManualClock = ManualClock(), store: FakeStore? = nil, sources: FakeSources = FakeSources(), ai: FakeAI = FakeAI(), device: String = "mac", limit: Int = 3) {
        self.time = time; self.sources = sources; self.ai = ai
        self.store = store ?? FakeStore(now: { time.now })
        let (stream, continuation) = AsyncStream.makeStream(of: NetworkState.self)
        network = continuation
        engine = LibraryEngine(store: self.store, sources: sources, ai: ai, deviceID: device, storageInfo: { StorageInfo() },
                               clock: time.clock, network: stream, limit: limit)
    }

    func relaunched(ai: FakeAI = FakeAI(), sources: FakeSources = FakeSources(), device: String = "mac") -> Rig {
        Rig(time: time, store: store.afterKill(), sources: sources, ai: ai, device: device)
    }
    func isFinished(_ id: ItemID) -> Bool {
        guard let item = store.item(id) else { return false }
        return item.stages.values.allSatisfy { $0.status == .done || $0.status == .skipped }
    }
    // Waits for `timers` sleepers to register before advancing the manual clock.
    func pass(_ seconds: TimeInterval, timers: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        await eventually("\(timers) timers", sourceLocation: sourceLocation) { time.sleeping == timers }
        time.advance(seconds)
    }
    @discardableResult func add(_ text: String) async throws -> ItemID { try await engine.add(.link(text))[0].id }
    var parked: Int { get async { await engine.coordinator.parkedCount } }
}

extension Coordinator { var parkedCount: Int { parkedIDs.count } }
