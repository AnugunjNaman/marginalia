import Foundation

// MARK: - Errors

/// User-facing error with a plain-text `message`.
public struct AppFailure: Error, Sendable, Hashable, LocalizedError {
    public var kind: FailureKind
    public var message: String
    public var retryAfter: TimeInterval?
    public init(_ kind: FailureKind, _ message: String, retryAfter: TimeInterval? = nil) {
        self.kind = kind; self.message = message; self.retryAfter = retryAfter
    }
    public var errorDescription: String? { message }
}

// MARK: - Sources (MarginaliaSources)

public struct SourceMetadata: Sendable, Hashable {
    public var title: String
    public var authors: [String]
    public var publishedAt: Date?
    public var updatedAt: Date?
    public var abstract: String?
    public var siteName: String?
    public var arxiv: ArxivInfo?
    public var tweet: TweetInfo?
    public init(title: String, authors: [String] = [], publishedAt: Date? = nil, updatedAt: Date? = nil,
                abstract: String? = nil, siteName: String? = nil, arxiv: ArxivInfo? = nil, tweet: TweetInfo? = nil) {
        self.title = title; self.authors = authors; self.publishedAt = publishedAt; self.updatedAt = updatedAt
        self.abstract = abstract; self.siteName = siteName; self.arxiv = arxiv; self.tweet = tweet
    }
}

/// Extracted source content as Markdown (with LaTeX in `$…$`) and separated bibliography.
public struct SourceText: Sendable, Hashable {
    public var markdown: String
    public var kind: SourceKind
    /// Separated bibliography entries omitted from `markdown` to save tokens.
    public var bibliography: [String]
    /// Metadata refined during full-text extraction.
    public var metadata: SourceMetadata?
    /// Temporary PDF URL when the source link was already a PDF.
    public var pdf: URL?
    public init(markdown: String, kind: SourceKind, bibliography: [String] = [], metadata: SourceMetadata? = nil, pdf: URL? = nil) {
        self.markdown = markdown; self.kind = kind; self.bibliography = bibliography; self.metadata = metadata; self.pdf = pdf
    }
    public var wordCount: Int { markdown.split(whereSeparator: \.isWhitespace).count }
}

public protocol SourceReading: Sendable {
    /// Expands URL shorteners; returns input unchanged if not redirected.
    func resolve(_ url: URL) async throws -> URL
    func metadata(for link: Link) async throws -> SourceMetadata
    func text(for link: Link) async throws -> SourceText
    /// Downloads to a temp file owned by the caller (arXiv and direct PDF links only).
    func pdf(for link: Link) async throws -> URL
    func image(at url: URL) async throws -> Data
    func searchArxiv(_ query: String, limit: Int) async throws -> [Reference]
    /// Looks up exact arXiv IDs, omitting missing ones.
    func arxivEntries(ids: [String]) async throws -> [Reference]
    func text(ofFile url: URL) async throws -> SourceText
}

// MARK: - AI (MarginaliaAI)

public enum Provider: String, Codable, CaseIterable, Sendable, Identifiable, Hashable {
    case anthropic, openAI, gemini, openCode
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Gemini"
        case .openCode: "OpenCode"
        }
    }
}

public struct ModelInfo: Codable, Sendable, Hashable, Identifiable {
    public var provider: Provider
    public var modelID: String
    public var name: String
    public var contextTokens: Int?
    public var canTranscribe: Bool
    public var id: String { provider.rawValue + "/" + modelID }
    public init(provider: Provider, modelID: String, name: String, contextTokens: Int? = nil, canTranscribe: Bool = false) {
        self.provider = provider; self.modelID = modelID; self.name = name
        self.contextTokens = contextTokens; self.canTranscribe = canTranscribe
    }
}

public enum AITask: String, Codable, CaseIterable, Sendable, Identifiable, Hashable {
    case reading        // summarization
    case research       // relevance, brief, digest
    case ideas          // idea drafts and search queries
    case transcription
    public var id: String { rawValue }
}

public struct ModelChoice: Codable, Sendable, Hashable {
    public var provider: Provider
    public var modelID: String
    public init(provider: Provider, modelID: String) { self.provider = provider; self.modelID = modelID }

    /// Sentinel for on-device `.transcription` (`provider` is ignored).
    public static let onDevice = ModelChoice(provider: .openAI, modelID: "on-device")
    public var isOnDevice: Bool { self == .onDevice }
}

public struct Passage: Sendable, Hashable, Identifiable {
    public var itemID: ItemID
    public var title: String
    public var category: Category
    public var text: String
    public var id: String { itemID + "#" + String(text.hashValue) }
    public init(itemID: ItemID, title: String, category: Category, text: String) {
        self.itemID = itemID; self.title = title; self.category = category; self.text = text
    }
}

public struct Transcript: Sendable, Hashable {
    public var text: String
    public var by: String
    public init(text: String, by: String) { self.text = text; self.by = by }
}

