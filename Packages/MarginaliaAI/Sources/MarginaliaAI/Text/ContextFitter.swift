import Foundation
import MarginaliaCore

/// Fits `ResearchContext` into a token budget in priority order: brief (never cut), candidates, passages, digest, summaries, cards.
struct ContextFitter {
    /// Cache-friendly prefix blocks: brief + digest, followed by library cards split on a 100-card boundary.
    private(set) var shared: [String] = []
    private(set) var passages: [Passage] = []
    private(set) var summaries: [Passage] = []
    private(set) var cards: [LibraryCard] = []
    /// Candidates not already present as a card, passage, or summary.
    private(set) var candidates: [Reference] = []
    private(set) var hasDigest = false
    private(set) var note: String?

    /// Returns `nil` if the brief alone exceeds `room`.
    init?(_ context: ResearchContext, candidates references: [Reference] = [], room: Int) {
        let brief = Prompts.brief(context.brief)
        var left = room - Budget.tokens(brief) - 200
        guard left > 0 else { return nil }

        // Reserve up to half the budget for external candidates not already in the library.
        let inLibrary = Set(context.cards.map(\.id))
        let found = references.filter { !inLibrary.contains($0.id) }
        let listed = Self.prefix(found, room: left / 2, Prompts.candidate)
        left -= listed.used + (listed.kept.isEmpty ? 0 : 30)

        let given = context.passages.filter { !$0.text.isBlank }
        let quoted = Self.prefix(given, room: left) { Prompts.passage($0) }
        passages = quoted.kept
        left -= quoted.used
        if passages.isEmpty, var first = given.first, left > 200 {
            // Clip the top passage if none fit whole.
            first.text = Budget.clip(first.text, tokens: left - 100)
            passages = [first]
            left = 0
        }

        let digest = context.digest.isBlank ? "" : Prompts.block("library_digest", context.digest)
        hasDigest = !digest.isEmpty && Budget.tokens(digest) <= left
        if hasDigest { left -= Budget.tokens(digest) }

        let close = context.summaries.filter { !$0.text.isBlank }
        let detailed = Self.prefix(close, room: left, Prompts.summary)
        summaries = detailed.kept
        left -= detailed.used

        cards = Self.closest(context.cards, context.cardRanking, room: left - 60)

        let shown = Set(passages.map(\.itemID) + summaries.map(\.itemID))
        self.candidates = listed.kept.filter { !shown.contains($0.id) }
        shared = [brief + "\n\n" + (hasDigest ? digest + "\n\n" : "")] + Prompts.library(cards)

        var missing: [String] = []
        func count(_ kept: Int, _ all: Int, _ what: String) { if kept < all { missing.append("\(all - kept) of \(all) \(what)") } }
        count(cards.count, context.cards.count, "library items, the ones furthest from this request")
        count(summaries.count, close.count, "summaries")
        if !digest.isEmpty, !hasDigest { missing.append("the library digest") }
        count(passages.count, given.count, "passages")
        count(listed.kept.count, found.count, "candidates")
        if !missing.isEmpty { note = "Note: left out because they don't fit: \(missing.joined(separator: "; ")). Don't conclude that the researcher has nothing on a topic." }
    }

    static func prefix<Item>(_ items: [Item], room: Int, _ write: (Item) -> String) -> (kept: [Item], used: Int) {
        var used = 0
        var kept: [Item] = []
        for item in items {
            let size = Budget.tokens(write(item))
            guard used + size <= room else { break }
            used += size
            kept.append(item)
        }
        return (kept, used)
    }

    /// Selects highest-ranked cards that fit (unranked newest-first as fallback), preserving original order.
    private static func closest(_ cards: [LibraryCard], _ ranking: [ItemID], room: Int) -> [LibraryCard] {
        let sizes = cards.map { Budget.tokens(Prompts.card($0)) }
        guard sizes.reduce(0, +) > room else { return cards }
        let places = Dictionary(cards.enumerated().map { ($1.id, $0) }) { first, _ in first }
        let ranked = ranking.compactMap { places[$0] }.unique
        let known = Set(ranked)
        var used = 0
        var kept: [Int] = []
        for index in ranked + cards.indices.reversed().filter({ !known.contains($0) }) {
            used += sizes[index]
            if used > room { break }
            kept.append(index)
        }
        return kept.sorted().map { cards[$0] }
    }
}
