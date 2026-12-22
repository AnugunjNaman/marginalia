import Foundation
import MarginaliaCore

struct UserFile: Codable, Equatable {
    var fields: UserFields
    var schema = 1
    private enum Key: CodingKey { case schema }

    init(_ fields: UserFields) { self.fields = fields }
    init(from decoder: Decoder) throws {
        fields = try UserFields(from: decoder)
        schema = try decoder.container(keyedBy: Key.self).decodeIfPresent(Int.self, forKey: .schema) ?? 1
    }
    func encode(to encoder: Encoder) throws {
        try fields.encode(to: encoder)
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(schema, forKey: .schema)
    }
}

protocol Document: Codable, Equatable {
    static var supported: Int { get }
    var schema: Int { get }
}
extension Item: Document { static var supported: Int { currentSchema } }
extension AIOutput: Document { static var supported: Int { 1 } }
extension Idea: Document { static var supported: Int { 1 } }
extension UserFile: Document { static var supported: Int { 1 } }

private struct SchemaOnly: Decodable { var schema: Int? }

enum Decoded<T: Document> {
    case missing, damaged
    case current(T)
    /// Schema newer than supported; display if decodable, never overwrite.
    case newer(T?)

    var value: T? {
        switch self {
        case .current(let value): value
        case .newer(let value): value
        case .missing, .damaged: nil
        }
    }
    var isNewer: Bool { if case .newer = self { true } else { false } }
    var isDamaged: Bool { if case .damaged = self { true } else { false } }

    init(_ data: Data?) {
        guard let data else { self = .missing; return }
        let decoder = Coding.decoder()
        if let value = try? decoder.decode(T.self, from: data) {
            self = value.schema > T.supported ? .newer(value) : .current(value)
        } else if let schema = (try? decoder.decode(SchemaOnly.self, from: data))?.schema, schema > T.supported {
            self = .newer(nil)
        } else {
            self = .damaged
        }
    }
}

extension Document {
    var data: Data { get throws { try Coding.encoder().encode(self) } }
}

extension Item {
    /// Directory spot is authoritative for `id` and `category`, overriding values in `item.json`.
    static func decode(_ data: Data?, in spot: Spot) -> Decoded<Item> {
        func placed(_ item: Item) -> Item? {
            var item = item
            if item.id != spot.id {
                guard let json = try? JSONSerialization.jsonObject(with: Coding.encoder().encode(item)) as? NSMutableDictionary ?? nil else { return nil }
                json["id"] = spot.id
                guard let data = try? JSONSerialization.data(withJSONObject: json),
                      let fixed = try? Coding.decoder().decode(Item.self, from: data) else { return nil }
                item = fixed
            }
            item.category = spot.category
            return item
        }
        switch Decoded<Item>(data) {
        case .current(let item): return placed(item).map { .current($0) } ?? .damaged
        case .newer(let item): return .newer(item.flatMap(placed))
        case let other: return other
        }
    }

    /// Fallback for unreadable `item.json`; reconstructs arXiv/tweet URLs from the ID to re-fetch metadata.
    static func recovered(_ spot: Spot, title: String?, addedAt: Date) -> Item {
        let link: Link? = switch spot.category {
        case .arxiv: Link(String(spot.id.dropFirst(6))) ?? Link(String(spot.id.dropFirst(6)).replacing(/-(\d{7})$/) { "/" + $0.1 })
        case .tweets: Link("https://x.com/i/status/" + spot.id.dropFirst(6))
        default: nil
        }
        let known = link?.itemID == spot.id ? link : nil
        return Item(id: spot.id, category: spot.category, url: known?.url, title: title ?? known?.placeholderTitle ?? "Recovered item",
                    addedAt: addedAt, updatedAt: addedAt, stages: known == nil ? [:] : [.metadata: StageState(.pending, at: addedAt)],
                    linkedFolderID: spot.linked ? "" : nil)
    }
}

enum SourceFile {
    private static let marker = "<!-- marginalia:references -->"

    static func render(_ text: SourceText) -> String {
        let markdown = text.markdown.replacingOccurrences(of: marker, with: "")
        guard !text.bibliography.isEmpty else { return markdown }
        let entries = text.bibliography.map { "- " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
        return "\(markdown)\n\n\(marker)\n## References\n\n\(entries.joined(separator: "\n"))\n"
    }

    static func parse(_ file: String) -> (markdown: String, bibliography: [String]) {
        guard let range = file.range(of: "\n\n" + marker, options: .backwards) else { return (file, []) }
        let entries = file[range.upperBound...].split(separator: "\n").filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
        return (String(file[..<range.lowerBound]), entries)
    }
}

/// Generated Markdown files with a trailing hash comment to detect external user edits.
enum GeneratedFile {
    private static let start = "\n<!-- Written by Marginalia, ", end = ". If you edit this file, your version goes to the Trash when it is written again. -->\n"