public struct IdeaRequest: Sendable {
    public var entries: [Idea.Entry]
    public var previous: IdeaDraft?
    public var context: ResearchContext
    /// Allowed citation targets: arXiv search results and non-idea library items.
    public var candidates: [Reference]
    public init(entries: [Idea.Entry], previous: IdeaDraft?, context: ResearchContext, candidates: [Reference]) {
        self.entries = entries; self.previous = previous; self.context = context; self.candidates = candidates
    }
}

public protocol AIWriting: Sendable {
    /// `onPartial` streams throttled (~5 Hz) unverified drafts.
    func summarize(title: String, category: Category, text: SourceText, knownTags: [String],
                   onPartial: (@Sendable (Summary) -> Void)?) async throws -> Summary
    func relevance(title: String, category: Category, summary: Summary, context: ResearchContext) async throws -> Relevance
    /// Pass `current` when `cards` contains only incremental additions.
    func libraryDigest(cards: [LibraryCard], brief: String, current: String?) async throws -> LibraryDigest
    func contextTokens(for task: AITask) -> Int
    func researchBrief(from passages: [Passage], current: String?) async throws -> String
    func searchQueries(for idea: [Idea.Entry], brief: String) async throws -> [String]
    func ideaDraft(_ request: IdeaRequest, onPartial: (@Sendable (IdeaDraft) -> Void)?) async throws -> IdeaDraft
    /// Uses `keywords` for recognition bias; falls back to on-device transcription.
    func transcribe(_ audio: URL, keywords: [String]) async throws -> Transcript

    func hasKey(_ provider: Provider) -> Bool
    /// Validates `key` without storing it. Throws `.badKey` only for rejected keys; restricted-scope keys pass.
    func checkKey(_ key: String, for provider: Provider) async throws
    func setKey(_ key: String?, for provider: Provider) throws
    func models(for provider: Provider) async throws -> [ModelInfo]
    /// Saved choice, or best default among configured providers (`nil` if no key is set).
    func choice(for task: AITask) -> ModelChoice?
    func setChoice(_ choice: ModelChoice?, for task: AITask)

    func prompts(with custom: [PromptKind: String]) -> [PromptInfo]
    /// Replaces active custom prompts (called before requests to pick up synced edits).
    func usePrompts(_ custom: [PromptKind: String])
}

// MARK: - Storage and search (MarginaliaStore)

/// Loaded metadata and notes for an item (excludes full source text and binary attachments).
public struct ItemDetail: Sendable, Hashable, Identifiable {
    public var item: Item
    public var user: UserFields
    public var ai: AIOutput
    public var idea: Idea?
    public var notes: String
    public var id: ItemID { item.id }
    public init(item: Item, user: UserFields = .init(), ai: AIOutput = .init(), idea: Idea? = nil, notes: String = "") {
        self.item = item; self.user = user; self.ai = ai; self.idea = idea; self.notes = notes
    }
    public var title: String { user.titleOverride ?? item.title }
    public var tags: [String] { user.tags ?? ai.summary?.tags ?? [] }
}

/// Lightweight list row sourced from the local index.
public struct ItemRow: Sendable, Hashable, Identifiable {
    public var id: ItemID
    public var category: Category
    public var title: String
    public var byline: String
    public var snippet: String
    public var date: Date?
    public var addedAt: Date
    public var tags: [String]
    public var projects: [String]
    public var relevance: Relevance.Level?
    public var activity: Activity
    public var linkedFolderID: String?

    public enum Activity: Sendable, Hashable {
        case idle
        case working(Stage)
        case waiting(FailureKind)          // auto-resumes when condition clears
        case failed(Stage, message: String)
    }

    public init(id: ItemID, category: Category, title: String, byline: String = "", snippet: String = "", date: Date? = nil,
                addedAt: Date = .now, tags: [String] = [], projects: [String] = [], relevance: Relevance.Level? = nil,
                activity: Activity = .idle, linkedFolderID: String? = nil) {
        self.id = id; self.category = category; self.title = title; self.byline = byline; self.snippet = snippet
        self.date = date; self.addedAt = addedAt; self.tags = tags; self.projects = projects
        self.relevance = relevance; self.activity = activity; self.linkedFolderID = linkedFolderID
    }
}

public enum LibraryFilter: Sendable, Hashable {
    case category(Category), project(String), tag(String), all
}

public struct SearchHit: Sendable, Hashable, Identifiable {
    public var row: ItemRow
    /// Excerpt with matched terms wrapped in `**`.
    public var excerpt: String
    public var id: ItemID { row.id }
    public init(row: ItemRow, excerpt: String) { self.row = row; self.excerpt = excerpt }
}

