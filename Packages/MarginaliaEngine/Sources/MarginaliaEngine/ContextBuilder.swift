import Foundation
import MarginaliaCore

/// Assembles library context for relevance and idea prompts (see "Context" in docs/ARCHITECTURE.md).
struct ContextBuilder: Sendable {
    let ai: AIGate
    let store: any LibraryStoring

    func relevance(for detail: ItemDetail, summary: Summary, brief: String) async -> ResearchContext {
        let id = detail.id
        let words = ([detail.title, summary.tldr] + summary.keyTerms).joined(separator: " ")
        async let mine = passages(words, [.research, .ideas], excluding: id, limit: 24)
        // Semantic hits for ranking only.
        async let similar = passages(words, [.arxiv, .blogs, .tweets], excluding: id, limit: 30)
        async let found = search(([detail.title] + summary.keyTerms.prefix(6)).joined(separator: " "), limit: 60)
        let (access, all) = await cards(excluding: id)
        let hits = await [found, similar.map(\.itemID), mine.map(\.itemID)]
        let ranking = Self.rank(all, hits: hits, terms: Set((summary.keyTerms + detail.tags).map(Self.normal)), projects: Set(detail.user.projects))
        let close = ranking.prefix(60), chosen = Set(close)
        return ResearchContext(
            brief: brief, passages: await mine.filter { access.allowed.contains($0.itemID) }, digest: await ai.usableDigest(access)?.text ?? "",
            summaries: await summaries(ranking, limit: 5), cards: all.filter { chosen.contains($0.id) }, cardRanking: Array(close))
    }

    func idea(_ detail: ItemDetail, words: String, brief: String) async -> (context: ResearchContext, candidates: [Reference]) {
        let id = detail.id
        async let found = passages(words, Set(Category.allCases), excluding: id, limit: 40)
        let (access, all) = await cards(excluding: id)
        let (terms, query) = Self.terms(of: all, in: words)
        let hits = await [search(query, limit: 60), found.map(\.itemID)]
        let ranking = Self.rank(all, hits: hits, terms: terms, projects: Set(detail.user.projects))
        let allowed = await found.filter { access.allowed.contains($0.itemID) }
        let context = ResearchContext(
            brief: brief, passages: allowed.filter(\.isOwn) + allowed.filter { !$0.isOwn }, digest: await ai.usableDigest(access)?.text ?? "",
            summaries: await summaries(ranking, limit: 25), cards: all, cardRanking: ranking)
        return (context, Self.candidates(all, ranking, allowed))
    }

    // Ranked closest-first; full metadata is populated later only for cited references.
    static func candidates(_ cards: [LibraryCard], _ ranking: [ItemID], _ passages: [Passage]) -> [Reference] {
        let byID = Dictionary(cards.map { ($0.id, $0) }) { first, _ in first }
        var candidates = ranking.compactMap { byID[$0] }.filter { $0.category != .ideas }.map { Reference(id: $0.id, title: $0.title, year: $0.year) }
        // Unsummarized items have no card but still appear via passages.
        var seen = Set(ranking)
        for passage in passages where passage.category != .ideas && seen.insert(passage.itemID).inserted {
            candidates.append(Reference(id: passage.itemID, title: passage.title))
        }
        return candidates
    }

    func completed(_ references: [Reference]) async -> [Reference] {
        await concurrently(references) { [store] reference in
            guard let detail = try? await store.detail(reference.id) else { return reference }
            let item = detail.item
            return Reference(id: item.id, title: detail.title, authors: item.authors,
                             year: item.publishedAt.map { Calendar(identifier: .gregorian).component(.year, from: $0) } ?? reference.year,
                             url: item.linkedFolderID == nil ? item.url : nil)
        }
    }

    private func passages(_ words: String, _ categories: Set<MarginaliaCore.Category>, excluding id: ItemID, limit: Int) async -> [Passage] {
        ((try? await store.passages(for: words, in: categories, excluding: [id], limit: limit)) ?? []).filter { $0.itemID != id }
    }

