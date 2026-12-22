import Foundation
import GRDB
import MarginaliaCore
import Synchronization

extension LibraryStore {
    enum Body { case never, research, always }
    struct Material: Sendable { var spot: Spot; var title: String; var parts: [String] }

    /// Blocking. Chunks an item's text into passages; returns `nil` if required `source.md` is still in iCloud.
    static func material(_ key: Int64, body: Body, _ index: Index, _ layout: Layout, _ disk: Disk) throws -> Material? {
        let found = try index.readNow { db in
            try Row.fetchOne(db, sql: "SELECT id, category, folder IS NOT NULL, title, data, s5 FROM item JOIN doc USING(key) WHERE key = ?", arguments: [key])
                .map { row in (Spot(id: row[0], category: Category(rawValue: row[1]) ?? .research, linked: row[2]), row[3] as String, row[4] as Data, row[5] as Int64) }
        }
        guard let (spot, title, data, source) = found else { return nil }
        // Drop the 4th section (relevance) so previous model outputs don't echo back.
        var parts = Index.decompress(data).components(separatedBy: Index.Text.separator).prefix(3).flatMap(Chunker.chunks)
        if source != 0, body == .always || (body == .research && spot.category == .research) {
            let url = layout.file(spot, .source)
            if disk.info(url.path)?.isLocal == true, let text = try? Data(contentsOf: url) {
                parts += Chunker.chunks(SourceFile.parse(String(decoding: text, as: UTF8.self)).markdown)
            } else if body == .research { return nil }
        }
        return Material(spot: spot, title: title, parts: parts)
    }

    public func search(_ query: String, limit: Int) async throws -> [SearchHit] {
        let parsed = Query(query), units = parsed.units
        guard !units.isEmpty, limit > 0 else { return [] }
        let words = parsed.words
        let wantsMeaning = words.count > 1 || (words.first?.count ?? 0) > 3
        async let related: [Vectors.Hit]? = !wantsMeaning ? nil : within(.milliseconds(60)) { [meaning] () -> [Vectors.Hit] in
            guard await meaning.isReady else {
                // Warm the model asynchronously instead of blocking this search.
                Task { _ = await meaning.closest(to: query, within: nil, limit: 1) }
                return []
            }
            return await meaning.closest(to: query, within: nil, limit: 24, standingOut: true)
        }
        let direct = try await index.read { db in
            Index.ranked(try Index.tally(units, db), words: units.count, limit: max(limit, 100))
        }
        var close = await related ?? []
        // Suppress semantic fallback for a single unmatched term (likely a typo or proper noun).
        if direct.isEmpty, words.count < 2 { close = [] }
        var seen: Set<Int64> = []
        let similar = close.map(\.item).filter { seen.insert($0).inserted }.prefix(8)
        let keys = Array(Index.fuse([(direct, 1), (Array(similar), 0.4)]).prefix(limit))

        struct Match: Sendable { var row: ItemRow, linked: Bool, data: Data, hasBody: Bool }
        let found = try await index.read { db in
            let marks = databaseQuestionMarks(count: keys.count)
            let rows = try Index.rows(db, "WHERE key IN (\(marks))", StatementArguments(keys))
            let docs = try Row.fetchAll(db, sql: "SELECT id, key, folder IS NOT NULL, data, s5 FROM item JOIN doc USING(key) WHERE key IN (\(marks))", arguments: StatementArguments(keys))
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            return Dictionary(uniqueKeysWithValues: docs.compactMap { doc in
                byID[doc[0]].map { (doc[1] as Int64, Match(row: $0, linked: doc[2], data: doc[3], hasBody: doc[4] != 0 as Int64)) }
            })
        }
        return try await offPool { [layout, disk] in
            parallelMap(keys.compactMap { found[$0] }) { hit -> SearchHit in
                let row = hit.row
                func excerpt() -> String {
                    let text = Index.decompress(hit.data).replacingOccurrences(of: Index.Text.separator, with: "\n")
                    if let part = Excerpt.make(text, units) { return part }
                    let url = layout.file(Spot(id: row.id, category: row.category, linked: hit.linked), .source)
                    if hit.hasBody, disk.info(url.path)?.isLocal == true, let data = try? Data(contentsOf: url),
                       let part = Excerpt.make(String(decoding: data, as: UTF8.self), units) { return part }
                    return row.snippet
                }
                return SearchHit(row: row, excerpt: excerpt())
            }
        }
    }

