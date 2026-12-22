import Foundation
import MarginaliaCore

/// FIFO async mutex with cancellable waiters.
actor Turnstile {
    private var busy = false
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    func enter() async throws {
        try Task.checkCancellation()
        guard busy else { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { waiting.append((id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.giveUp(id) }
        }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().continuation.resume() }
    }

    private func giveUp(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// Enforces arXiv's rate limit (1 connection, 3 s between requests).
actor ArxivGate {
    static let shared = ArxivGate(gap: .seconds(3))

    private let gap: Duration
    private let turnstile = Turnstile()
    private var lastFinished: ContinuousClock.Instant?

    init(gap: Duration) { self.gap = gap }

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await turnstile.enter()
        do {
            if let lastFinished { try await Task.sleep(until: lastFinished + gap, clock: .continuous) }
        } catch {
            await turnstile.leave()
            throw error
        }
        let result: Result<T, any Error>
        do { result = .success(try await work()) } catch { result = .failure(error) }
        lastFinished = .now
        await turnstile.leave()
        return try result.get()
    }
}

struct ArxivEntry: Sendable, Hashable {
    var id = ""
    var version: Int?
    var title = ""
    var abstract = ""
    var authors: [String] = []
    var publishedAt: Date?
    var updatedAt: Date?
    var primaryCategory: String?
    var categories: [String] = []
    var doi: String?
    var comment: String?
    var journalRef: String?

    var metadata: SourceMetadata {
        SourceMetadata(title: title, authors: authors, publishedAt: publishedAt, updatedAt: updatedAt,
                       abstract: abstract.isEmpty ? nil : abstract,
                       arxiv: ArxivInfo(id: id, version: version, primaryCategory: primaryCategory, categories: categories,
                                        doi: doi, comment: comment, journalRef: journalRef))
    }

    var reference: Reference {
        let link = Link.arxiv(id: id, version: nil)
        return Reference(id: link.itemID, title: title, authors: authors,
                         year: publishedAt.map { Calendar(identifier: .gregorian).component(.year, from: $0) }, url: link.url)
    }
}

struct ArxivClient: Sendable {
    let fetcher: Fetcher
    let gate: ArxivGate
    /// Retry backoff delays on transient errors; `nil` stops retrying.
    var patience: [Duration?] = [.seconds(5), .seconds(12), nil]

    func entry(id: String, version: Int?) async throws -> ArxivEntry {
        let entries = try await query([.init(name: "id_list", value: id + (version.map { "v\($0)" } ?? ""))])
        if let entry = entries.first(where: { $0.id.lowercased() == id.lowercased() }) { return entry }
        // Non-existent version returns an empty feed; fall back to the unversioned ID.
        if version != nil { return try await entry(id: id, version: nil) }
        throw AppFailure(.notFound, "arXiv has no paper with the number \(id). Check the link for typos.")
    }

    func entries(ids: [String]) async throws -> [ArxivEntry] {
        var wanted: [String] = []
        for raw in ids {
            // One malformed ID makes arXiv reject the whole request.
            guard case .arxiv(let id, _)? = Link(raw), !wanted.contains(id) else { continue }
            wanted.append(id)
        }
        var found: [String: ArxivEntry] = [:]
        for start in stride(from: 0, to: wanted.count, by: 100) {
            let batch = wanted[start..<min(start + 100, wanted.count)]
            for entry in try await query([.init(name: "id_list", value: batch.joined(separator: ",")),
                                          .init(name: "max_results", value: String(batch.count))]) {
                found[entry.id.lowercased()] = entry
            }
        }
        return wanted.compactMap { found[$0.lowercased()] }
    }

    func search(_ text: String, limit: Int) async throws -> [ArxivEntry] {
        let limit = min(max(limit, 1), 100)
        for query in Self.searchQueries(text) {
            let entries = try await self.query([.init(name: "search_query", value: query), .init(name: "sortBy", value: "relevance"),
                                                .init(name: "max_results", value: String(limit))])
            if !entries.isEmpty { return entries }
        }
        return []
    }

    /// Returns an AND query first, then an OR fallback matching arXiv's default behavior.
    static func searchQueries(_ text: String) -> [String] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains(/\b(ti|au|abs|cat|all|co|jr|rn|id):/) { return [text] }
        var terms: [String] = []
        for match in text.matches(of: /"([^"]+)"|([\p{L}\p{N}][\p{L}\p{N}.+\-]*)/) {
            if let phrase = match.1 { terms.append("all:\"\(phrase)\"") } else if let word = match.2, !stopWords.contains(word.lowercased()) {
                // Quote hyphenated words; bare hyphens act as NOT operators in arXiv search.
                terms.append(word.contains("-") ? "all:\"\(word.replacing("-", with: " "))\"" : "all:\(word)")
            }
        }
        guard !terms.isEmpty else { return [] }
        return terms.count == 1 ? terms : [terms.joined(separator: " AND "), terms.joined(separator: " OR ")]
    }

    private static let stopWords: Set<String> = ["a", "an", "the", "of", "for", "in", "on", "to", "and", "or", "not", "with", "from", "by",
                                                 "via", "using", "is", "are", "as", "at", "how", "what", "do", "does", "can", "we"]

    private func query(_ items: [URLQueryItem]) async throws -> [ArxivEntry] {
        var parts = URLComponents(string: "https://export.arxiv.org/api/query")!
        parts.queryItems = items
        let url = parts.url!
        let data = try await gate.run { [patience] in
            // arXiv transiently rate-limits bursts; retry with backoff.
            for pause in patience {
                do { return try await fetcher.data(url, accept: "application/atom+xml").0 } catch let failure as AppFailure where failure.kind == .temporary {
                    guard let pause, (failure.retryAfter ?? 0) <= 20 else {
                        throw AppFailure(.temporary, "arXiv is busy right now.", retryAfter: failure.retryAfter)
                    }
                    try await Task.sleep(for: max(pause, .seconds(failure.retryAfter ?? 0)))
                }
            }
            throw AppFailure(.temporary, "arXiv is busy right now.")
        }
        guard let entries = AtomParser.entries(in: data) else {
            throw AppFailure(.temporary, "arXiv sent an answer that couldn’t be read.")
        }
        return entries
    }
}

