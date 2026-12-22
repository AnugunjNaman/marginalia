import Foundation
import GRDB
import MarginaliaCore

struct Query: Sendable {
    struct Unit: Sendable, Hashable {
        var text: String
        var isPrefix = false
    }
    var units: [Unit] = []

    init(_ raw: String) {
        let text = raw.precomposedStringWithCanonicalMapping.filter { $0 != "\0" }
        for (i, part) in text.split(separator: "\"", omittingEmptySubsequences: false).enumerated() {
            if i % 2 == 1, text.count(where: { $0 == "\"" }) > i {
                units.append(Unit(text: part.split(whereSeparator: \.isWhitespace).joined(separator: " ")))
            } else {
                units += part.split(whereSeparator: \.isWhitespace).map { Unit(text: String($0)) }
            }
        }
        units.removeAll { !$0.text.contains { $0.isLetter || $0.isNumber } }
        units = Array(units.prefix(12))
        if let last = units.indices.last, text.last?.isWhitespace == false, text.last != "\"" { units[last].isPrefix = true }
    }

    var words: [String] { units.flatMap { $0.text.split { !$0.isLetter && !$0.isNumber }.map(String.init) } }
}

extension Query.Unit {
    /// Quotes all terms so user input is never interpreted as FTS5 operators.
    var pattern: String {
        let quoted = { (text: String) in "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        if isPrefix { return quoted(text) + "*" }
        // Match singular form for trailing-'s' words.
        if text.utf8.count > 4, text.utf8.last == UInt8(ascii: "s"), !text.contains(" ") { return quoted(text) + " OR " + quoted(String(text.dropLast())) }
        return quoted(text)
    }
}

struct Tally {
    var score = 0.0
    var matched: UInt64 = 0
}

extension Index {
    /// title, people, summary, notes, tags, transcript
    private static let weights = "10.0, 4.0, 4.0, 5.0, 7.0, 3.0"

    /// Runs one FTS5 query per unit across `facts` and `body` and sums BM25 scores.
    static func tally(_ units: [Query.Unit], _ db: Database, within: Set<Int64>? = nil) throws -> [Int64: Tally] {
        var result: [Int64: Tally] = [:]
        for (i, unit) in units.enumerated() {
            var sources = [("facts", ", " + weights)]
            // Skip `body` for 1–2 char prefixes to avoid matching every document.
            if !unit.isPrefix || unit.text.count > 2 { sources.append(("body", "")) }
            for (table, weights) in sources {
                let rows = try Row.fetchCursor(db.cachedStatement(sql: "SELECT rowid, bm25(\(table)\(weights)) FROM \(table) WHERE \(table) MATCH ?"), arguments: [unit.pattern])
                while let row = try rows.next() {
                    let key: Int64 = row[0]
                    if let within, !within.contains(key) { continue }
                    result[key, default: Tally()].score -= row[1] as Double
                    result[key, default: Tally()].matched |= 1 << UInt64(i)
                }
            }
        }
        return result
    }

    static func ranked(_ tally: [Int64: Tally], words: Int, limit: Int) -> [Int64] {
        let all = UInt64(1) << UInt64(words) - 1
        let sorted = tally.sorted { a, b in
            let (x, y) = (a.value.matched == all, b.value.matched == all)
            return x != y ? x : (a.value.score, a.key) > (b.value.score, b.key)
        }
        return sorted.lazy.filter { $0.value.matched.nonzeroBitCount * 2 >= words }.prefix(limit).map(\.key)
    }

    /// Reciprocal rank fusion (k = 60).
    static func fuse<K: Hashable>(_ lists: [(ranking: [K], weight: Double)]) -> [K] {
        var scores: [K: Double] = [:], order: [K: Int] = [:]
        for (ranking, weight) in lists {
            for (rank, key) in ranking.enumerated() {
                scores[key, default: 0] += weight / Double(60 + rank + 1)
                if order[key] == nil { order[key] = order.count }
            }
        }
        return scores.keys.sorted { (scores[$0]!, order[$1]!) > (scores[$1]!, order[$0]!) }
    }

