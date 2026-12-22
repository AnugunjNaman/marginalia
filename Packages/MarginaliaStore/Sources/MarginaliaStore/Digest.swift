import Foundation
import GRDB
import MarginaliaCore

extension LibraryDigest: Document {
    static var supported: Int { 1 }

    /// Deterministic winner: most distinct items, then newest timestamp, then serialized content.
    static func best(_ versions: [(file: LibraryDigest, date: Date)]) -> LibraryDigest {
        versions.map(\.file).max { ($0.rank) < ($1.rank) }!
    }
    private var rank: (Int, Date, String) { (Set(itemIDs).count, at, (try? data).map { String(decoding: $0, as: UTF8.self) } ?? "") }

    var citedIDs: Set<ItemID> { Set(text.matches(of: Self.citation).flatMap { Self.ids($0.output.1) }) }

    /// Replaces bracketed item ID citations with titles; leaves Markdown links and unknown IDs unchanged.
    func readable(titles: [ItemID: String]) -> String {
        let body = text.replacing(Self.citation) { match in
            let ids = Self.ids(match.output.1)
            guard ids.contains(where: { titles[$0] != nil }) else { return String(match.output.0) }
            return "[" + ids.map { titles[$0] ?? $0 }.joined(separator: "; ") + "]"
        }
        return "# Library Digest\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))\n"
    }

    private static var citation: Regex<(Substring, Substring)> { /\[([A-Za-z0-9][A-Za-z0-9._\-]*(?:\s*[,;]\s*[A-Za-z0-9][A-Za-z0-9._\-]*)*)\](?!\()/ }
    private static func ids(_ list: Substring) -> [ItemID] {
        list.split { ",; ".contains($0) }.map(String.init)
    }
}

extension AppFailure {
    static let newerDigest = AppFailure(.other, "The library digest was saved by a newer version of Marginalia. Update the app on this device to change it.")
}

extension LibraryStore {
    public func cards() async throws -> [LibraryCard] { try await index.cards(folders: sendableFolders) }

    public func digest() async throws -> LibraryDigest? { try await readSetting(layout.digest, \.digest, newer: .newerDigest) }

    /// Does not announce a change to avoid sync feedback loops between devices.
    public func saveDigest(_ digest: LibraryDigest?) async throws {
        // Ignore readable-copy write failures so a saved digest still succeeds.
        try await writeSetting(layout.digest, \.digest, newer: .newerDigest, after: {
            if digest == nil { try writeReadableDigest(nil) } else { try? writeReadableDigest(digest) }
        }) { _, _ in digest }
    }

    private func writeReadableDigest(_ digest: LibraryDigest?) throws {
        try writeGenerated(digest.map { $0.readable(titles: (try? index.titles($0.citedIDs)) ?? [:]) }, to: layout.readableDigest)
    }

    /// Must run on `writer`.
    func settleDigest() {
        let settled = settleSetting(layout.digest, newer: .newerDigest, LibraryDigest.best)
        let copies = copies(of: layout.readableDigest), conflicts = conflicts(of: layout.readableDigest)
        guard settled || !copies.isEmpty || !conflicts.isEmpty else { return }
        for conflict in conflicts {
            guard let data = try? conflict.read() else { continue }
            if GeneratedFile.isEdited(data), (try? setAside(data, layout.readableDigest.lastPathComponent, in: folder, as: "replaced")) == nil { continue }
            try? conflict.resolve()
        }
        // Trash duplicate copies in case the user edited them.
        for copy in copies { try? discard(copy) }
        // Skip if still in iCloud to avoid blocking `writer`.
        guard disk.info(layout.digest.path)?.isLocal == true, case .current(let digest) = Decoded<LibraryDigest>(try? Data(contentsOf: layout.digest)) else { return }
        try? writeReadableDigest(digest)
    }
}

extension Index {
    /// Stable oldest-first order across devices to preserve prompt prefix caching.
    func cards(folders: [String]) async throws -> [LibraryCard] {
        try await read { db in
            var cards: [LibraryCard] = []
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, category, title, gist, terms, year, projects FROM item
                WHERE gist IS NOT NULL AND \(Self.sendable(folders.count)) ORDER BY added, id
                """, arguments: StatementArguments(folders))
            while let row = try rows.next() {
                guard let category = Category(rawValue: row[1]) else { continue }
                cards.append(LibraryCard(id: row[0], category: category, title: row[2], gist: row[3], keyTerms: Self.unpack(row[4]), year: row[5], projects: Self.unpack(row[6])))
            }
            return cards
        }
    }

    func titles(_ ids: Set<ItemID>) throws -> [ItemID: String] {
        guard !ids.isEmpty else { return [:] }
        return try readNow { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, title FROM item WHERE id IN (\(databaseQuestionMarks(count: ids.count)))",
                                                              arguments: StatementArguments(Array(ids))).map { ($0[0], $0[1]) })
        }
    }

    static func gist(_ detail: ItemDetail) -> String? {
        let line = { (text: String?) in text?.split(whereSeparator: \.isWhitespace).joined(separator: " ").nonBlank }
        return line(detail.idea?.drafts.last?.pitch) ?? line(detail.ai.summary?.tldr) ?? line(detail.item.abstract).map(opening)
    }

    static func opening(_ text: String) -> String {
        guard text.count > 160 else { return text }
        var end = text.startIndex
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .substringNotRequired]) { _, range, _, stop in
            if end != text.startIndex, text.distance(from: text.startIndex, to: range.upperBound) > 320 { stop = true; return }
            end = range.upperBound
            if text.distance(from: text.startIndex, to: end) >= 120 { stop = true }
        }
        let found = text[..<end].trimmingCharacters(in: .whitespaces)
        guard found.isEmpty || found.count > 400 else { return found }
        let cut = text.prefix(320)
        return cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)] + "…"
    }
}
