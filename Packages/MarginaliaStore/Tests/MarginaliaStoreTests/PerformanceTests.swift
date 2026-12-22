import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaStore

/// Run with `swift test -c release -Xswiftc -enable-testing --filter Performance`. Debug builds use a small library and check nothing.
@Suite(.serialized) struct Performance {
    #if DEBUG
    static let count = 200, isStrict = false
    #else
    static let count = 2000, isStrict = true
    #endif

    /// Deterministic Zipf-like synthetic text generator.
    struct Writer {
        static let vocabulary: [String] = {
            let common = Terms.common.sorted() + ["model", "models", "training", "attention", "data", "learning", "network", "language", "performance", "transformer"]
            let rest = ((try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8)) ?? "").split(separator: "\n").enumerated().filter { $0.offset % 6 == 0 }.map { String($0.element).lowercased() }
            var generator = Writer(seed: 7)
            return common + rest.sorted().map { ($0, generator.next()) }.sorted { $0.1 < $1.1 }.map(\.0)
        }()
        var state: UInt64
        init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
        mutating func word() -> String {
            let u = Double(next() >> 11) / Double(1 << 53)
            return Self.vocabulary[min(Int(pow(Double(Self.vocabulary.count), u)) - 1, Self.vocabulary.count - 1)]
        }
        mutating func text(bytes: Int) -> String {
            var out = "", sentence = 0, paragraph = 0
            while out.utf8.count < bytes {
                out += (sentence == 0 ? word().capitalized : word())
                sentence += 1
                if sentence > 14 + Int(next() % 10) {
                    paragraph += 1; sentence = 0
                    out += paragraph % 6 == 0 ? ".\n\n" + (paragraph % 36 == 0 ? "## \(word().capitalized)\n\n" : "") : ". "
                } else { out += next() % 40 == 0 ? " $\\alpha_\(next() % 9)$ " : " " }
            }
            return out + "."
        }
    }

    static func fill(_ f: Fixture) throws {
        _ = Writer.vocabulary
        DispatchQueue.concurrentPerform(iterations: count) { i in
            var w = Writer(seed: UInt64(i + 1))
            let category: MarginaliaCore.Category = i % 20 == 0 ? .research : i % 10 == 1 ? .ideas : i % 5 == 2 ? .tweets : i % 4 == 3 ? .blogs : .arxiv
            var item = Item.paper("\(i)", title: w.text(bytes: 50), category: category)
            item.addedAt = Date(timeIntervalSince1970: 1_600_000_000 + Double(i) * 3600)
            item.abstract = w.text(bytes: 1000)
            item.stages = [.metadata: StageState(.done), .text: StageState(.done), .summary: StageState(.done)]
            let ai = AIOutput(summary: Summary(tldr: w.text(bytes: 250), coreIdea: w.text(bytes: 400), contributions: (0..<3).map { _ in w.text(bytes: 120) },
                results: (0..<4).map { _ in ResultClaim(claim: w.text(bytes: 100), quote: w.text(bytes: 100), verified: true) }, limitations: [w.text(bytes: 100)],
                tags: (0..<3).map { _ in "tag\(w.next() % 60)" }, keyTerms: (0..<6).map { _ in w.word() }))
            let size = category == .tweets ? 800 : i % 3 == 0 ? 60_000 : 8_000
            try! f.write(String(decoding: item.data, as: UTF8.self), category, item.id, "item.json")
            try! f.write(String(decoding: ai.data, as: UTF8.self), category, item.id, "ai.json")
            try! f.write(w.text(bytes: size), category, item.id, "source.md")
            if i % 4 == 0 { try! f.write(w.text(bytes: 600), category, item.id, "notes.md") }
            if i % 7 == 0 { try! f.write(String(decoding: UserFile(UserFields(projects: ["project\(i % 5)"])).data, as: UTF8.self), category, item.id, "user.json") }
        }
    }

    static func megabytes() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { _ = task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return Double(info.phys_footprint) / 1_048_576
    }

    func time(_ name: String, runs: Int = 9, _ work: (Int) async throws -> Void) async throws -> Double {
        var times: [Double] = []
        for i in 0..<runs { let d = try await ContinuousClock().measure { try await work(i) }; times.append(d / .milliseconds(1)) }
        times.sort()
        print("PERF \(name): median \(String(format: "%.1f", times[runs / 2])) ms, best \(String(format: "%.1f", times[0])), worst \(String(format: "%.1f", times[runs - 1]))")
        return times[runs / 2]
    }

    @Test func cardsOfALargeLibrary() async throws {
        try await withFixture { f in
            let count = Self.isStrict ? 5000 : 500, index = try Index(directory: f.base.appending(path: "index"))
            defer { index.close() }
            var w = Writer(seed: 3)
            let records = (0..<count).map { i in
                var item = Item.paper("\(i)", title: w.text(bytes: 60))
                item.addedAt = Date(timeIntervalSince1970: Double((i * 7919) % count))
                let ai = AIOutput(summary: Summary(tldr: w.text(bytes: 200), keyTerms: (0..<8).map { _ in w.word() }))
                return Record(spot: Spot(id: item.id, category: .arxiv), detail: ItemDetail(item: item, ai: ai), stamps: [1, 1, 0, 0, 0, 0], stampsOnDisk: [1, 1, 0, 0, 0, 0], body: nil)
            }
            _ = try index.save(records)
            let took = try await time("cards() for \(count) items", runs: 15) { _ in
                let cards = try await index.cards(folders: [])
                #expect(cards.count == count)
            }
            if Self.isStrict { #expect(took < 30) }
        }
    }

    @Test(.timeLimit(.minutes(5))) func library() async throws {
        try await withFixture { f in
            try Self.fill(f)
            let before = Self.megabytes()
            var store: LibraryStore? = try f.store()
            _ = try await time("cold build of \(Self.count) items", runs: 1) { _ in try await store!.refresh() }
            print("PERF memory after build: +\(Int(Self.megabytes() - before)) MB")
            await store!.meaning.stop()
            _ = try await time("vectors with a stand-in model", runs: 1) { _ in await store!.meaning.settle() }
            store = nil
            let size = try FileManager.default.contentsOfDirectory(at: f.base.appending(path: "index-mac"), includingPropertiesForKeys: [.fileSizeKey]).reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
            let files = try await f.store("other").storage().totalBytes
            print("PERF index on disk: \(size / 1_048_576) MB for \(files / 1_048_576) MB of files")

            let open = try await time("fresh open + rows(.all)") { _ in
                let rows = try await f.store().rows(.all)
                #expect(rows.count == Self.count)
            }
            let warm = Self.megabytes()
            let s = try f.store()
            _ = try await time("rows(.category)") { _ in _ = try await s.rows(.category(.arxiv)) }
            _ = try await time("sidebar") { _ in _ = try await s.sidebar() }
            let same = try await time("refresh, nothing changed") { _ in try await s.refresh() }
            await s.meaning.stop()
            _ = try await time("detail", runs: 21) { i in _ = try await s.detail("arxiv-\(i * 60 + 6)") }
            let queries = ["attention transformer", "tr", "training mod", "language model performance data", "the network", "learning", "quantization att", "a", "data attention models language training"]
            await s.meaning.releaseEverything()
            let keyword = try await time("search, keywords only", runs: 18) { i in _ = try await s.search(queries[i % queries.count], limit: 50) }
            _ = await s.meaning.closest(to: "warm up", within: nil, limit: 1)
            let combined = try await time("search, keywords + meaning", runs: 18) { i in _ = try await s.search(queries[i % queries.count], limit: 50) }
            for q in queries { _ = try await time("  “\(q)”", runs: 3) { _ in _ = try await s.search(q, limit: 50) } }
            _ = try await time("passages for a 60-word text") { i in var w = Writer(seed: UInt64(i + 99)); _ = try await s.passages(for: w.text(bytes: 400), in: Set(Category.allCases), excluding: [], limit: 12) }
            _ = try await time("update one item") { i in try await s.updateItem("arxiv-6") { $0.wordCount = i } }
            print("PERF memory in use: \(Int(Self.megabytes())) MB, \(Int(Self.megabytes() - warm)) MB of it from searching")
            if Self.isStrict { #expect(open < 50 && same < 300 && keyword < 100 && combined < 100) }
        }
    }
}
