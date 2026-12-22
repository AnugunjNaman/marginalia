import Foundation
import MarginaliaCore

/// Decodes partial or complete model JSON into domain types, dropping unverified fields.
extension Summary {
    init(_ json: JSON, knownTags: [String]) {
        self.init(
            tldr: json.words("tldr"), coreIdea: json.words("coreIdea"), contributions: json.list("contributions", max: 6),
            results: (json["results"]?.array ?? []).prefix(6).compactMap { item in
                let claim = item.words("claim")
                // Model hint; `checked(against:)` replaces this with the verified heading.
                return claim.isEmpty ? nil : ResultClaim(claim: claim, quote: item.quote, section: item.words("section"))
            },
            limitations: json.list("limitations", max: 5), tags: Self.tags(json.list("tags", max: 10), known: knownTags),
            keyTerms: json.list("keyTerms", max: 15).filter { $0.count <= 60 })
    }

    static func tags(_ tags: [String], known: [String]) -> [String] {
        func plain(_ tag: String) -> String { tag.lowercased().filter { $0.isLetter || $0.isNumber } }
        let known = Dictionary(known.map { (plain($0), $0) }) { first, _ in first }
        return Array(tags.compactMap { tag -> String? in
            let clean = tag.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "#.,\"' "))
            return clean.isEmpty || clean.count > 40 ? nil : known[plain(clean)] ?? clean
        }.unique.prefix(5))
    }

    func checked(against source: String) -> Summary {
        let evidence = results.contains { $0.quote != nil } ? Evidence(source) : nil
        var copy = self
        copy.results = results.map { result in
            let match = result.quote.flatMap { evidence?.find($0, hint: result.section) }
            return ResultClaim(claim: result.claim, quote: result.quote.map(Self.readable), verified: match != nil, section: match?.section)
        }
        return copy
    }

    /// Converts Markdown table-row quotes into `·`-separated cells.
    static func readable(_ quote: String) -> String {
        guard quote.hasPrefix("|") || quote.count(where: { $0 == "|" }) > 2 else { return quote }
        return quote.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.allSatisfy { "-: ".contains($0) } }.joined(separator: " · ")
    }

    /// Strips verification state for streaming previews.
    var unchecked: Summary {
        var copy = self
        copy.results = results.map { ResultClaim(claim: $0.claim, quote: $0.quote) }
        return copy
    }
}

extension Relevance {
    init?(_ json: JSON, context: ResearchContext) {
        guard let level = json["level"]?.string.flatMap({ Level(rawValue: $0.lowercased()) }) else { return nil }
        let known = Set(context.passages.map(\.itemID) + context.summaries.map(\.itemID) + context.cards.map(\.id))
        let uses = (json["uses"]?.array ?? []).prefix(4).compactMap { item -> Use? in
            let text = item.words("text")
            return text.isEmpty ? nil : Use(text: text, relatedItemIDs: item.list("relatedItemIDs", max: 10).filter(known.contains))
        }
        self.init(level: level, headline: json.words("headline"), uses: uses, briefHash: Coding.hash(context.brief))
    }
}

extension IdeaDraft {
    /// Retains `.yours` only if the quote matches a user entry or the point was already `.yours` in `previous`.
    init(_ json: JSON, request: IdeaRequest, spoken: Evidence) {
        let known = Dictionary(request.candidates.map { ($0.id, $0) }) { first, _ in first }
        let theirs = Set((request.previous.map { $0.problem + $0.approach + $0.experiments + $0.openQuestions } ?? []).filter { $0.origin == .yours }.map(\.text))
        var cited: [String] = []

        func points(_ key: String) -> [Point] {
            (json[key]?.array ?? []).prefix(8).compactMap { item in
                let text = item.words("text")
                guard !text.isEmpty else { return nil }
                let ids = item.list("referenceIDs", max: 10).filter { known[$0] != nil }.unique
                cited += ids
                let said = theirs.contains(text) || item.quote.map { spoken.find($0, minimumWords: 3) != nil } ?? false
                return Point(text: text, origin: item["origin"]?.string == "yours" && said ? .yours : .ai, referenceIDs: ids)
            }
        }

        let problem = points("problem"), approach = points("approach")
        var seen: Set<String> = []
        let priorWork = (json["priorWork"]?.array ?? []).prefix(8).compactMap { item -> PriorWork? in
            let id = item.words("referenceID"), relation = item.words("relation")
            guard known[id] != nil, !relation.isEmpty, seen.insert(id).inserted else { return nil }
            cited.append(id)
            return PriorWork(referenceID: id, relation: relation, difference: item.words("difference"))
        }
        let experiments = points("experiments"), openQuestions = points("openQuestions")
        self.init(title: json.words("title"), pitch: json.words("pitch"), problem: problem, approach: approach, priorWork: priorWork,
                  experiments: experiments, openQuestions: openQuestions, references: cited.unique.compactMap { known[$0] },
                  entryIDs: request.entries.filter { !$0.text.isBlank }.map(\.id))
    }
}

extension JSON {
    func words(_ key: String) -> String { self[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    func list(_ key: String, max: Int) -> [String] {
        Array((self[key]?.array ?? []).compactMap { $0.string?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.unique.prefix(max))
    }

    var quote: String? {
        let marks = CharacterSet(charactersIn: "\"“”„«»").union(.whitespacesAndNewlines)
        guard let text = self["quote"]?.string?.trimmingCharacters(in: marks), !text.isEmpty, text.lowercased() != "null" else { return nil }
        return text
    }
}

extension Array where Element: Hashable {
    var unique: [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
