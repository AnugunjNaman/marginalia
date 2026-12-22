import Foundation
import MarginaliaCore

/// Deterministic, commutative conflict resolution so devices converge on identical bytes.
enum Merge {
    /// Returns `nil` when either version has a newer schema and cannot be merged safely.
    static func data(_ file: ItemFile, _ a: Data, _ b: Data, in spot: Spot) throws -> Data? {
        switch file {
        case .item: try merge(Item.decode(a, in: spot), Item.decode(b, in: spot), a, b, item)
        case .ai: try merge(Decoded(a), Decoded(b), a, b, ai)
        case .user: try merge(Decoded<UserFile>(a), Decoded(b), a, b) { UserFile(user($0.fields, $1.fields)) }
        case .idea: try merge(Decoded(a), Decoded(b), a, b, idea)
        case .notes: Data(text(String(decoding: a, as: UTF8.self), String(decoding: b, as: UTF8.self)).utf8)
        case .source: ranked(a, b, by: \.count).0
        }
    }

    static func isDamaged(_ file: ItemFile, _ data: Data, in spot: Spot) -> Bool {
        switch file {
        case .item: Item.decode(data, in: spot).isDamaged
        case .ai: Decoded<AIOutput>(data).isDamaged
        case .user: Decoded<UserFile>(data).isDamaged
        case .idea: Decoded<Idea>(data).isDamaged
        case .notes: String(validating: data, as: UTF8.self) == nil
        case .source: false
        }
    }

    /// True if merging drops a user-authored title override or idea entry text from `old`.
    static func dropsWords(_ file: ItemFile, of old: Data, in merged: Data) -> Bool {
        switch file {
        case .user:
            let title = { (data: Data) in Decoded<UserFile>(data).value?.fields.titleOverride }
            return title(old) != nil && title(old) != title(merged)
        case .idea:
            let texts = { (data: Data) in Set(Decoded<Idea>(data).value?.entries.map(\.text).filter { !$0.isBlank } ?? []) }
            return !texts(old).isSubset(of: texts(merged))
        default: return false
        }
    }

    private static func merge<T: Document>(_ x: Decoded<T>, _ y: Decoded<T>, _ a: Data, _ b: Data, _ rule: (T, T) -> T) throws -> Data? {
        switch (x, y) {
        case (.newer, _), (_, .newer): nil
        case (.current(let x), .current(let y)): x == y ? a : try rule(x, y).data
        case (.damaged, .current): b
        default: a
        }
    }

