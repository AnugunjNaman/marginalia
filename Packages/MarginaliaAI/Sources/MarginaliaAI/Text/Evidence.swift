import Foundation

/// Verifies model quotes against source Markdown. Requires exact numbers/words, allowing only
/// dropped citations, PDF ligature drops, ellipsis skips, and up to 2 articles.
struct Evidence {
    struct Match: Equatable {
        var section: String?
    }

    private let source: Canonical
    private let headings: [(at: Int, title: String)]
    private let articles: [Int: Int], citations: [Int: Int]

    init(_ markdown: String) {
        let scalars = Array(markdown.unicodeScalars)
        source = Canonical(scalars)
        headings = Self.headings(in: scalars)
        articles = Self.articles(in: source)
        citations = Dictionary(source.citations.map { ($0.lowerBound, $0.upperBound) }) { max($0, $1) }
    }

    /// `hint` only breaks ties among verified matches.
    func find(_ quote: String, hint: String? = nil, minimumWords: Int = 4) -> Match? {
        let parts = quote.split(separator: /\[?(?:\.{3,}|…)\]?/).map { Pattern(Canonical(String($0))) }.filter { !$0.bytes.isEmpty }
        // Try literal match first in case ellipsis appears in the source.
        if parts.count > 1, let match = find([Pattern(Canonical(quote))], hint: hint, minimumWords: minimumWords) { return match }
        return find(parts, hint: hint, minimumWords: minimumWords)
    }

    private func find(_ parts: [Pattern], hint: String?, minimumWords: Int) -> Match? {
        guard let first = parts.first, parts.reduce(0, { $0 + $1.wordCount }) >= minimumWords,
              parts.count == 1 || parts.allSatisfy({ $0.wordCount >= 4 }) else { return nil }

        var found: [String?] = []
        for token in source.tokens {
            guard var end = match(first, at: token.start) else { continue }
            // Ellipsis segments must appear in order within 40 tokens of each other.
            var complete = true
            for part in parts.dropFirst() {
                let after = source.tokens[source.tokens.partitioningIndex { $0.start >= end }...].prefix(40)
                guard let next = after.lazy.compactMap({ match(part, at: $0.start) }).first else { complete = false; break }
                end = next
            }
            guard complete else { continue }
            let section = self.section(at: token.source)
            if let hint, let section, Self.same(hint, section) { return Match(section: section) }
            found.append(section)
            if found.count == 20 || hint == nil { break }
        }
        return found.first.map(Match.init)
    }

    // MARK: - Matching

    fileprivate struct Pattern {
        let bytes: [UInt8]
        let wordCount: Int
        let articles: [Int: Int]
        /// Ligature end offsets (tolerates PDF ligature drops like "signi cant").
        let ligatures: [Int: [Int]]

        init(_ text: Canonical) {
            bytes = text.bytes
            wordCount = text.wordCount
            articles = Evidence.articles(in: text)
            var found: [Int: [Int]] = [:]
            for start in text.bytes.indices where text.bytes[start] == UInt8(ascii: "f") {
                let ends = ["ffi", "ffl", "ff", "fi", "fl"].filter { text.bytes[start...].starts(with: $0.utf8) }.map { start + $0.utf8.count }
                if !ends.isEmpty { found[start] = ends }
            }
            ligatures = found
        }
    }

    private struct Step: Hashable {
        var q: Int, s: Int
        /// Remaining skip budgets.
        var articles: Int, ligatures: Int
    }

