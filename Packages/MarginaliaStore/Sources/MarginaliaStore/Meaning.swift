import Accelerate
import Foundation
import GRDB
import MarginaliaCore
import NaturalLanguage

/// Produces unit-length text embeddings. Confined to the `Meaning` actor.
protocol Embedder: AnyObject {
    /// Bumped when stored vectors are no longer compatible.
    var id: String { get }
    var dimension: Int { get }
    /// Cosine similarity floor below which matches are treated as noise.
    var noise: Float { get }
    func embed(_ text: String) throws -> [Float]?
}

/// On-device `NLContextualEmbedding` using mean-centered token vectors with stopwords removed.
final class ContextualEmbedder: Embedder {
    let id: String, dimension: Int
    /// Empirical threshold tuned on summary queries to suppress false positives.
    let noise: Float = 0.4
    private let model: NLContextualEmbedding
    private var shared: [Float] = []

    /// Returns `nil` and triggers asset download if the model isn't available yet.
    init?() {
        guard let model = NLContextualEmbedding(language: .english) else { return nil }
        guard model.hasAvailableAssets else { model.requestAssets { _, _ in }; return nil }
        guard (try? model.load()) != nil else { return nil }
        self.model = model
        id = "\(model.modelIdentifier)/\(model.revision)/1"
        dimension = model.dimension
        let everyday = [
            "The study looks at how people make decisions when they have little time.", "We present a method that improves accuracy on several public benchmarks.",
            "This post explains how the system works and why we built it this way.", "I think there is an interesting question here about how these models learn.",
            "The data was collected over two years from many different sources.", "In this section we describe the experiments and discuss what they mean.",
            "Our goal is to understand the structure of the problem before proposing a solution.", "The weather in the city was cold, and the streets were almost empty.",
            "She wrote a short note about the meeting and sent it to the whole team.", "Let x be a vector and let f be a smooth function with bounded gradient.",
        ]
        let vectors = everyday.flatMap { (try? tokens($0, all: true)) ?? [] }
        guard !vectors.isEmpty else { return nil }
        shared = vDSP.divide(vectors.reduce([Float](repeating: 0, count: dimension), vDSP.add), Float(vectors.count))
    }

    deinit { model.unload() }

    func embed(_ text: String) throws -> [Float]? {
        var words = try tokens(text, all: false)
        if words.isEmpty { words = try tokens(text, all: true) }
        guard !words.isEmpty else { return nil }
        return Vectors.unit(words.reduce([Float](repeating: 0, count: dimension)) { vDSP.add($0, Vectors.unit(vDSP.subtract($1, shared)) ?? shared) })
    }

    private func tokens(_ text: String, all: Bool) throws -> [[Float]] {
        let result = try model.embeddingResult(for: text, language: .english)
        var vectors: [[Float]] = []
        result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { vector, range in
            let word = text[range]
            if all ? !word.isEmpty : word.first?.isLetter == true && !Terms.common.contains(word.lowercased()) && word.count > 1 { vectors.append(vector.map(Float.init)) }
            return true
        }
        return vectors
    }
}

/// Contiguous int8-quantized vector store scored via vDSP.
struct Vectors: Sendable {
    struct Hit: Sendable { var item: Int64, hash: Int64, score: Float }
    let dimension: Int
    private(set) var items: [Int64] = [], hashes: [Int64] = []
    private var bytes: [Int8] = [], lengths: [Float] = []

    init(dimension: Int) { self.dimension = dimension }

    static func unit(_ v: [Float]) -> [Float]? {
        let length = sqrt(vDSP.sumOfSquares(v))
        return length > 1e-6 && length.isFinite ? vDSP.divide(v, length) : nil
    }

    /// Quantizes direction to signed 8-bit integers (scale omitted since cosine similarity normalizes length).
    static func pack(_ v: [Float]) -> Data {
        let largest = max(vDSP.maximumMagnitude(v), 1e-9)
        return Data(v.map { UInt8(bitPattern: Int8(($0 / largest * 127).rounded())) })
    }