    /// Extracts top TF-IDF terms from `text` against the index vocabulary.
    static func salient(_ text: String, _ db: Database, limit: Int) throws -> [(unit: Query.Unit, weight: Double)] {
        var counts: [String: Int] = [:]
        for word in Terms.words(text) where word.utf8.count > 2 && !Terms.common.contains(word) { counts[word, default: 0] += 1 }
        let total = Double(try Int.fetchOne(db, sql: "SELECT count(*) FROM item") ?? 0) + 1
        let lookup = try db.cachedStatement(sql: "SELECT max(coalesce((SELECT doc FROM facts_terms WHERE term = ?1), 0), coalesce((SELECT doc FROM body_terms WHERE term = ?1), 0))")
        var found: [(unit: Query.Unit, weight: Double)] = []
        for (word, count) in counts.sorted(by: { ($0.value, $0.key) > ($1.value, $1.key) }).prefix(150) {
            let documents = try Int.fetchOne(lookup, arguments: [word]) ?? 0
            guard documents > 0 else { continue }
            let rarity = log(1 + (total - Double(documents) + 0.5) / (Double(documents) + 0.5))
            found.append((Query.Unit(text: word), rarity * (1 + log(Double(count)))))
        }
        return Array(found.sorted { ($0.weight, $0.unit.text) > ($1.weight, $1.unit.text) }.prefix(limit))
    }
}

/// Lowercase/diacritic-folded tokenization matching the FTS5 `unicode61` tokenizer.
enum Terms {
    static let common: Set<String> = Set("""
        the and for with that this from are was were been have has had not but can could will would should may might our their they them there these those
        which what when where who how why than then into over under between about above after before such also more most some any all each other its his her you your
        use used using uses based show shows shown propose proposed paper work works approach method methods results result new one two via per both only very just like
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func fold(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 128 } ? text.lowercased() : text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }
    static func words(_ text: String) -> [String] { fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init) }

    static func counts(_ terms: [String], in text: String) -> (counts: [Int], words: Int) {
        let index = Dictionary(terms.enumerated().map { ($1, $0) }) { first, _ in first }
        var counts = [Int](repeating: 0, count: terms.count), total = 0
        for word in fold(text).utf8.split(whereSeparator: { !(($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 >= 128) }) {
            total += 1
            guard word.count > 2, let key = String(word) else { continue }
            if let i = index[key] ?? (key.utf8.last == 115 ? index[String(key.dropLast())] : nil) { counts[i] += 1 }
        }
        return (counts, total)
    }
}

enum Excerpt {
    static let length = 220

    static func make(_ text: String, _ units: [Query.Unit]) -> String? {
        let words = units.map(\.text).sorted { $0.count > $1.count }
        guard let first = locate(text, words) else { return nil }
        var start = text.index(first.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
        let lead = text[start..<first.lowerBound]
        if let stop = lead.lastIndex(where: { ".!?\n".contains($0) }) { start = text.index(after: stop) }
        else if start != text.startIndex, let space = lead.firstIndex(where: \.isWhitespace) { start = text.index(after: space) }
        let cutsIn = start != text.startIndex && !".!?\n".contains(text[text.index(before: start)])
        var end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
        let cutsOut = end != text.endIndex
        if cutsOut, let space = text[first.upperBound..<max(end, first.upperBound)].lastIndex(where: \.isWhitespace) { end = space }
        let line = text[start..<max(end, first.upperBound)].split(whereSeparator: \.isWhitespace)
            .map { $0.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "") }
            .filter { !$0.allSatisfy { "#>|-*".contains($0) } || $0 == "-" }.joined(separator: " ")
        return (cutsIn ? "…" : "") + mark(line, words) + (cutsOut ? "…" : "")
    }

    static func mark(_ text: String, _ words: [String]) -> String {
        var ranges: [Range<String.Index>] = []
        for word in words {
            var from = text.startIndex
            while let range = find(word, in: text, from: from) {
                if !ranges.contains(where: { $0.overlaps(range) }) { ranges.append(range) }
                from = range.upperBound
            }
        }
        var result = "", position = text.startIndex
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            result += text[position..<range.lowerBound] + "**" + text[range] + "**"
            position = range.upperBound
        }
        return result + text[position...]
    }

    /// Picks the match location with the highest query-term density within one excerpt window.
    private static func locate(_ text: String, _ words: [String]) -> Range<String.Index>? {
        var best: (range: Range<String.Index>, near: Int)?
        for word in words {
            guard let range = find(word, in: text, from: text.startIndex) else { continue }
            guard words.count > 1 else { return range }
            let end = text.index(range.upperBound, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            let window = String(text[range.lowerBound..<end])
            let near = words.count { find($0, in: window, from: window.startIndex) != nil }
            if near > best?.near ?? 0 { best = (range, near) }
        }
        return best?.range
    }

    static func find(_ word: String, in text: String, from: String.Index) -> Range<String.Index>? {
        // Fast ASCII byte scan; `String.range(of:)` is too slow on long documents.
        if word.utf8.allSatisfy({ $0 < 128 }) {
            if let hit = findBytes(word, in: text, from: from) { return hit }
            if text.utf8.count > 20_000 { return nil }
        }
        var from = from
        while let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
            if range.lowerBound == text.startIndex { return range }
            let before = text[text.index(before: range.lowerBound)]
            if !before.isLetter && !before.isNumber { return range }
            from = range.upperBound
        }
        return nil
    }

    private static func findBytes(_ word: String, in text: String, from: String.Index) -> Range<String.Index>? {
        let lower = { (c: UInt8) in (65...90).contains(c) ? c | 32 : c }
        let needle = word.utf8.map(lower)
        let start = text.utf8.distance(from: text.startIndex, to: from)
        let found: Int?? = text.utf8.withContiguousStorageIfAvailable { bytes in
            guard let first = needle.first, bytes.count >= needle.count else { return nil }
            var i = start
            while i <= bytes.count - needle.count {
                if lower(bytes[i]) == first {
                    let previous = i == 0 ? 32 : lower(bytes[i - 1])
                    let inWord = (97...122).contains(previous) || (48...57).contains(previous) || previous >= 128
                    if !inWord, needle.indices.allSatisfy({ lower(bytes[i + $0]) == needle[$0] }) { return i }
                }
                i += 1
            }
            return nil
        }
        guard let offset = found ?? nil else { return nil }
        let lowerBound = text.utf8.index(text.startIndex, offsetBy: offset)
        // A combining accent right after the match would split a character.
        guard let begin = lowerBound.samePosition(in: text), let end = text.utf8.index(lowerBound, offsetBy: needle.count).samePosition(in: text) else { return nil }
        return begin..<end
    }
}