    /// Returns end byte offset of a match starting at `origin`, or `nil`.
    private func match(_ quote: Pattern, at origin: Int) -> Int? {
        let s = source.bytes, q = quote.bytes
        let budget = Step(q: 0, s: origin, articles: min(2, 1 + quote.wordCount / 24), ligatures: 3)
        var open = [budget]
        if let end = quote.articles[0] { open.append(.init(q: end, s: origin, articles: budget.articles - 1, ligatures: 3)) }
        for end in quote.ligatures[0] ?? [] { open.append(.init(q: end, s: origin, articles: budget.articles, ligatures: 2)) }
        open.removeAll { $0.q >= q.count || q[$0.q] != s[origin] }
        guard !open.isEmpty else { return nil }

        var seen: Set<Step> = []
        while var at = open.popLast() {
            guard seen.insert(at).inserted else { continue }
            while true {
                if at.q == q.count {
                    // Require end on a token boundary.
                    let index = source.tokens.partitioningIndex { $0.end >= at.s }
                    if index < source.tokens.count, source.tokens[index].end == at.s { return at.s }
                    break
                }
                if at.s > origin {
                    if let end = citations[at.s] { open.append(.init(q: at.q, s: end, articles: at.articles, ligatures: at.ligatures)) }
                    if at.articles > 0 {
                        if let end = articles[at.s] { open.append(.init(q: at.q, s: end, articles: at.articles - 1, ligatures: at.ligatures)) }
                        if let end = quote.articles[at.q] { open.append(.init(q: end, s: at.s, articles: at.articles - 1, ligatures: at.ligatures)) }
                    }
                    if at.ligatures > 0, let ends = quote.ligatures[at.q] {
                        for end in ends { open.append(.init(q: end, s: at.s, articles: at.articles, ligatures: at.ligatures - 1)) }
                    }
                }
                guard at.s < s.count, q[at.q] == s[at.s] else { break }
                at.q += 1; at.s += 1
            }
        }
        return nil
    }

    private static func articles(in text: Canonical) -> [Int: Int] {
        var found: [Int: Int] = [:]
        for token in text.tokens where !token.isNumber && token.end - token.start <= 3 {
            let word = text.bytes[token.start..<token.end]
            if word.elementsEqual("the".utf8) || word.elementsEqual("a".utf8) || word.elementsEqual("an".utf8) { found[token.start] = token.end }
        }
        return found
    }

    // MARK: - Sections

    private func section(at position: Int) -> String? {
        let index = headings.partitioningIndex { $0.at > position }
        return index > 0 ? headings[index - 1].title : nil
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        func plain(_ text: String) -> [UInt8] {
            let text = Canonical(text)
            return text.tokens.filter { !$0.isNumber }.flatMap { text.bytes[$0.start..<$0.end] }
        }
        let a = plain(a)
        return !a.isEmpty && a == plain(b)
    }

    static func headings(in s: [Unicode.Scalar]) -> [(at: Int, title: String)] {
        var found: [(at: Int, level: Int, title: String)] = []
        var fenced = false
        var start = 0
        while start < s.count {
            let end = s[start...].firstIndex(of: "\n") ?? s.count
            defer { start = end + 1 }
            guard let mark = s[start..<end].first, mark == "#" || mark == "`" || mark == "~" else { continue }
            let line = String(String.UnicodeScalarView(s[start..<end]))
            if line.hasPrefix("```") || line.hasPrefix("~~~") { fenced.toggle(); continue }
            guard !fenced, let match = line.firstMatch(of: /^(#{1,6})\s+(.+?)\s*#*$/) else { continue }
            let title = match.2.replacing(/\*\*|__|`|\[\^[^\]]*\]/, with: "").replacing(/\[([^\]]*)\]\([^)]*\)/) { String($0.1) }
                .trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { found.append((start, match.1.count, title)) }
        }
        // Drop a lone top-level `#` heading (document title, not a section).
        if let first = found.first, first.level == 1, !found.dropFirst().contains(where: { $0.level == 1 }) { found.removeFirst() }
        return found.map { ($0.at, $0.title) }
    }
}

extension RandomAccessCollection where Index == Int {
    /// Binary search for the first index satisfying `belongs` in a partitioned collection.
    func partitioningIndex(where belongs: (Element) -> Bool) -> Int {
        var low = startIndex, high = endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if belongs(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