    static func data(_ text: String) -> Data { Data((text + start + Coding.hash(text).prefix(8) + end).utf8) }
    static func isEdited(_ data: Data) -> Bool {
        let file = String(decoding: data, as: UTF8.self)
        guard let last = file.range(of: start, options: .backwards) else { return true }
        return data != self.data(String(file[..<last.lowerBound]))
    }
}

enum SummaryFile {
    static func render(_ detail: ItemDetail) -> String? {
        guard detail.ai.summary != nil || detail.ai.relevance != nil else { return nil }
        let item = detail.item
        var out = ["# " + detail.title]
        var facts = [item.byline, item.date?.formatted(.iso8601.year().month().day()) ?? "", item.url?.absoluteString ?? ""]
        facts.removeAll(where: \.isEmpty)
        if !facts.isEmpty { out.append(facts.joined(separator: " · ")) }
        func section(_ title: String, _ lines: [String]) { if !lines.isEmpty { out.append("## \(title)\n\n" + lines.joined(separator: "\n")) } }
        if let summary = detail.ai.summary {
            if !summary.tldr.isEmpty { out.append("**In Short:** " + summary.tldr) }
            if !summary.coreIdea.isEmpty { section("Core Idea", [summary.coreIdea]) }
            section("What's New", summary.contributions.map { "- " + $0 })
            section("Main Results", summary.results.map { claim in
                guard claim.verified, let quote = claim.quote?.nonBlank else { return "- \(claim.claim) (not checked against the source)" }
                return "- \(claim.claim)\n  > \(quote.split(whereSeparator: \.isNewline).joined(separator: " "))" + (claim.section.map { " (\($0))" } ?? "")
            })
            section("Limitations", summary.limitations.map { "- " + $0 })
        }
        if let relevance = detail.ai.relevance {
            let level = switch relevance.level { case .strong: "Strong Match"; case .some: "Some Overlap"; case .little: "Little Overlap" }
            section("Use for My Research", ["**\(level).** \(relevance.headline)"] + (relevance.uses.isEmpty ? [] : [""]) + relevance.uses.map { "- " + $0.text })
        }
        if !detail.tags.isEmpty { out.append("Tags: " + detail.tags.joined(separator: ", ")) }
        return out.joined(separator: "\n\n") + "\n"
    }
}

extension Item {
    var byline: String {
        if let tweet { return "@" + tweet.handle }
        if let siteName = siteName?.nonBlank { return siteName }
        return authors.count > 2 ? "\(authors[0]) and \(authors.count - 1) others" : authors.joined(separator: " and ")
    }
    var date: Date? { publishedAt ?? tweet?.posts.first?.createdAt }

    var activity: ItemRow.Activity {
        let ordered = Stage.allCases.compactMap { stage in stages[stage].map { (stage, $0) } }
        if let running = ordered.first(where: { $0.1.status == .running }) { return .working(running.0) }
        let failed = ordered.filter { $0.1.status == .failed }
        if let stuck = failed.first(where: { !Self.waits($0.1.failure) }) {
            return .failed(stuck.0, message: stuck.1.message ?? "This step didn't finish.")
        }
        if let waiting = failed.first { return .waiting(waiting.1.failure ?? .temporary) }
        return ordered.first { $0.1.status == .pending }.map { .working($0.0) } ?? .idle
    }
    private static func waits(_ failure: FailureKind?) -> Bool { failure.map { $0.retriesAutomatically || $0 == .needsKey } ?? false }

    /// False if another device holds a running stage claim younger than 10 minutes.
    func needsWork(on device: String, now: Date = .now) -> Bool {
        let claimedElsewhere = stages.values.contains { state in
            state.status == .running && state.device != nil && state.device != device && state.at.map { now.timeIntervalSince($0) < 600 } ?? false
        }
        return !claimedElsewhere && isOpen
    }
    var isOpen: Bool {
        stages.values.contains { $0.status == .pending || $0.status == .running || ($0.status == .failed && $0.failure?.retriesAutomatically == true) }
    }
}
