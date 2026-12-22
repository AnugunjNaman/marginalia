import Foundation
import GRDB
import MarginaliaCore
import Synchronization

struct Record: Sendable {
    var spot: Spot
    var detail: ItemDetail
    /// Stamps stored in the index; dataless iCloud files retain their previous stamp until downloaded.
    var stamps: [Int64]
    var stampsOnDisk: [Int64]
    /// `nil` leaves existing FTS body untouched.
    var body: String?
    var isReadOnly = false
}

struct Known: Sendable {
    var key: Int64
    var spot: Spot
    var title: String
    var stamps: [Int64]
}

/// Disposable local SQLite cache rebuilt from files on corruption or version mismatch.
final class Index: Sendable {
    static let version = 2
    let file: URL
    private let pool: Mutex<DatabasePool>
    private let onReset = Mutex<(@Sendable () -> Void)?>(nil)

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appending(path: "Library.sqlite", directoryHint: .notDirectory)
        do {
            pool = Mutex(try Self.open(file))
        } catch {
            Self.erase(file)
            pool = Mutex(try Self.open(file))
        }
        var file = file, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? file.setResourceValues(values)
    }

    private struct WrongVersion: Error {}

    private static func open(_ file: URL) throws -> DatabasePool {
        var configuration = Configuration()
        configuration.label = "marginalia.index"
        configuration.maximumReaderCount = 4
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { try $0.execute(sql: "PRAGMA cache_size = -4000; PRAGMA journal_size_limit = 4194304") }
        let pool = try DatabasePool(path: file.path, configuration: configuration)
        let found = try pool.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
        if found == version { return pool }
        guard found == 0, try pool.read({ try !$0.tableExists("item") }) else { try? pool.close(); throw WrongVersion() }
        try pool.write { try $0.execute(sql: schema) }
        return pool
    }

    private static func erase(_ file: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
    }

    private static let schema = """
        CREATE TABLE item(
          key INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, category TEXT NOT NULL, folder TEXT, title TEXT NOT NULL, byline TEXT NOT NULL,
          snippet TEXT NOT NULL, date REAL, added REAL NOT NULL, tags TEXT NOT NULL, projects TEXT NOT NULL, level TEXT,
          state TEXT, stage TEXT, note TEXT, open INTEGER NOT NULL,
          s0 INTEGER NOT NULL, s1 INTEGER NOT NULL, s2 INTEGER NOT NULL, s3 INTEGER NOT NULL, s4 INTEGER NOT NULL, s5 INTEGER NOT NULL,
          gist TEXT, terms TEXT, year INTEGER,
          words INTEGER NOT NULL, meaning INTEGER NOT NULL, embedded INTEGER);
        CREATE INDEX item_added ON item(category, added);
        CREATE TABLE label(kind INTEGER, name TEXT COLLATE NOCASE, item INTEGER, PRIMARY KEY(kind, name, item)) WITHOUT ROWID;
        CREATE INDEX label_item ON label(item);
        CREATE TABLE doc(key INTEGER PRIMARY KEY, data BLOB NOT NULL);
        CREATE VIRTUAL TABLE facts USING fts5(title, people, summary, notes, tags, transcript,
          content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2');
        CREATE VIRTUAL TABLE body USING fts5(text, content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2');
        CREATE VIRTUAL TABLE facts_terms USING fts5vocab(facts, row);
        CREATE VIRTUAL TABLE body_terms USING fts5vocab(body, row);
        CREATE TABLE vector(item INTEGER, part INTEGER, hash INTEGER NOT NULL, data BLOB NOT NULL, PRIMARY KEY(item, part)) WITHOUT ROWID;
        CREATE TABLE opened(id TEXT, name TEXT, at REAL NOT NULL, PRIMARY KEY(id, name)) WITHOUT ROWID;
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT) WITHOUT ROWID;
        PRAGMA user_version = \(version);
        """

    // MARK: - Access

    private var current: DatabasePool { pool.withLock { $0 } }

    func read<T: Sendable>(_ work: @Sendable @escaping (Database) throws -> T) async throws -> T {
        let pool = current
        do { return try await pool.read(work) } catch { try recover(pool, error); return try await current.read(work) }
    }
    /// Synchronous accessors for callers already off the cooperative thread pool.
    func readNow<T>(_ work: (Database) throws -> T) throws -> T {
        let pool = current
        do { return try pool.read(work) } catch { try recover(pool, error); return try current.read(work) }
    }
    func writeNow<T>(_ work: (Database) throws -> T) throws -> T {
        let pool = current
        do { return try pool.write(work) } catch { try recover(pool, error); return try current.write(work) }
    }
    func write(_ work: @Sendable @escaping (Database) throws -> Void) async throws {
        let pool = current
        do { try await pool.write(work) } catch { try recover(pool, error); try await current.write(work) }
    }

    /// Deletes and recreates the database on SQLITE_CORRUPT or SQLITE_NOTADB.
    private func recover(_ broken: DatabasePool, _ error: Error) throws {
        guard let code = (error as? DatabaseError)?.resultCode, code == .SQLITE_CORRUPT || code == .SQLITE_NOTADB else { throw error }
        let isMine = try pool.withLock { pool in
            guard pool === broken else { return false }
            // Readers that are still busy keep the old, unlinked file until they finish.
            try? broken.close()
            Self.erase(file)
            pool = try Self.open(file)
            return true
        }
        if isMine { onReset.withLock { $0 }?() }
    }

    func whenReset(_ action: @escaping @Sendable () -> Void) { onReset.withLock { $0 = action } }

    func releaseMemory() { current.releaseMemoryEventually() }
    func close() { try? current.close() }

    /// Optimizes FTS5 segments and truncates the WAL.
    func compact() throws {
        try writeNow { try $0.execute(sql: "INSERT INTO facts(facts) VALUES('optimize'); INSERT INTO body(body) VALUES('optimize')") }
        _ = try? current.writeWithoutTransaction { try $0.checkpoint(.truncate) }
    }

    // MARK: - Writing

    /// Upserts records whose `isFresh` check passes inside the write transaction.
    func save(_ records: [Record], isFresh: (Record) -> Bool = { _ in true }) throws -> [ItemID] {
        try writeNow { db in
            try records.filter(isFresh).map { try save($0, db); return $0.spot.id }
        }
    }

    private func save(_ record: Record, _ db: Database) throws {
        let detail = record.detail, item = detail.item, text = Text(detail)
        let (state, stage, note) = Self.encode(item.activity)
        let stamps = record.stamps
        let words = text.columns.joined(separator: "\u{1F}").stableHash
        // Only `.research` items embed `source.md`; other categories embed summary/notes only.
        let meaning = (text.packed + (item.category == .research ? String(stamps[ItemFile.source.position]) : "")).stableHash
        let before = try Row.fetchOne(db, sql: "SELECT key, words, s5 FROM item WHERE id = ?", arguments: [item.id])
        let key = try Int64.fetchOne(db, sql: """
            INSERT INTO item(id, category, folder, title, byline, snippet, date, added, tags, projects, level, state, stage, note, open,
              s0, s1, s2, s3, s4, s5, words, meaning, gist, terms, year)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET category=excluded.category, folder=excluded.folder, title=excluded.title, byline=excluded.byline,
              snippet=excluded.snippet, date=excluded.date, added=excluded.added, tags=excluded.tags, projects=excluded.projects,
              level=excluded.level, state=excluded.state, stage=excluded.stage, note=excluded.note, open=excluded.open,
              s0=excluded.s0, s1=excluded.s1, s2=excluded.s2, s3=excluded.s3, s4=excluded.s4, s5=excluded.s5,
              words=excluded.words, meaning=excluded.meaning, gist=excluded.gist, terms=excluded.terms, year=excluded.year
            RETURNING key
            """, arguments: [
                item.id, item.category.rawValue, record.spot.linked ? item.linkedFolderID ?? "" : nil, detail.title, item.byline, text.snippet,
                item.date?.timeIntervalSince1970, item.addedAt.timeIntervalSince1970, Self.pack(detail.tags), Self.pack(detail.user.projects),
                detail.ai.relevance?.level.rawValue, state, stage, note, item.isOpen && !record.isReadOnly,
                stamps[0], stamps[1], stamps[2], stamps[3], stamps[4], stamps[5], words, meaning,
                Self.gist(detail), Self.pack(Array((detail.ai.summary?.keyTerms ?? []).filter { !$0.isBlank }.prefix(5))), item.date.map(Self.year),
            ])!

        if before?["words"] != words {
            if before != nil { try db.execute(sql: "DELETE FROM facts WHERE rowid = ?", arguments: [key]) }
            try db.execute(sql: "INSERT INTO facts(rowid, title, people, summary, notes, tags, transcript) VALUES(?,?,?,?,?,?,?)",
                           arguments: StatementArguments([key] + text.columns as [any DatabaseValueConvertible]))
            try db.execute(sql: "INSERT OR REPLACE INTO doc(key, data) VALUES(?, ?)", arguments: [key, Self.compress(text.packed)])
        }
        if let body = record.body {
            if let old: Int64 = before?["s5"], old != 0 { try db.execute(sql: "DELETE FROM body WHERE rowid = ?", arguments: [key]) }
            if !body.isEmpty { try db.execute(sql: "INSERT INTO body(rowid, text) VALUES(?, ?)", arguments: [key, body]) }
        }
        if before != nil { try db.execute(sql: "DELETE FROM label WHERE item = ?", arguments: [key]) }
        let label = try db.cachedStatement(sql: "INSERT OR IGNORE INTO label(kind, name, item) VALUES(?,?,?)")
        for (kind, names) in [(Label.tag, detail.tags), (.project, detail.user.projects), (.term, detail.ai.summary?.keyTerms ?? [])] {
            for name in names where !name.isBlank { try label.execute(arguments: [kind.rawValue, name, key]) }
        }
    }

    enum Label: Int { case tag, project, term }

    func remove(_ ids: [ItemID]) throws {
        guard !ids.isEmpty else { return }
        try writeNow { db in
            for id in ids {
                guard let key = try Int64.fetchOne(db, sql: "SELECT key FROM item WHERE id = ?", arguments: [id]) else { continue }
                for sql in ["DELETE FROM facts WHERE rowid = ?", "DELETE FROM body WHERE rowid = ?", "DELETE FROM doc WHERE key = ?",
                            "DELETE FROM label WHERE item = ?",
                            "DELETE FROM opened WHERE id = (SELECT id FROM item WHERE key = ?)", "DELETE FROM vector WHERE item = ?", "DELETE FROM item WHERE key = ?"] {
                    try db.execute(sql: sql, arguments: [key])
                }
            }
        }
    }

    // MARK: - Listing

    func known(_ ids: Set<ItemID>? = nil) throws -> [ItemID: Known] {
        try readNow { db in
            let sql = "SELECT key, id, category, folder IS NOT NULL, title, s0, s1, s2, s3, s4, s5 FROM item"
            let rows = if let ids { try Row.fetchAll(db, sql: sql + " WHERE id IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments(Array(ids))) }
                       else { try Row.fetchAll(db, sql: sql) }
            return Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                guard let category = Category(rawValue: row[2]) else { return nil }
                return (row[1], Known(key: row[0], spot: Spot(id: row[1], category: category, linked: row[3]), title: row[4], stamps: (5..<11).map { row[$0] }))
            })
        }
    }

    func rows(_ filter: LibraryFilter) async throws -> [ItemRow] {
        try await read { db in
            let label = "key IN (SELECT item FROM label WHERE kind = ? AND name = ?)"
            let (condition, arguments): (String, StatementArguments) = switch filter {
            case .all: ("1", [])
            case .category(let category): ("category = ?", [category.rawValue])
            case .project(let name): (label, [Label.project.rawValue, name])
            case .tag(let name): (label, [Label.tag.rawValue, name])
            }
            return try Self.rows(db, "WHERE \(condition) ORDER BY added DESC, key DESC", arguments)
        }
    }

    static func rows(_ db: Database, _ suffix: String, _ arguments: StatementArguments) throws -> [ItemRow] {
        var result: [ItemRow] = []
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT id, category, title, byline, snippet, date, added, tags, projects, level, state, stage, note, folder FROM item \(suffix)
            """, arguments: arguments)
        while let row = try cursor.next() {
            guard let category = Category(rawValue: row[1]) else { continue }
            result.append(ItemRow(
                id: row[0], category: category, title: row[2], byline: row[3], snippet: row[4],
                date: (row[5] as Double?).map(Date.init(timeIntervalSince1970:)), addedAt: Date(timeIntervalSince1970: row[6]),
                tags: unpack(row[7]), projects: unpack(row[8]), relevance: (row[9] as String?).flatMap(Relevance.Level.init),
                activity: decode(row[10], row[11], row[12]), linkedFolderID: row[13]))
        }
        return result
    }

    func sidebar() async throws -> SidebarInfo {
        try await read { db in
            var info = SidebarInfo()
            for row in try Row.fetchAll(db, sql: "SELECT category, count(*) FROM item GROUP BY category") {
                if let category = Category(rawValue: row[0]) { info.counts[category] = row[1] }
            }
            let labels = { (kind: Label) in
                try Row.fetchAll(db, sql: "SELECT name, count(*) AS n FROM label WHERE kind = ? GROUP BY name ORDER BY n DESC, name", arguments: [kind.rawValue])
                    .map { (name: $0[0] as String, count: $0[1] as Int) }
            }
            info.projects = try labels(.project)
            info.tags = try labels(.tag)
            return info
        }
    }

    /// Top terms/projects for sendable items, weighting projects and research/ideas 3x.
    func keyTerms(_ limit: Int, folders: [String]) async throws -> [String] {
        try await read { db in
            try String.fetchAll(db, sql: """
                SELECT label.name FROM label JOIN item ON item.key = label.item
                WHERE kind IN (\(Label.project.rawValue), \(Label.term.rawValue)) AND \(Self.sendable(folders.count))
                GROUP BY label.name
                ORDER BY sum(CASE WHEN kind = \(Label.project.rawValue) OR category IN ('research', 'ideas') THEN 3 ELSE 1 END) DESC, max(added) DESC, label.name
                LIMIT ?
                """, arguments: StatementArguments(folders) + [limit])
        }
    }

    /// Excludes unconfigured linked folders so missing settings never leak private text.
    static func sendable(_ folders: Int) -> String { "(folder IS NULL OR folder IN (\(databaseQuestionMarks(count: folders))))" }

    func open() async throws -> [Spot] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT id, category, folder IS NOT NULL FROM item WHERE open ORDER BY added DESC")
                .compactMap { row in Category(rawValue: row[1]).map { Spot(id: row[0], category: $0, linked: row[2]) } }
        }
    }

    func markOpened(_ id: ItemID, _ name: String) async throws {
        try await write { try $0.execute(sql: "INSERT OR REPLACE INTO opened VALUES(?,?,?)", arguments: [id, name, Date.now.timeIntervalSince1970]) }
    }
    func opened() async throws -> [String: Date] {
        try await read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, name, at FROM opened").map { ("\($0[0] as String)/\($0[1] as String)", Date(timeIntervalSince1970: $0[2])) })
        }
    }

    // MARK: - Encoding

    /// UTC calendar so publication years don't shift by local timezone.
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()
    private static func year(_ date: Date) -> Int { utc.component(.year, from: date) }

    private static func pack(_ names: [String]) -> String { names.joined(separator: "\u{1F}") }
    static func unpack(_ text: String) -> [String] { text.utf8.split(separator: 0x1F).map { String(Substring($0)) } }

    private static func encode(_ activity: ItemRow.Activity) -> (String?, String?, String?) {
        switch activity {
        case .idle: (nil, nil, nil)
        case .working(let stage): ("working", stage.rawValue, nil)
        case .waiting(let failure): ("waiting", nil, failure.rawValue)
        case .failed(let stage, let message): ("failed", stage.rawValue, message)
        }
    }
    private static func decode(_ state: String?, _ stage: String?, _ note: String?) -> ItemRow.Activity {
        let step = stage.flatMap(Stage.init) ?? .metadata
        return switch state {
        case "working": .working(step)
        case "waiting": .waiting(note.flatMap(FailureKind.init) ?? .other)
        case "failed": .failed(step, message: note ?? "")
        default: .idle
        }
    }

    static func compress(_ text: String) -> Data {
        let data = Data(text.utf8)
        return (try? (data as NSData).compressed(using: .lzfse) as Data) ?? data
    }
    static func decompress(_ data: Data) -> String {
        String(decoding: (try? (data as NSData).decompressed(using: .lzfse) as Data) ?? data, as: UTF8.self)
    }

    struct Text {
        var columns: [String]
        /// Sections separated by `\u{1E}`: written text, notes, transcript, relevance.
        var packed: String
        static let separator = "\u{1E}"
        var snippet: String

        init(_ detail: ItemDetail) {
            let item = detail.item, summary = detail.ai.summary, draft = detail.idea?.drafts.last
            let points = draft.map { d in (d.problem + d.approach + d.experiments + d.openQuestions).map(\.text) + d.priorWork.flatMap { [$0.relation, $0.difference] } } ?? []
            let ai = [summary?.tldr, summary?.coreIdea].compactMap { $0 } + (summary?.contributions ?? []) + (summary?.results.map(\.claim) ?? [])
                + (summary?.limitations ?? [])
            let relevance = detail.ai.relevance.map { [$0.headline] + $0.uses.map(\.text) } ?? []
            let posts = item.tweet?.posts.flatMap { [$0.text, $0.quoted?.text ?? ""] } ?? []
            let written = (ai + [draft?.pitch ?? ""] + points + [item.abstract ?? ""] + posts).filter { !$0.isBlank }
            let spoken = detail.idea?.entries.map(\.text).filter { !$0.isBlank } ?? []
            let people = item.authors + [item.siteName, item.tweet?.authorName, item.tweet?.handle, item.arxiv?.id, item.url?.host()].compactMap { $0 }
            let title = detail.title == item.title ? item.title : detail.title + " " + item.title
            columns = [title, people.joined(separator: " "), (written + relevance).joined(separator: "\n\n"), detail.notes,
                       (detail.tags + detail.user.projects + (summary?.keyTerms ?? [])).joined(separator: " "), spoken.joined(separator: "\n\n")]
            packed = [written.joined(separator: "\n\n"), detail.notes, columns[5], relevance.joined(separator: "\n\n")].joined(separator: Self.separator)
            let first = [draft?.pitch, summary?.tldr, item.abstract, posts.first, spoken.first, detail.notes].compactMap { $0?.nonBlank }.first ?? ""
            snippet = Self.shorten(first)
        }

        private static func shorten(_ text: String) -> String {
            let line = text.prefix(600).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard line.count > 280 else { return line }
            let cut = line.prefix(280)
            return cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)] + "…"
        }
    }
}