    /// Orders highest score first, breaking ties by canonical JSON bytes for commutativity.
    private static func ranked<T: Encodable, S: Comparable>(_ a: T, _ b: T, by score: (T) -> S) -> (T, T) {
        let (x, y) = (score(a), score(b))
        if x != y { return x > y ? (a, b) : (b, a) }
        let bytes = { (value: T) in (try? Coding.encoder().encode([value])).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        return bytes(a) >= bytes(b) ? (a, b) : (b, a)
    }

    private static func union<T, K: Hashable>(_ a: [T], _ b: [T], by key: (T) -> K) -> [T] {
        var seen = Set(a.map(key))
        return a + b.filter { seen.insert(key($0)).inserted }
    }

    static func item(_ a: Item, _ b: Item) -> Item {
        func score(_ item: Item) -> Int {
            let facts: [Bool] = [item.url != nil, !item.authors.isEmpty, item.publishedAt != nil, item.abstract != nil, item.siteName != nil,
                                 item.arxiv != nil, item.tweet != nil, item.sourceKind != nil, item.wordCount != nil]
            return item.stages.values.count { $0.status == .done } * 100 + item.attachments.count * 10 + facts.count { $0 }
        }
        let ordered = score(a) == score(b) && a.updatedAt != b.updatedAt ? (a.updatedAt > b.updatedAt ? (a, b) : (b, a)) : ranked(a, b, by: score)
        var best = ordered.0
        let other = ordered.1
        best.url = best.url ?? other.url
        if best.authors.isEmpty { best.authors = other.authors }
        best.publishedAt = best.publishedAt ?? other.publishedAt
        best.abstract = best.abstract ?? other.abstract
        best.siteName = best.siteName ?? other.siteName
        best.arxiv = best.arxiv ?? other.arxiv
        best.tweet = best.tweet ?? other.tweet
        best.sourceKind = best.sourceKind ?? other.sourceKind
        best.wordCount = best.wordCount ?? other.wordCount
        best.linkedFolderID = best.linkedFolderID ?? other.linkedFolderID
        best.addedAt = min(a.addedAt, b.addedAt)
        best.updatedAt = max(a.updatedAt, b.updatedAt)
        best.attachments = union(best.attachments, other.attachments, by: \.fileName)
        best.linkedItemIDs = union(best.linkedItemIDs, other.linkedItemIDs) { $0 }
        best.stages.merge(other.stages) { mine, theirs in mine.status != .done && theirs.status == .done ? theirs : mine }
        return best
    }

    static func ai(_ a: AIOutput, _ b: AIOutput) -> AIOutput {
        func summaryScore(_ s: Summary) -> Int {
            [s.tldr, s.coreIdea].count { !$0.isEmpty } * 10 + s.contributions.count + s.results.count { $0.verified } * 2 + s.results.count + s.limitations.count
                + s.tags.count + s.keyTerms.count
        }
        func newest<T: Encodable>(_ x: T, _ y: T, _ date: (T) -> Date?, _ score: (T) -> Int) -> T {
            let (p, q) = (score(x), score(y))
            if p != q { return p > q ? x : y }
            let (d, e) = (date(x) ?? .distantPast, date(y) ?? .distantPast)
            return d == e ? ranked(x, y) { _ in 0 }.0 : (d > e ? x : y)
        }
        var result = a
        result.summary = switch (a.summary, b.summary) {
        case (let x?, let y?): newest(x, y, \.provenance?.at, summaryScore)
        case (let x, let y): x ?? y
        }
        // Prefer the most recent relevance evaluation.
        result.relevance = switch (a.relevance, b.relevance) {
        case (let x?, let y?): newest(x, y, \.provenance?.at) { _ in 0 }
        case (let x, let y): x ?? y
        }
        return result
    }

    static func user(_ a: UserFields, _ b: UserFields) -> UserFields {
        let (new, old) = a.updatedAt == b.updatedAt ? ranked(a, b) { _ in 0 } : (a.updatedAt > b.updatedAt ? (a, b) : (b, a))
        var result = new
        result.titleOverride = new.titleOverride ?? old.titleOverride
        if new.tags != nil || old.tags != nil { result.tags = union(new.tags ?? [], old.tags ?? []) { $0.lowercased() } }
        result.projects = union(new.projects, old.projects) { $0.lowercased() }
        return result
    }

    static func idea(_ a: Idea, _ b: Idea) -> Idea {
        var entries = Dictionary(a.entries.map { ($0.id, $0) }) { first, _ in first }
        for entry in b.entries {
            entries[entry.id] = entries[entry.id].map { mine in
                var best = ranked(mine, entry) { $0.text.count }.0
                best.audioFile = best.audioFile ?? mine.audioFile ?? entry.audioFile
                best.duration = best.duration ?? mine.duration ?? entry.duration
                return best
            } ?? entry
        }
        var drafts = Dictionary(a.drafts.map { ($0.id, $0) }) { first, _ in first }
        for draft in b.drafts { drafts[draft.id] = drafts[draft.id].map { ranked($0, draft) { $0.entryIDs.count }.0 } ?? draft }
        var result = Idea(entries: entries.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) },
                          drafts: drafts.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) })
        result.schema = max(a.schema, b.schema)
        return result
    }

    /// Line-based three-way merge; conflicting hunks keep both sides.
    static func threeWay(base: String, mine: String, theirs: String) -> String {
        // Never overwrite local text with a blank remote file.
        if theirs == base || mine == theirs || theirs.isBlank { return mine }
        if mine == base { return theirs }
        let b = lines(base), m = lines(mine), t = lines(theirs), inMine = places(of: b, in: m), inTheirs = places(of: b, in: t)
        var result: [String] = [], start = (b: 0, m: 0, t: 0)
        func settle(_ end: (b: Int, m: Int, t: Int)) {
            let old = b[start.b..<end.b], x = m[start.m..<end.m], y = t[start.t..<end.t]
            if x.elementsEqual(y) || y.elementsEqual(old) { result += x } else if x.elementsEqual(old) { result += y } else { result += x + added(y, to: old + x) }
        }
        for i in b.indices {
            guard let j = inMine[i], let k = inTheirs[i] else { continue }
            settle((i, j, k))
            result.append(b[i])
            start = (i + 1, j + 1, k + 1)
        }
        settle((b.count, m.count, t.count))
        return result.joined(separator: "\n")
    }

    private static func lines(_ text: String) -> [String] { text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(Substring($0)) } }

    /// Maps each index of `base` to its unchanged index in `text`, or `nil`.
    private static func places(of base: [String], in text: [String]) -> [Int?] {
        var removed: Set<Int> = [], inserted: Set<Int> = []
        for change in text.difference(from: base) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result = [Int?](repeating: nil, count: base.count)
        for (i, j) in zip(base.indices.filter { !removed.contains($0) }, text.indices.filter { !inserted.contains($0) }) { result[i] = j }
        return result
    }

    private static func added(_ lines: ArraySlice<String>, to known: ArraySlice<String>) -> [String] {
        let trim = { (line: String) in line.trimmingCharacters(in: .whitespaces) }
        let known = Set(known.map(trim))
        var result: [String] = [], blank = false
        for line in lines {
            if line.isBlank { blank = true; continue }
            if !known.contains(trim(line)) { result += blank ? ["", line] : [line] }
            blank = false
        }
        return result
    }

    static let divider = "---", heading = "_From another device:_"

    /// Commutative two-way merge when no common ancestor exists.
    static func text(_ a: String, _ b: String) -> String {
        let (long, short) = ranked(a, b, by: \.utf8.count)
        return keep(short, in: long)
    }

    /// Appends lines from `theirs` not already present in `mine` or `base`.
    static func keep(_ theirs: String, in mine: String, base: String = "") -> String {
        let lines = { (text: String) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) } }
        let known = Set(lines(mine) + lines(base) + [divider, heading, ""])
        var added: [String] = []
        for line in theirs.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let isNew = !known.contains(line.trimmingCharacters(in: .whitespaces))
            if isNew { added.append(String(line)) } else if let last = added.last, !last.isEmpty { added.append("") }
        }
        while added.last?.isEmpty == true { added.removeLast() }
        guard !added.isEmpty else { return mine }
        let new = added.joined(separator: "\n") + "\n"
        guard !mine.isBlank else { return new }
        var end = mine[...]
        while end.last?.isWhitespace == true { end.removeLast() }
        return "\(end)\n\n\(divider)\n\(heading)\n\n\(new)"
    }
}