    private func search(_ words: String, limit: Int) async -> [ItemID] {
        words.isBlank ? [] : ((try? await store.search(words, limit: limit)) ?? []).map(\.id)
    }

    private func cards(excluding id: ItemID) async -> (AIGate.Access, [LibraryCard]) {
        async let access = ai.access()
        let cards = (try? await store.cards()) ?? []
        let known = await access
        return (known, cards.filter { $0.id != id && known.allowed.contains($0.id) })
    }

    private func summaries(_ ranking: [ItemID], limit: Int) async -> [Passage] {
        var found: [Passage] = [], next = 0
        while found.count < limit, next < min(ranking.count, limit * 3) {
            let batch = ranking[next..<min(next + limit, ranking.count)]
            next += limit
            found += await concurrently(batch) { [store] id -> Passage? in
                guard let detail = try? await store.detail(id), let summary = detail.ai.summary, let text = Self.compact(summary) else { return nil }
                return Passage(itemID: id, title: detail.title, category: detail.item.category, text: text)
            }.compactMap(\.self)
        }
        return Array(found.prefix(limit))
    }

    static func compact(_ summary: Summary) -> String? {
        func short(_ text: String, _ limit: Int) -> String { text.count <= limit ? text.trimmed : text.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" }
        func list(_ title: String, _ lines: some Sequence<String>) -> String? {
            let lines = lines.filter { !$0.isBlank }.map { "- " + short($0, 300) }
            return lines.isEmpty ? nil : ([title] + lines).joined(separator: "\n")
        }
        let measured = summary.results.map(\.claim).filter { $0.contains(where: \.isNumber) }
        let parts = [(summary.coreIdea.nonBlank ?? summary.tldr.nonBlank).map { "Core idea: " + short($0, 1200) },
                     list("Main results:", (measured.isEmpty ? summary.results.prefix(2).map(\.claim) : measured).prefix(5)),
                     list("Limitations:", summary.limitations.prefix(3))].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // Expects `cards` oldest-first; ranks by reciprocal search hits, shared terms/projects, then recency.
    static func rank(_ cards: [LibraryCard], hits: [[ItemID]], terms: Set<String>, projects: Set<String>) -> [ItemID] {
        var found: [ItemID: Double] = [:]
        for list in hits {
            var seen: Set<ItemID> = []
            for id in list where seen.insert(id).inserted { found[id, default: 0] += 1 / Double(20 + seen.count) }
        }
        var known: [String: Bool] = [:]
        func isShared(_ term: String) -> Bool {
            if let answer = known[term] { return answer }
            let answer = terms.contains(normal(term))
            known[term] = answer
            return answer
        }
        let scored = cards.enumerated().map { index, card -> (hit: Double, shared: Int, index: Int) in
            let common = terms.isEmpty ? 0 : card.keyTerms.count(where: isShared)
            return (found[card.id] ?? 0, common + (projects.isEmpty ? 0 : card.projects.count(where: projects.contains) * 2), index)
        }
        return scored.sorted { ($0.hit, $0.shared, $0.index) > ($1.hit, $1.shared, $1.index) }.map { cards[$0.index].id }
    }

    static func terms(of cards: [LibraryCard], in text: String) -> (terms: Set<String>, query: String) {
        let phrases = phrases(in: text)
        var seen: Set<String> = [], terms: Set<String> = [], query: [String] = []
        for card in cards {
            for term in card.keyTerms where seen.insert(term).inserted {
                let normal = normal(term)
                if phrases.contains(normal), terms.insert(normal).inserted { query.append(term) }
            }
        }
        if query.isEmpty { query = text.split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 4 }.map(String.init) }
        return (terms, query.prefix(10).joined(separator: " "))
    }

    static func normal(_ term: String) -> String {
        term.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func phrases(in text: String) -> Set<String> {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        var phrases: Set<String> = []
        for start in words.indices {
            for count in 1...4 where start + count <= words.count { phrases.insert(words[start..<start + count].joined(separator: " ")) }
        }
        return phrases
    }
}

private extension Passage {
    var isOwn: Bool { category == .research || category == .ideas }
}
