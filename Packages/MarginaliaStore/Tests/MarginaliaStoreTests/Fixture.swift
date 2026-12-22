import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaStore

typealias Category = MarginaliaCore.Category

/// Deterministic test embedder mapping synonym groups to identical random vectors.
final class FakeEmbedder: Embedder {
    let id = "fake/1", dimension = 512, noise: Float = 0.2
    static let synonyms = ["cheap": "low-cost", "inexpensive": "low-cost", "photo": "image", "picture": "image", "pictures": "image", "images": "image", "canine": "dog", "dogs": "dog"]
    func embed(_ text: String) throws -> [Float]? {
        var v = [Float](repeating: 0, count: dimension)
        for word in Terms.words(text) where !Terms.common.contains(word) {
            var state = UInt64(bitPattern: (Self.synonyms[word] ?? word).stableHash)
            for i in 0..<dimension { state = state &* 6364136223846793005 &+ 1442695040888963407; v[i] += Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max) }
        }
        return Vectors.unit(v)
    }
}

struct Fixture {
    let base: URL
    var folder: URL { base.appending(path: "Research", directoryHint: .isDirectory) }

    init() throws {
        let parent = ProcessInfo.processInfo.environment["MARGINALIA_TEST_DIR"].map { URL(filePath: $0) } ?? FileManager.default.temporaryDirectory
        base = parent.appending(path: "store-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try LibraryFolder.create(at: folder)
    }

    func store(_ device: String = "mac", _ adjust: (inout LibraryStore.Options) -> Void = { _ in }) throws -> LibraryStore {
        var options = LibraryStore.Options()
        options.embedder = { FakeEmbedder() }
        options.hasPower = { true }
        options.watches = false
        options.usesSystemTrash = false
        adjust(&options)
        return try LibraryStore(folder: folder, indexDirectory: base.appending(path: "index-" + device), deviceID: device, options: options)
    }
    func path(_ category: Category, _ id: String, _ file: String = "") -> URL {
        let folder = folder.appending(path: category.folderName).appending(path: id)
        return file.isEmpty ? folder : folder.appending(path: file)
    }
    func write(_ text: String, _ category: Category, _ id: String, _ file: String) throws {
        try FileManager.default.createDirectory(at: path(category, id), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path(category, id, file))
    }
    func read(_ category: Category, _ id: String, _ file: String) -> String? {
        (try? Data(contentsOf: path(category, id, file))).map { String(decoding: $0, as: UTF8.self) }
    }
    func clean() {
        if ProcessInfo.processInfo.environment["MARGINALIA_KEEP"] == nil { try? FileManager.default.removeItem(at: base) }
    }
}

func withFixture(_ body: (Fixture) async throws -> Void) async throws {
    let fixture = try Fixture()
    defer { fixture.clean() }
    try await body(fixture)
}

extension Item {
    static func paper(_ n: String = "1706.03762", title: String = "Attention Is All You Need", category: Category = .arxiv) -> Item {
        Item(id: category == .arxiv ? "arxiv-\(n)" : "\(category.rawValue)-\(n)", category: category, url: URL(string: "https://arxiv.org/abs/\(n)"), title: title,
             authors: ["Ashish Vaswani", "Noam Shazeer", "Niki Parmar"], publishedAt: Date(timeIntervalSince1970: 1_497_225_600),
             addedAt: Date(timeIntervalSince1970: 1_700_000_000), updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
             abstract: "The dominant sequence transduction models are based on recurrent networks.")
    }
}
extension Summary {
    static let transformer = Summary(tldr: "A network built only from attention beats recurrent models at translation.", coreIdea: "Drop recurrence.",
        contributions: ["Multi-head attention"], results: [ResultClaim(claim: "28.4 BLEU on English to German", quote: "achieves 28.4 BLEU", verified: true, section: "Results")],
        limitations: ["Quadratic cost"], tags: ["attention", "translation"], keyTerms: ["multi-head attention", "BLEU"])
}

func eventually(_ seconds: Double = 90, _ condition: () async throws -> Bool) async throws -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < end { if try await condition() { return true }; try await Task.sleep(for: .milliseconds(50)) }
    return try await condition()
}
