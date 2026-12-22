import Foundation

/// Deterministic across devices so duplicate links resolve to the same item.
public typealias ItemID = String

public enum Category: String, Codable, CaseIterable, Sendable, Identifiable, Hashable {
    case arxiv, blogs, tweets, ideas, research

    public var id: String { rawValue }

    /// Sidebar label and subfolder name under `Research`.
    public var title: String {
        switch self {
        case .arxiv: "arXiv"
        case .blogs: "Blogs"
        case .tweets: "Tweets"
        case .ideas: "Ideas"
        case .research: "My Research"
        }
    }

    public var folderName: String { title }
}

/// Machine-managed metadata saved as `item.json` (kept separate from `UserFields`/`notes.md` to avoid iCloud conflicts).
public struct Item: Codable, Sendable, Identifiable, Hashable {
    public static let currentSchema = 1

    public var schema: Int
    public let id: ItemID
    public var category: Category
    public var url: URL?
    /// Never empty; uses a placeholder (e.g., "arXiv 1706.03762") until metadata loads.
    public var title: String
    public var authors: [String]
    public var publishedAt: Date?
    public var addedAt: Date
    public var updatedAt: Date
    public var abstract: String?
    public var siteName: String?
    public var arxiv: ArxivInfo?
    public var tweet: TweetInfo?
    public var attachments: [Attachment]
    public var stages: [Stage: StageState]
    public var sourceKind: SourceKind?
    public var wordCount: Int?
    /// Related items extracted from or linking to this item.
    public var linkedItemIDs: [ItemID]
    /// Set for read-only `.research` items indexed from a linked folder.
    public var linkedFolderID: String?

    public init(
        id: ItemID, category: Category, url: URL? = nil, title: String, authors: [String] = [],
        publishedAt: Date? = nil, addedAt: Date = .now, updatedAt: Date = .now, abstract: String? = nil,
        siteName: String? = nil, arxiv: ArxivInfo? = nil, tweet: TweetInfo? = nil,
        attachments: [Attachment] = [], stages: [Stage: StageState] = [:], sourceKind: SourceKind? = nil,
        wordCount: Int? = nil, linkedItemIDs: [ItemID] = [], linkedFolderID: String? = nil
    ) {
        self.schema = Self.currentSchema
        self.id = id
        self.category = category
        self.url = url
        self.title = title
        self.authors = authors
        self.publishedAt = publishedAt
        self.addedAt = addedAt
        self.updatedAt = updatedAt
        self.abstract = abstract
        self.siteName = siteName
        self.arxiv = arxiv
        self.tweet = tweet
        self.attachments = attachments
        self.stages = stages
        self.sourceKind = sourceKind
        self.wordCount = wordCount
        self.linkedItemIDs = linkedItemIDs
        self.linkedFolderID = linkedFolderID
    }
}

public struct ArxivInfo: Codable, Sendable, Hashable {
    public var id: String          // "1706.03762" or "hep-th/9711200", no version
    public var version: Int?
    public var primaryCategory: String?
    public var categories: [String]
    public var doi: String?
    public var comment: String?
    public var journalRef: String?

    public init(id: String, version: Int? = nil, primaryCategory: String? = nil, categories: [String] = [],
                doi: String? = nil, comment: String? = nil, journalRef: String? = nil) {
        self.id = id; self.version = version; self.primaryCategory = primaryCategory
        self.categories = categories; self.doi = doi; self.comment = comment; self.journalRef = journalRef
    }
}

public struct TweetInfo: Codable, Sendable, Hashable {
    public struct Post: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var text: String
        public var createdAt: Date?
        /// Downloaded file names in the item folder, in display order.
        public var imageFiles: [String]
        /// Remote media URLs (including non-downloaded videos).
        public var mediaURLs: [URL]
        public var quoted: Quoted?

        public init(id: String, text: String, createdAt: Date? = nil, imageFiles: [String] = [],
                    mediaURLs: [URL] = [], quoted: Quoted? = nil) {
            self.id = id; self.text = text; self.createdAt = createdAt
            self.imageFiles = imageFiles; self.mediaURLs = mediaURLs; self.quoted = quoted
        }
    }
    public struct Quoted: Codable, Sendable, Hashable {
        public var authorName: String
        public var handle: String
        public var text: String
        public var url: URL?
        public init(authorName: String, handle: String, text: String, url: URL? = nil) {
            self.authorName = authorName; self.handle = handle; self.text = text; self.url = url
        }
    }

    public var authorName: String
    public var handle: String      // without "@"
    public var avatarURL: URL?
    public var posts: [Post]       // same-author thread, oldest first
    public var links: [URL]

    public init(authorName: String, handle: String, avatarURL: URL? = nil, posts: [Post] = [], links: [URL] = []) {
        self.authorName = authorName; self.handle = handle; self.avatarURL = avatarURL
        self.posts = posts; self.links = links
    }
}

public struct Attachment: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable { case pdf, image, audio, document }
    public var kind: Kind
    public var fileName: String
    public var bytes: Int64
    public var id: String { fileName }

    public init(kind: Kind, fileName: String, bytes: Int64) {
        self.kind = kind; self.fileName = fileName; self.bytes = bytes
    }
}

public enum SourceKind: String, Codable, Sendable, Hashable {
    case arxivHTML, ar5iv, pdfText, article, webView, fxTwitter, abstractOnly, importedFile
}

/// Pipeline stages persisted independently so failed work resumes in place.
public enum Stage: String, Codable, CaseIterable, Sendable, Hashable, CodingKeyRepresentable {
    case metadata, text, pdf, summary, relevance      // links and files
    case transcript, draft                            // ideas
}

public struct StageState: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable { case pending, running, done, failed, skipped }
    public var status: Status
    /// User-facing status text, set only for `failed` or `skipped`.
    public var message: String?
    public var failure: FailureKind?
    public var attempts: Int
    /// Claiming device ID to prevent duplicate work across devices.
    public var device: String?
    public var at: Date?

    public init(_ status: Status, message: String? = nil, failure: FailureKind? = nil,
                attempts: Int = 0, device: String? = nil, at: Date? = .now) {
        self.status = status; self.message = message; self.failure = failure
        self.attempts = attempts; self.device = device; self.at = at
    }
}

public enum FailureKind: String, Codable, Sendable, Hashable {
    case offline
    case temporary
    case needsKey
    case badKey
    case quota
    case notFound
    case unreadable
    case tooLong
    case refused
    case other

    public var retriesAutomatically: Bool { self == .offline || self == .temporary }
}

/// User-edited fields saved as `user.json`.
public struct UserFields: Codable, Sendable, Hashable {
    public var titleOverride: String?
    /// `nil` falls back to AI-suggested tags; `[]` means explicitly cleared.
    public var tags: [String]?
    public var projects: [String]
    public var updatedAt: Date

    public init(titleOverride: String? = nil, tags: [String]? = nil, projects: [String] = [], updatedAt: Date = .now) {
        self.titleOverride = titleOverride; self.tags = tags; self.projects = projects; self.updatedAt = updatedAt
    }
}
