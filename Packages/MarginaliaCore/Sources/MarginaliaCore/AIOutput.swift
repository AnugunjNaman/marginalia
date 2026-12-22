import Foundation

/// Source summary saved in `ai.json`. Independent of user research.
public struct Summary: Codable, Sendable, Hashable {
    public var tldr: String
    public var coreIdea: String
    public var contributions: [String]
    public var results: [ResultClaim]
    public var limitations: [String]
    public var tags: [String]
    /// Technical terms for speech recognition bias and search (e.g., "RoPE", "QLoRA").
    public var keyTerms: [String]
    public var provenance: Provenance?

    public init(tldr: String = "", coreIdea: String = "", contributions: [String] = [], results: [ResultClaim] = [],
                limitations: [String] = [], tags: [String] = [], keyTerms: [String] = [], provenance: Provenance? = nil) {
        self.tldr = tldr; self.coreIdea = coreIdea; self.contributions = contributions; self.results = results
        self.limitations = limitations; self.tags = tags; self.keyTerms = keyTerms; self.provenance = provenance
    }
}

public struct ResultClaim: Codable, Sendable, Hashable, Identifiable {
    public var claim: String
    public var quote: String?
    /// Set locally when `quote` matches the source text; never populated by the model.
    public var verified: Bool
    /// Section heading where `quote` matched.
    public var section: String?
    public var id: String { claim }

    public init(claim: String, quote: String? = nil, verified: Bool = false, section: String? = nil) {
        self.claim = claim; self.quote = quote; self.verified = verified; self.section = section
    }
}

public struct Relevance: Codable, Sendable, Hashable {
    public enum Level: String, Codable, Sendable, Hashable { case strong, some, little }
    public struct Use: Codable, Sendable, Hashable, Identifiable {
        public var text: String
        /// Verified library item IDs this use builds on.
        public var relatedItemIDs: [ItemID]
        public var id: String { text }
        public init(text: String, relatedItemIDs: [ItemID] = []) { self.text = text; self.relatedItemIDs = relatedItemIDs }
    }
    public var level: Level
    public var headline: String
    public var uses: [Use]
    /// Hash of the research brief this was computed against.
    public var briefHash: String
    public var provenance: Provenance?

    public init(level: Level, headline: String, uses: [Use] = [], briefHash: String = "", provenance: Provenance? = nil) {
        self.level = level; self.headline = headline; self.uses = uses; self.briefHash = briefHash; self.provenance = provenance
    }
}

public struct Provenance: Codable, Sendable, Hashable {
    public var provider: Provider
    public var model: String
    public var at: Date
    public var inputTokens: Int
    public var outputTokens: Int
    public init(provider: Provider, model: String, at: Date = .now, inputTokens: Int = 0, outputTokens: Int = 0) {
        self.provider = provider; self.model = model; self.at = at
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
    }
}

/// Saved as `ai.json`.
public struct AIOutput: Codable, Sendable, Hashable {
    public var schema: Int
    public var summary: Summary?
    public var relevance: Relevance?
    public init(summary: Summary? = nil, relevance: Relevance? = nil) {
        self.schema = 1; self.summary = summary; self.relevance = relevance
    }
}

// MARK: - Ideas

/// Saved as `idea.json`. User entries are never rewritten by AI.
public struct Idea: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var createdAt: Date
        /// nil for typed text.
        public var audioFile: String?
        public var duration: TimeInterval?
        /// Empty until transcribed.
        public var text: String
        public var transcribedBy: String?
        public init(id: String = UUID().uuidString, createdAt: Date = .now, audioFile: String? = nil,
                    duration: TimeInterval? = nil, text: String = "", transcribedBy: String? = nil) {
            self.id = id; self.createdAt = createdAt; self.audioFile = audioFile
            self.duration = duration; self.text = text; self.transcribedBy = transcribedBy
        }
    }
    public var schema: Int
    public var entries: [Entry]
    /// Ordered oldest to newest.
    public var drafts: [IdeaDraft]
    public init(entries: [Entry] = [], drafts: [IdeaDraft] = []) {
        self.schema = 1; self.entries = entries; self.drafts = drafts
    }
}

public struct IdeaDraft: Codable, Sendable, Hashable, Identifiable {
    /// `.yours` is only retained if its supporting quote matches a user entry.
    public struct Point: Codable, Sendable, Hashable, Identifiable {
        public enum Origin: String, Codable, Sendable { case yours, ai }
        public var text: String
        public var origin: Origin
        public var referenceIDs: [String]
        public var id: String { text }
        public init(text: String, origin: Origin, referenceIDs: [String] = []) {
            self.text = text; self.origin = origin; self.referenceIDs = referenceIDs
        }
    }
    public struct PriorWork: Codable, Sendable, Hashable, Identifiable {
        public var referenceID: String
        public var relation: String
        public var difference: String
        public var id: String { referenceID }
        public init(referenceID: String, relation: String, difference: String) {
            self.referenceID = referenceID; self.relation = relation; self.difference = difference
        }
    }
    public var id: String
    public var createdAt: Date
    public var title: String
    public var pitch: String
    public var problem: [Point]
    public var approach: [Point]
    public var priorWork: [PriorWork]
    public var experiments: [Point]
    public var openQuestions: [Point]
    public var references: [Reference]
    public var entryIDs: [String]
    public var provenance: Provenance?

    public init(id: String = UUID().uuidString, createdAt: Date = .now, title: String, pitch: String,
                problem: [Point] = [], approach: [Point] = [], priorWork: [PriorWork] = [],
                experiments: [Point] = [], openQuestions: [Point] = [], references: [Reference] = [],
                entryIDs: [String] = [], provenance: Provenance? = nil) {
        self.id = id; self.createdAt = createdAt; self.title = title; self.pitch = pitch
        self.problem = problem; self.approach = approach; self.priorWork = priorWork
        self.experiments = experiments; self.openQuestions = openQuestions
        self.references = references; self.entryIDs = entryIDs; self.provenance = provenance
    }
}

/// Citation sourced only from a library item or the arXiv API.
public struct Reference: Codable, Sendable, Hashable, Identifiable {
    public var id: ItemID
    public var title: String
    public var authors: [String]
    public var year: Int?
    public var url: URL?
    public init(id: ItemID, title: String, authors: [String] = [], year: Int? = nil, url: URL? = nil) {
        self.id = id; self.title = title; self.authors = authors; self.year = year; self.url = url
    }
}
