import Foundation

/// Compact single-line representation of a library item.
public struct LibraryCard: Codable, Sendable, Hashable, Identifiable {
    public var id: ItemID
    public var category: Category
    public var title: String
    /// Summary `tldr`, falling back to the start of the abstract.
    public var gist: String
    public var keyTerms: [String]
    public var year: Int?
    public var projects: [String]
    public init(id: ItemID, category: Category, title: String, gist: String, keyTerms: [String] = [], year: Int? = nil, projects: [String] = []) {
        self.id = id; self.category = category; self.title = title; self.gist = gist
        self.keyTerms = keyTerms; self.year = year; self.projects = projects
    }
}

/// Thematic library overview saved in `.marginalia/digest.json` and `Library Digest.md`.
public struct LibraryDigest: Codable, Sendable, Hashable {
    public var schema: Int
    public var text: String
    /// Item IDs included when generating this digest.
    public var itemIDs: [ItemID]
    public var at: Date
    public var provenance: Provenance?
    public init(text: String, itemIDs: [ItemID], at: Date = .now, provenance: Provenance? = nil) {
        self.schema = 1; self.text = text; self.itemIDs = itemIDs; self.at = at; self.provenance = provenance
    }
}

/// Context bundle passed to AI requests; fitted in priority order: brief, passages, digest, summaries, cards.
public struct ResearchContext: Sendable {
    public var brief: String
    /// Ranked excerpts, user's own work first.
    public var passages: [Passage]
    public var digest: String
    /// Detailed summaries of closest items (`text` holds core idea and main results).
    public var summaries: [Passage]
    /// Ordered oldest first to preserve prompt cache prefixes as items are added.
    public var cards: [LibraryCard]
    /// Card IDs ordered by relevance (best first) for truncation when budget is tight.
    public var cardRanking: [ItemID]
    public init(brief: String = "", passages: [Passage] = [], digest: String = "", summaries: [Passage] = [],
                cards: [LibraryCard] = [], cardRanking: [ItemID] = []) {
        self.brief = brief; self.passages = passages; self.digest = digest
        self.summaries = summaries; self.cards = cards; self.cardRanking = cardRanking
    }
}