    mutating func append(item: Int64, hash: Int64, data: Data) {
        guard data.count == dimension else { return }
        let new = data.map { Int8(bitPattern: $0) }
        items.append(item); hashes.append(hash)
        bytes += new
        lengths.append(max(sqrt(new.reduce(into: Float(0)) { $0 += Float($1) * Float($1) }), 1e-6))
    }

    func scores(_ query: [Float]) -> [Float] {
        var result = [Float](repeating: 0, count: items.count)
        guard query.count == dimension, !items.isEmpty else { return result }
        let block = 256
        var floats = [Float](repeating: 0, count: block * dimension)
        bytes.withUnsafeBufferPointer { bytes in
            for start in stride(from: 0, to: items.count, by: block) {
                let rows = min(block, items.count - start)
                vDSP_vflt8(bytes.baseAddress! + start * dimension, 1, &floats, 1, vDSP_Length(rows * dimension))
                result.withUnsafeMutableBufferPointer { vDSP_mmul(floats, 1, query, 1, $0.baseAddress! + start, 1, vDSP_Length(rows), 1, vDSP_Length(dimension)) }
            }
        }
        return vDSP.divide(result, lengths)
    }
}

/// Background semantic indexing and similarity search.
actor Meaning {
    private let queue = DispatchSerialQueue(label: "marginalia.meaning", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let index: Index
    private let makeEmbedder: @Sendable () -> (any Embedder)?
    /// Returns embeddable passages for an item key, or `nil` if files are not local.
    private let texts: @Sendable (Int64) -> [String]?
    private var embedder: (any Embedder)?
    private var vectors: Vectors?
    private var work: Task<Void, Never>?
    private var rest: Task<Void, Never>?
    private var skipped: Set<Int64> = []
    private var isStale = false
    private var retryAt: ContinuousClock.Instant?
    nonisolated let hasPower: @Sendable () -> Bool

    init(index: Index, embedder: @escaping @Sendable () -> (any Embedder)?, hasPower: @escaping @Sendable () -> Bool, texts: @escaping @Sendable (Int64) -> [String]?) {
        self.index = index; makeEmbedder = embedder; self.hasPower = hasPower; self.texts = texts
    }

    static let systemHasPower: @Sendable () -> Bool = {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// Returns nearest passages; `standingOut` applies a z-score and noise floor for user-facing search.
    func closest(to text: String, within: Set<Int64>?, limit: Int, standingOut: Bool = false) -> [Vectors.Hit] {
        guard !text.isBlank, let vectors = loadVectors(), !vectors.items.isEmpty, let model = loadModel(), let query = try? model.embed(text) else { return [] }
        let scores = vectors.scores(query)
        // Require both statistical separation and a minimum absolute margin above the mean.
        let mean = vDSP.mean(scores), deviation = sqrt(max(vDSP.meanSquare(scores) - mean * mean, 0))
        let least = standingOut ? max(mean + max(2.25 * deviation, 0.05), model.noise) : mean - 1e-4
        var hits: [Vectors.Hit] = []
        for (i, score) in scores.enumerated() where score >= least && within?.contains(vectors.items[i]) != false {
            hits.append(Vectors.Hit(item: vectors.items[i], hash: vectors.hashes[i], score: score))
        }
        hits.sort { ($0.score, $0.item, $0.hash) > ($1.score, $1.item, $1.hash) }
        return Array(hits.prefix(limit))
    }

    var isReady: Bool { embedder != nil }

    private func loadModel() -> (any Embedder)? {
        restLater()
        // Back off 10 minutes if model assets aren't ready.
        guard embedder == nil, retryAt.map({ $0 < .now }) ?? true else { return embedder }
        embedder = makeEmbedder()
        retryAt = embedder == nil ? .now + .seconds(600) : nil
        return embedder
    }

    private func loadVectors() -> Vectors? {
        if let vectors { return vectors }
        vectors = try? index.readNow { db in
            guard let dimension = try Int.fetchOne(db, sql: "SELECT length(data) FROM vector LIMIT 1") else { return nil }
            var loaded = Vectors(dimension: dimension)
            let rows = try Row.fetchCursor(db, sql: "SELECT item, hash, data FROM vector")
            while let row = try rows.next() { loaded.append(item: row[0], hash: row[1], data: row[2]) }
            return loaded
        }
        return vectors
    }

    /// Unloads model and vectors after 60s of inactivity.
    private func restLater() {
        rest?.cancel()
        rest = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60), tolerance: .seconds(15))
            if !Task.isCancelled { await self?.release() }
        }
    }
    private func release() {
        if work == nil { embedder = nil; vectors = nil }
    }
    func releaseEverything() { stop(); embedder = nil; vectors = nil }

    func update() {
        isStale = work != nil
        guard work == nil, hasPower() else { return }
        skipped = []
        work = Task(priority: .background) { [weak self] in
            try? await Task.sleep(for: .seconds(1), tolerance: .seconds(1))
            while !Task.isCancelled, await self?.embedNext() == true {}
            await self?.finish()
        }
    }
    func stop() { work?.cancel(); work = nil }
    private func finish() {
        guard !Task.isCancelled else { return }
        work = nil
        if isStale { update() }
    }
    /// Test helper: embeds all pending items synchronously.
    func settle() async { while await embedNext() {} }

    private func embedNext() async -> Bool {
        guard hasPower(), !Task.isCancelled else { return false }
        let skipped = Array(skipped)
        let next = try? index.readNow { db -> (key: Int64, meaning: Int64)? in
            let left = "meaning IS NOT embedded AND key NOT IN (\(databaseQuestionMarks(count: skipped.count)))"
            return try Row.fetchOne(db, sql: "SELECT key, meaning FROM item WHERE \(left) ORDER BY added DESC LIMIT 1", arguments: StatementArguments(skipped))
                .map { ($0[0], $0[1]) }
        }
        guard let (key, meaning) = next, let model = loadModel() else { return false }
        guard let texts = texts(key) else { self.skipped.insert(key); return true }
        do {
            if try index.readNow({ try String.fetchOne($0, sql: "SELECT value FROM meta WHERE key = 'embedder'") }) != model.id {
                try index.writeNow { db in
                    try db.execute(sql: "DELETE FROM vector; UPDATE item SET embedded = NULL")
                    try db.execute(sql: "INSERT OR REPLACE INTO meta VALUES('embedder', ?)", arguments: [model.id])
                }
            }
            let old: [Int64: Data] = try index.readNow { db in
                Dictionary(try Row.fetchAll(db, sql: "SELECT hash, data FROM vector WHERE item = ?", arguments: [key]).map { ($0[0], $0[1]) }) { first, _ in first }
            }
            var made: [(Int64, Data)] = []
            for text in texts {
                guard hasPower(), !Task.isCancelled else { return false }
                let hash = text.stableHash
                let data = try old[hash] ?? autoreleasepool { try model.embed(text).map(Vectors.pack) }
                if let data { made.append((hash, data)) }
                await Task.yield()
            }
            try index.writeNow { db in
                try db.execute(sql: "DELETE FROM vector WHERE item = ?", arguments: [key])
                for (part, vector) in made.enumerated() {
                    try db.execute(sql: "INSERT INTO vector(item, part, hash, data) SELECT key, ?, ?, ? FROM item WHERE key = ?", arguments: [part, vector.0, vector.1, key])
                }
                try db.execute(sql: "UPDATE item SET embedded = ? WHERE key = ?", arguments: [meaning, key])
            }
            vectors = nil
        } catch { self.skipped.insert(key) }
        return true
    }
}