    /// Returns `nil` on timeout without cancelling `work`.
    func within<T: Sendable>(_ time: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
        let (stream, done) = AsyncStream.makeStream(of: T?.self, bufferingPolicy: .bufferingOldest(1))
        Task { done.yield(await work()); done.finish() }
        let timer = Task { try? await Task.sleep(for: time, tolerance: .milliseconds(2)); done.yield(nil); done.finish() }
        defer { timer.cancel() }
        return await stream.first { _ in true } ?? nil
    }

    public func passages(for query: String, in categories: Set<MarginaliaCore.Category>, excluding: Set<ItemID>, limit: Int) async throws -> [Passage] {
        guard limit > 0, !categories.isEmpty, !query.isBlank else { return [] }
        let folders = sendableFolders
        let (allowed, terms, direct) = try await index.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT key, id FROM item WHERE category IN (\(databaseQuestionMarks(count: categories.count))) AND \(Index.sendable(folders.count))
                """, arguments: StatementArguments(categories.map(\.rawValue) + folders))
            let allowed = Set(rows.filter { !excluding.contains($0[1]) }.map { $0[0] as Int64 })
            let terms = try Index.salient(query, db, limit: 16)
            let tally = try Index.tally(terms.map(\.unit), db, within: allowed)
            return (allowed, terms, tally.sorted { ($0.value.score, $0.key) > ($1.value.score, $1.key) }.prefix(20).map(\.key))
        }
        guard !allowed.isEmpty else { return [] }
        let close = await meaning.closest(to: query, within: allowed, limit: 40)
        var seen: Set<Int64> = []
        let keys = (direct + close.map(\.item)).filter { seen.insert($0).inserted }.prefix(32)

        struct Candidate: Sendable { var key: Int64, title: String, spot: Spot, text: String, hash: Int64, score: Double }
        let words = terms.map(\.unit.text)
        let candidates = try await offPool { [index, layout, disk] in
            parallelMap(Array(keys)) { key -> [Candidate] in
                guard let material = try? Self.material(key, body: .always, index, layout, disk) else { return [] }
                return material.parts.map { text in
                    let (counts, length) = Terms.counts(words, in: text)
                    // Passage-level BM25.
                    let score = zip(counts, terms).reduce(0.0) { sum, pair in
                        let count = Double(pair.0)
                        return sum + pair.1.weight * count * 2.2 / (count + 1.2 * (0.25 + 0.75 * Double(length) / 150))
                    }
                    return Candidate(key: key, title: material.title, spot: material.spot, text: text, hash: text.stableHash, score: score)
                }
            }.flatMap { $0 }
        }
        let best = candidates.indices.filter { candidates[$0].score > 0 }.sorted { (candidates[$0].score, $1) > (candidates[$1].score, $0) }.prefix(200)
        let places = Dictionary(candidates.indices.map { ("\(candidates[$0].key)/\(candidates[$0].hash)", $0) }) { first, _ in first }
        let similar = close.compactMap { places["\($0.item)/\($0.hash)"] }
        let ranking = Index.fuse([(Array(best), 1), (similar, 0.6)])

        // Cap at 2 passages per item (expanding to 4 if slots remain) for source diversity.
        var chosen: [Int] = [], perItem: [Int64: Int] = [:], texts: Set<Int64> = []
        for most in [2, 4] {
            for i in ranking where chosen.count < limit && perItem[candidates[i].key, default: 0] < most && texts.insert(candidates[i].hash).inserted {
                chosen.append(i)
                perItem[candidates[i].key, default: 0] += 1
            }
        }
        return chosen.map { Passage(itemID: candidates[$0].spot.id, title: candidates[$0].title, category: candidates[$0].spot.category, text: candidates[$0].text) }
    }
}
