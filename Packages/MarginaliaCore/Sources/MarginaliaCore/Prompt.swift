import Foundation

public enum PromptKind: String, Codable, CaseIterable, Sendable, Identifiable, Hashable, CodingKeyRepresentable {
    case paper, article, post, relevance, brief, digest, idea, queries

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .paper: "Papers"
        case .article: "Blogs"
        case .post: "Tweets"
        case .relevance: "Use for My Research"
        case .brief: "Research Brief"
        case .digest: "Library Digest"
        case .idea: "Ideas"
        case .queries: "Finding Prior Work"
        }
    }

    public var explanation: String {
        switch self {
        case .paper: "Used to summarize arXiv papers and files in My Research."
        case .article: "Used to summarize blog posts and other web pages."
        case .post: "Used to summarize posts and threads from X."
        case .relevance: "Used to say how a source could help your own work."
        case .brief: "Used to write your research brief from your papers and notes."
        case .digest: "Used to condense your whole library into one page that other requests build on."
        case .idea: "Used to turn what you said or typed into a written idea."
        case .queries: "Used to search arXiv for earlier work on an idea."
        }
    }

    public init(summarizing category: Category) {
        self = switch category {
        case .blogs: .article
        case .tweets: .post
        default: .paper
        }
    }
}

public struct PromptInfo: Sendable, Hashable, Identifiable {
    public var kind: PromptKind
    public var text: String
    public var defaultText: String
    /// Non-editable suffix appended after `text`.
    public var alwaysAdded: String
    public var id: String { kind.rawValue }
    public var isCustom: Bool { text != defaultText }
    public init(kind: PromptKind, text: String, defaultText: String, alwaysAdded: String) {
        self.kind = kind; self.text = text; self.defaultText = defaultText; self.alwaysAdded = alwaysAdded
    }
}