final class AtomParser: NSObject, XMLParserDelegate {
    private var entries: [ArxivEntry] = []
    private var entry: ArxivEntry?
    private var text = ""

    static func entries(in data: Data) -> [ArxivEntry]? {
        let reader = AtomParser()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        return parser.parse() ? reader.entries : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        text = ""
        switch name {
        case "entry": entry = ArxivEntry()
        case "category": if let term = attributes["term"] { entry?.categories.append(term) }
        case "arxiv:primary_category": entry?.primaryCategory = attributes["term"]
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard entry != nil else { return }
        let value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        switch name {
        case "id":
            if let match = value.firstMatch(of: /arxiv\.org\/abs\/(.+?)(?:v(\d+))?$/) {
                entry?.id = String(match.1)
                entry?.version = match.2.flatMap { Int($0) }
            }
        case "title": entry?.title = TeXText.plain(value)
        case "summary": entry?.abstract = TeXText.plain(value)
        case "name": if !value.isEmpty { entry?.authors.append(TeXText.plain(value)) }
        case "published": entry?.publishedAt = try? Date(value, strategy: .iso8601)
        case "updated": entry?.updatedAt = try? Date(value, strategy: .iso8601)
        case "arxiv:doi": entry?.doi = value
        case "arxiv:comment": entry?.comment = value
        case "arxiv:journal_ref": entry?.journalRef = value
        case "entry":
            // arXiv error responses arrive as an <entry> without a paper ID.
            if let entry, !entry.id.isEmpty, !entry.title.isEmpty { entries.append(entry) }
            entry = nil
        default: break
        }
    }
}