public struct SidebarInfo: Sendable, Hashable {
    public var counts: [Category: Int]
    public var projects: [(name: String, count: Int)]
    public var tags: [(name: String, count: Int)]
    public init(counts: [Category: Int] = [:], projects: [(name: String, count: Int)] = [], tags: [(name: String, count: Int)] = []) {
        self.counts = counts; self.projects = projects; self.tags = tags
    }
    public static func == (a: Self, b: Self) -> Bool {
        a.counts == b.counts && a.projects.elementsEqual(b.projects, by: ==) && a.tags.elementsEqual(b.tags, by: ==)
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(counts)
        for p in projects { hasher.combine(p.name); hasher.combine(p.count) }
        for t in tags { hasher.combine(t.name); hasher.combine(t.count) }
    }
}

/// Read-only external folder indexed on macOS.
public struct LinkedFolder: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var path: String
    /// Excludes contents from all AI requests while keeping local search.
    public var neverSend: Bool
    public var fileCount: Int
    public var lastIndexed: Date?
    public init(id: String = UUID().uuidString, name: String, path: String, neverSend: Bool = false, fileCount: Int = 0, lastIndexed: Date? = nil) {
        self.id = id; self.name = name; self.path = path; self.neverSend = neverSend
        self.fileCount = fileCount; self.lastIndexed = lastIndexed
    }
}

public enum StoreChange: Sendable, Hashable {
    case items(Set<ItemID>)
    case everything
}

/// Atomic, coordinated persistence over the `Research` folder and local search index.
public protocol LibraryStoring: Sendable {
    func detail(_ id: ItemID) async throws -> ItemDetail?
    func exists(_ id: ItemID) async -> Bool
    /// Read-modify-write under coordination to avoid clobbering concurrent edits.
    @discardableResult func updateItem(_ id: ItemID, _ change: @Sendable (inout Item) -> Void) async throws -> Item
    func create(_ item: Item) async throws
    func updateUser(_ id: ItemID, _ change: @Sendable (inout UserFields) -> Void) async throws
    func updateAI(_ id: ItemID, _ change: @Sendable (inout AIOutput) -> Void) async throws
    func updateIdea(_ id: ItemID, _ change: @Sendable (inout Idea) -> Void) async throws
    /// Three-way merges against `basedOn` if modified concurrently.
    func saveNotes(_ id: ItemID, _ text: String, basedOn: String?) async throws
    /// Transfers and merges user metadata/notes when a file is renamed or moved.
    func carryOver(from old: ItemID, to new: ItemID) async throws
    func saveText(_ id: ItemID, _ text: SourceText) async throws
    func text(_ id: ItemID) async throws -> SourceText?
    func attach(_ file: URL, to id: ItemID, as name: String, kind: Attachment.Kind) async throws -> Attachment
    /// Returns local URL, triggering iCloud download if needed.
    func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL
    /// Moves to Trash (macOS) or `Research/.trash` (iOS) for recovery.
    func delete(_ id: ItemID) async throws

    func rows(_ filter: LibraryFilter) async throws -> [ItemRow]
    func sidebar() async throws -> SidebarInfo
    func search(_ query: String, limit: Int) async throws -> [SearchHit]
    /// Hybrid keyword/semantic retrieval; excludes `neverSend` items.
    func passages(for query: String, in categories: Set<Category>, excluding: Set<ItemID>, limit: Int) async throws -> [Passage]
    func keyTerms(limit: Int) async throws -> [String]
    /// Items with pending, retryable, or stale-claimed stages.
    func unfinished() async throws -> [Item]

    /// Throws if the brief exists but isn't readable yet (e.g., pending iCloud download).
    func brief() async throws -> String
    func saveBrief(_ text: String, basedOn: String?) async throws
    /// `Coding.hash` of a brief blocked from AI (synced in `.marginalia/brief-hold.json`) after a source folder became `neverSend`. Clears once the brief changes.
    func heldBrief() async throws -> String?
    func holdBrief(_ hash: String?) async throws
    /// Indexed cards for summarized/abstracted items, oldest first, excluding `neverSend`.
    func cards() async throws -> [LibraryCard]
    func digest() async throws -> LibraryDigest?
    func saveDigest(_ digest: LibraryDigest?) async throws
    /// Synced custom prompts stored in `.marginalia/prompts.json`.
    func customPrompts() async throws -> [PromptKind: String]
    func saveCustomPrompts(_ prompts: [PromptKind: String]) async throws
    func linkedFolders() async -> [LinkedFolder]
    func setLinkedFolders(_ folders: [LinkedFolder]) async throws

    /// Local-only key-value storage (not synced to the library folder).
    func deviceValue(_ key: String) async -> String?
    func setDeviceValue(_ value: String?, for key: String) async

    /// Reconciles filesystem changes with the local index.
    func refresh() async throws
    func changes() -> AsyncStream<StoreChange>
    /// Evicts iCloud-synced PDFs and audio unopened for `days`.
    func evict(unopenedFor days: Int) async throws -> Int64
}
