import Foundation

public protocol LibraryBackend: Sendable {
    func rows(_ filter: LibraryFilter) async throws -> [ItemRow]
    func sidebar() async throws -> SidebarInfo
    func detail(_ id: ItemID) async throws -> ItemDetail?
    func sourceText(_ id: ItemID) async throws -> SourceText?
    func search(_ query: String) async throws -> [SearchHit]
    func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL
    func changes() -> AsyncStream<LibraryChange>

    /// Files the item immediately; metadata and AI stages run asynchronously.
    func add(_ input: AddInput) async throws -> [AddResult]

    func rename(_ id: ItemID, to title: String?) async throws
    func setTags(_ id: ItemID, _ tags: [String]?) async throws
    func setProjects(_ id: ItemID, _ projects: [String]) async throws
    /// `basedOn` enables three-way merge with concurrent edits from other devices.
    func saveNotes(_ id: ItemID, _ text: String, basedOn: String?) async throws
    func delete(_ id: ItemID) async throws

    func retry(_ id: ItemID) async throws
    /// Reruns pipeline from `stage` without overwriting user edits.
    func redo(_ id: ItemID, from stage: Stage) async throws

    func addToIdea(_ id: ItemID, _ input: IdeaInput) async throws
    func addReferenceToLibrary(_ reference: Reference) async throws -> AddResult

    /// Throws if the brief exists but isn't readable yet (never returns empty in that case).
    func brief() async throws -> String
    func saveBrief(_ text: String, basedOn: String?) async throws
    /// Regenerates and saves the brief unless concurrently edited; returns the resulting brief.
    func rewriteBrief() async throws -> String
    /// True if the brief incorporates a folder later marked `neverSend`.
    func briefUsesPrivateFolder() async -> Bool
    func digest() async throws -> LibraryDigest?
    func outdatedRelevanceCount() async throws -> Int
    func refreshOutdatedRelevance() async throws
    func linkedFolders() async -> [LinkedFolder]
    /// `neverSend` must be specified up front so private folders are never sent to AI.
    func linkFolder(_ url: URL, neverSend: Bool) async throws
    func updateLinkedFolder(_ folder: LinkedFolder) async throws
    func unlinkFolder(_ id: String) async throws

    func hasKey(_ provider: Provider) -> Bool
    /// Validates a key without persisting it or altering the stored key.
    func checkKey(_ key: String, for provider: Provider) async throws
    func setKey(_ key: String?, for provider: Provider) async throws
    func models(for provider: Provider) async throws -> [ModelInfo]
    func choice(for task: AITask) -> ModelChoice?
    func setChoice(_ choice: ModelChoice?, for task: AITask) async
    func prompts() async throws -> [PromptInfo]
    /// Pass `nil` to restore the default. Applies to future runs only.
    func setPrompt(_ text: String?, for kind: PromptKind) async throws
    func storage() async -> StorageInfo
    func freeUpSpace() async throws -> Int64
}

extension LibraryBackend {
    public func saveNotes(_ id: ItemID, _ text: String) async throws { try await saveNotes(id, text, basedOn: nil) }
    public func saveBrief(_ text: String) async throws { try await saveBrief(text, basedOn: nil) }
    public func linkFolder(_ url: URL) async throws { try await linkFolder(url, neverSend: false) }
}

public enum AddInput: Sendable, Hashable {
    case link(String)
    case idea(String)
    /// Temporary audio file URL.
    case recording(URL, duration: TimeInterval)
    case files([URL])
}

public enum IdeaInput: Sendable, Hashable {
    case text(String)
    case recording(URL, duration: TimeInterval)
}

public struct AddResult: Sendable, Hashable, Identifiable {
    public var id: ItemID
    public var category: Category
    /// True if the item already existed in the library.
    public var existed: Bool
    public init(id: ItemID, category: Category, existed: Bool) { self.id = id; self.category = category; self.existed = existed }
}

public enum LibraryChange: Sendable, Hashable {
    case items(Set<ItemID>)
    case everything
    /// Ephemeral streaming previews; persisted results arrive via `.items`.
    case partialSummary(ItemID, Summary)
    case partialDraft(ItemID, IdeaDraft)
}

public struct StorageInfo: Sendable, Hashable {
    public var folder: String?
    public var isInICloud: Bool
    public var totalBytes: Int64
    public var onDeviceBytes: Int64
    public var itemCount: Int
    public init(folder: String? = nil, isInICloud: Bool = false, totalBytes: Int64 = 0, onDeviceBytes: Int64 = 0, itemCount: Int = 0) {
        self.folder = folder; self.isInICloud = isInICloud; self.totalBytes = totalBytes
        self.onDeviceBytes = onDeviceBytes; self.itemCount = itemCount
    }
}

public enum AddPreview: Sendable, Hashable {
    case empty
    case link(Link)
    case idea(String)

    public init(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { self = .empty; return }
        // Short text containing an http(s) URL is treated as a link; longer text is an idea.
        if let link = Link(trimmed) { self = .link(link); return }
        if let link = Link.first(in: trimmed), trimmed.split(whereSeparator: \.isWhitespace).count <= 20,
           trimmed.contains("http") { self = .link(link); return }
        self = .idea(trimmed)
    }

    public var category: Category? {
        switch self {
        case .empty: nil
        case .link(let link): link.category
        case .idea: .ideas
        }
    }
}
