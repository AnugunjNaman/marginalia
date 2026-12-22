import Foundation
import MarginaliaCore

// Disambiguate from SwiftUI/Foundation types.
typealias ItemCategory = MarginaliaCore.Category
typealias SourceLink = MarginaliaCore.Link

enum Words {
    static func working(_ stage: Stage, _ category: ItemCategory) -> String {
        switch stage {
        case .metadata: "Finding the details"
        case .text: switch category { case .arxiv: "Reading the paper"; case .tweets: "Reading the thread"; case .research: "Reading the file"; default: "Reading the article" }
        case .pdf: "Saving the PDF"
        case .summary: "Writing the summary"
        case .relevance: "Finding uses for your research"
        case .transcript: "Turning speech into text"
        case .draft: "Writing up the idea"
        }
    }

    static func waiting(_ kind: FailureKind) -> String {
        switch kind {
        case .needsKey: "Waiting for an API key"
        case .offline: "Waiting for a connection"
        default: "Will try again soon"
        }
    }

    static func level(_ level: Relevance.Level) -> String {
        switch level { case .strong: "Strong Fit"; case .some: "Some Use"; case .little: "Little Use" }
    }

    static func count(_ n: Int, in category: ItemCategory?) -> String {
        let (one, many) = switch category {
        case .arxiv: ("Paper", "Papers")
        case .blogs: ("Post", "Posts")
        case .tweets: ("Tweet", "Tweets")
        case .ideas: ("Idea", "Ideas")
        case .research: ("File", "Files")
        case nil: ("Item", "Items")
        }
        return n == 0 ? "No \(many)" : "\(n.formatted()) \(n == 1 ? one : many)"
    }

    static func picked(_ n: Int) -> String { n == 0 ? "Select Papers to Cite" : "\(n.formatted()) Selected" }

    static func title(_ filter: LibraryFilter) -> String {
        switch filter { case .category(let c): c.title; case .project(let p): p; case .tag(let t): t; case .all: "Everything" }
    }

    static func date(_ row: ItemRow, now: Date = .now) -> String {
        guard let date = row.date ?? (row.category == .ideas || row.category == .research ? row.addedAt : nil) else { return "" }
        if row.category == .arxiv { return date.formatted(.dateTime.month(.abbreviated).year()) }
        let sameYear = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
        return date.formatted(sameYear ? .dateTime.day().month(.abbreviated) : .dateTime.day().month(.abbreviated).year())
    }

    static func byline(_ authors: [String], limit: Int) -> String {
        guard authors.count > limit else { return authors.formatted(.list(type: .and)) }
        return authors.prefix(limit).joined(separator: ", ") + " and \(authors.count - limit) more"
    }
}

extension Item {
    var activity: ItemRow.Activity {
        for stage in Stage.allCases { if let state = stages[stage], state.status == .running { return .working(stage) } }
        for stage in Stage.allCases {
            guard let state = stages[stage], state.status == .failed else { continue }
            if let kind = state.failure, kind == .needsKey || kind.retriesAutomatically { return .waiting(kind) }
            return .failed(stage, message: state.message ?? "Something went wrong.")
        }
        return .idle
    }
    var problem: String? { Stage.allCases.lazy.compactMap { stages[$0] }.first { $0.status == .failed }?.message }
    var pdf: Attachment? { attachments.first { $0.kind == .pdf } }
}
