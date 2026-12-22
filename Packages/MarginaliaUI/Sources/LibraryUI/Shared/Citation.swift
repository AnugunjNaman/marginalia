import Foundation
import MarginaliaCore

enum Citation {
    /// Generates a `.bib` file sorted by deduplicated key, omitting items without loaded metadata.
    static func file(_ details: [ItemDetail], now: Date = .now) -> (text: String, count: Int) {
        var used: Set<String> = []
        let entries = details.filter { isReady($0.item) }
            .map { (key: key(of: $0.item, title: $0.title), detail: $0) }
            .sorted { ($0.key, $0.detail.id) < ($1.key, $1.detail.id) }
            .map { entry in
                var key = entry.key, number = 1
                while !used.insert(key).inserted { number += 1; key = entry.key + suffix(number) }
                return bibTeX(entry.detail.item, title: entry.detail.title, key: key, now: now)
            }
        return (entries.map { $0 + "\n" }.joined(separator: "\n"), entries.count)
    }

    static func isReady(_ item: Item) -> Bool {
        guard item.url != nil, let state = item.stages[.metadata] else { return item.url != nil }
        return state.status == .done || item.publishedAt != nil || !item.authors.isEmpty || item.tweet != nil
    }

    private static func suffix(_ number: Int) -> String { number <= 26 ? String(UnicodeScalar(UInt8(96 + number))) : "-\(number)" }

    static func bibTeX(_ item: Item, title: String? = nil, key: String? = nil, now: Date = .now) -> String {
        let authors = names(item), year = year(item)
        var fields: [(String, String)] = [("title", "{\(escape(title ?? item.title))}")]
        // Wrap names containing " and " in braces so BibTeX doesn't split them.
        if !authors.isEmpty { fields.append(("author", authors.map { $0.contains(" and ") ? "{\(escape($0))}" : escape(lastFirst($0)) }.joined(separator: " and "))) }
        if let year { fields.append(("year", String(year))) }
        if let arxiv = item.arxiv {
            fields.append(("eprint", arxiv.id))
            fields.append(("archivePrefix", "arXiv"))
            if let category = arxiv.primaryCategory { fields.append(("primaryClass", category)) }
            if let doi = arxiv.doi { fields.append(("doi", doi)) }
            if let journal = arxiv.journalRef { fields.append(("note", escape(journal))) }
        } else {
            if let site = item.siteName { fields.append(("howpublished", escape(site))) } else if item.tweet != nil { fields.append(("howpublished", "X")) }
            if item.url != nil { fields.append(("note", "Accessed " + now.formatted(.iso8601.year().month().day()))) }
        }
        if let url = item.url { fields.append(("url", url.absoluteString)) }
        let width = fields.map(\.0.count).max() ?? 0
        let body = fields.map { "  \($0.0.padding(toLength: width, withPad: " ", startingAt: 0)) = {\($0.1)}" }.joined(separator: ",\n")
        return "@misc{\(key ?? self.key(of: item, title: title)),\n\(body)\n}"
    }

    private static func names(_ item: Item) -> [String] { item.tweet.map { [$0.authorName] } ?? item.authors }
    private static func year(_ item: Item) -> Int? { item.publishedAt.map { Calendar(identifier: .gregorian).component(.year, from: $0) } }
    private static func key(of item: Item, title: String?) -> String { key(authors: names(item), year: year(item), title: title ?? item.title) }

    /// Formats "First [von] Last" as "[von] Last, First".
    static func lastFirst(_ name: String) -> String {
        let words = name.split(separator: " ")
        guard words.count > 1, !name.contains(",") else { return name }
        var start = words.count - 1
        while start > 1, words[start - 1].first?.isLowercase == true { start -= 1 }
        return words[start...].joined(separator: " ") + ", " + words[..<start].joined(separator: " ")
    }

    static func key(authors: [String], year: Int?, title: String) -> String {
        func ascii(_ text: some StringProtocol) -> String {
            String(text).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US")).filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        let skipped: Set = ["a", "an", "the", "on", "of", "in", "to", "for", "and", "with", "is", "are", "what", "how"]
        let word = title.split { !$0.isLetter && !$0.isNumber }.map(ascii).first { !$0.isEmpty && !skipped.contains($0) } ?? ""
        let author = authors.first.map { ascii(lastFirst($0).prefix { $0 != "," }) } ?? ""
        return (author.isEmpty ? "item" : author) + (year.map(String.init) ?? "") + word
    }

    /// Preserves LaTeX titles as-is; escapes BibTeX special characters in plain text.
    private static func escape(_ text: String) -> String {
        let text = hasMatchingBraces(text) ? text : text.filter { $0 != "{" && $0 != "}" }
        if text.contains("$") || text.contains("\\") { return text }
        return text.replacing(/[&%#_]/) { "\\" + $0.0 }
    }

    /// Unbalanced braces would corrupt subsequent BibTeX entries.
    private static func hasMatchingBraces(_ text: String) -> Bool {
        var depth = 0
        for c in text { if c == "{" { depth += 1 } else if c == "}" { depth -= 1; if depth < 0 { return false } } }
        return depth == 0
    }
}
