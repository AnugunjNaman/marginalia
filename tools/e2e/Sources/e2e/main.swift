import Foundation
import MarginaliaAI
import MarginaliaCore
import MarginaliaEngine
import MarginaliaSources
import MarginaliaStore

final class StandInAI: AIWriting {
    func summarize(title: String, category: MarginaliaCore.Category, text: SourceText, knownTags: [String], onPartial: (@Sendable (Summary) -> Void)?) async throws -> Summary {
        Summary(tldr: "Stand-in summary of \(title).", coreIdea: "\(text.wordCount) words read.", tags: ["test"], keyTerms: ["RoPE"])
    }
    func relevance(title: String, category: MarginaliaCore.Category, summary: Summary, context: ResearchContext) async throws -> Relevance {
        Relevance(level: .some, headline: "\(context.passages.count) passages, \(context.cards.count) cards", briefHash: Coding.hash(context.brief))
    }
    func libraryDigest(cards: [LibraryCard], brief: String, current: String?) async throws -> LibraryDigest {
        LibraryDigest(text: "## Stand-in\n\(cards.count) items [\(cards.first?.id ?? "")]", itemIDs: cards.map(\.id))
    }
    func contextTokens(for task: AITask) -> Int { 1_000_000 }
    func researchBrief(from passages: [Passage], current: String?) async throws -> String { "I study speech in small languages. \(passages.count) passages." }
    func searchQueries(for idea: [Idea.Entry], brief: String) async throws -> [String] { ["low-rank adaptation"] }
    func ideaDraft(_ request: IdeaRequest, onPartial: (@Sendable (IdeaDraft) -> Void)?) async throws -> IdeaDraft {
        IdeaDraft(title: "Drafted idea", pitch: "Pitch", references: Array(request.candidates.prefix(3)) + [Reference(id: "arxiv-9999.99999", title: "Invented")])
    }
    func transcribe(_ audio: URL, keywords: [String]) async throws -> Transcript { Transcript(text: "spoken words", by: "stand-in") }
    func hasKey(_ provider: Provider) -> Bool { true }
    func setKey(_ key: String?, for provider: Provider) throws {}
    func checkKey(_ key: String, for provider: Provider) async throws {}
    func models(for provider: Provider) async throws -> [ModelInfo] { [] }
    func choice(for task: AITask) -> ModelChoice? { .init(provider: .anthropic, modelID: "stand-in") }
    func setChoice(_ choice: ModelChoice?, for task: AITask) {}
    func prompts(with custom: [PromptKind: String]) -> [PromptInfo] { [] }
    func usePrompts(_ custom: [PromptKind: String]) {}
}

setlinebuf(stdout)
// Usage: --icloud <research-folder> <item-id> <file-name> (evicts and re-downloads a file)
if CommandLine.arguments.dropFirst().first == "--icloud" {
    let arguments = CommandLine.arguments, index = FileManager.default.temporaryDirectory.appending(path: "marginalia-icloud-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let store = try LibraryStore(folder: URL(filePath: arguments[2]), indexDirectory: index, deviceID: "e2e")
    let file = URL(filePath: arguments[2]).appending(path: "arXiv/\(arguments[3])/\(arguments[4])")
    func onDevice() -> Int { var info = stat(); return stat(file.path, &info) == 0 ? Int(info.st_blocks) * 512 : -1 }
    try await store.refresh()
    print("rows \(try await store.rows(.all).count), on this Mac: \(onDevice()) bytes")
    print("freed \(try await store.evict(unopenedFor: 0)) bytes, on this Mac now: \(onDevice()) bytes")
    try await store.refresh()
    let item = try await store.detail(arguments[3])?.item
    print("still in the library: \(item != nil), still lists its PDF: \(item?.attachments.contains { $0.fileName == arguments[4] } == true)")
    let start = ContinuousClock.now, url = try await store.fileURL(arguments[3], arguments[4])
    print("opened again in \(start.duration(to: .now).formatted(.units(allowed: [.seconds, .milliseconds]))): \((try? Data(contentsOf: url).count) ?? 0) bytes, \(onDevice()) on this Mac")
    exit(0)
}

// MARGINALIA_KEEP=<dir> preserves the temp library for opening with --library.
let kept = ProcessInfo.processInfo.environment["MARGINALIA_KEEP"].map { URL(filePath: $0, directoryHint: .isDirectory) }
let root = kept ?? FileManager.default.temporaryDirectory.appending(path: "marginalia-e2e-\(UUID().uuidString)")
defer { if kept == nil { try? FileManager.default.removeItem(at: root) } }
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
let store = try LibraryStore(folder: LibraryFolder.create(at: root.appending(path: "Research")), indexDirectory: root.appending(path: "Index"), deviceID: "e2e")
// Uses a throwaway Keychain service when MARGINALIA_OPENCODE_KEY is set; cleaned up on exit.
let liveKey = ProcessInfo.processInfo.environment["MARGINALIA_OPENCODE_KEY"]
let keys = KeyStore(service: "marginalia-e2e." + UUID().uuidString)
let ai: any AIWriting
if let liveKey {
    let suite = "marginalia-e2e." + UUID().uuidString
    let writer = AIWriter(session: Recorder.session(AIWriter.makeSession().configuration), keys: keys, defaults: UserDefaults(suiteName: suite)!)
    do { try await writer.checkKey("oc-not-a-real-key-000000000000", for: .openCode); print("WRONG KEY ACCEPTED") } catch { print("wrong key refused: \((error as? AppFailure)?.kind.rawValue ?? "?"), \(error.localizedDescription)") }
    try await writer.checkKey(liveKey, for: .openCode)
    print("real key accepted")
    try writer.setKey(liveKey, for: .openCode)
    let models = try await writer.models(for: .openCode)
    print("live models: \(models.count), default: \(writer.choice(for: .reading)?.modelID ?? "none"), speech: \(writer.choice(for: .transcription)?.modelID ?? "on device")")
    let model = ProcessInfo.processInfo.environment["MARGINALIA_MODEL"] ?? "deepseek-v4.1-flash"
    for task in [AITask.reading, .research, .ideas] { writer.setChoice(.init(provider: .openCode, modelID: model), for: task) }
    UserDefaults.standard.removePersistentDomain(forName: suite)
    ai = writer
} else { ai = StandInAI() }
defer { if liveKey != nil { try? ai.setKey(nil, for: .openCode) } }
let engine = LibraryEngine(store: store, sources: SourceReader(), ai: ai, deviceID: "e2e") { await store.storage() }
if liveKey != nil {
    try await engine.saveBrief("## Focus\nSpeech recognition for languages with very little recorded speech.\n## Open Questions\n- How can one model adapt to a new dialect within seconds?\n- How little speech is enough?")
}
let links = CommandLine.arguments.dropFirst().isEmpty ? defaultLinks : Array(CommandLine.arguments.dropFirst())
let clock = ContinuousClock(), start = clock.now

for link in links {
    let began = clock.now
    do { for r in try await engine.add(.link(link)) { print("filed \(r.category.title.padding(toLength: 8, withPad: " ", startingAt: 0)) in \(began.duration(to: clock.now).formatted(.units(allowed: [.milliseconds])))  \(link)") } }
    catch { print("REFUSED \(link): \(error.localizedDescription)") }
}
let idea = try await engine.add(.idea("Freeze the base model and learn a small adapter per field, chosen from the first seconds of driving."))
if let files = ProcessInfo.processInfo.environment["MARGINALIA_FILES"] {
    _ = try await engine.add(.files(files.split(separator: ":").map { URL(filePath: String($0)) }))
}
let limit = ProcessInfo.processInfo.environment["MARGINALIA_LIMIT"].flatMap(Double.init) ?? 100
var finished = await engine.drain(deadline: .now.addingTimeInterval(limit))
// Digest generation starts after the queue drains.
if liveKey != nil { for _ in 0..<60 where try await engine.digest() == nil { try await Task.sleep(for: .seconds(2)) } }
print("\ndrained: \(finished) after \(start.duration(to: clock.now).formatted(.units(allowed: [.seconds])))\n")

if liveKey != nil {
    for row in try await engine.rows(.all) {
        guard let d = try await engine.detail(row.id) else { continue }
        print("\n######## \(d.title)")
        if let s = d.ai.summary {
            print("SUMMARY: \(s.tldr)\nCORE IDEA: \(s.coreIdea)\nNEW: \(s.contributions.map { "\n  - " + $0 }.joined())\nRESULTS:")
            for r in s.results { print("  - \(r.claim)\n      [\(r.verified ? "FOUND in \(r.section ?? "?")" : "NOT FOUND")] \(r.quote ?? "no quote")") }
            print("LIMITS: \(s.limitations.map { "\n  - " + $0 }.joined())\nTAGS: \(s.tags)  tokens \(s.provenance.map { "\($0.inputTokens) in, \($0.outputTokens) out, \($0.model)" } ?? "")")
        }
        if let r = d.ai.relevance { print("RELEVANCE \(r.level.rawValue): \(r.headline)\(r.uses.map { "\n  - " + $0.text }.joined())") }
        if let i = d.idea?.drafts.last {
            print("PITCH: \(i.pitch)")
            for (name, points) in [("PROBLEM", i.problem), ("APPROACH", i.approach), ("TESTS", i.experiments), ("OPEN", i.openQuestions)] { print(name + points.map { "\n  - (\($0.origin.rawValue)) \($0.text) \($0.referenceIDs)" }.joined()) }
            print("PRIOR WORK" + i.priorWork.map { "\n  - \($0.referenceID): \($0.relation) | DIFFERENCE: \($0.difference)" }.joined() + "\nREFS" + i.references.map { "\n  - \($0.id) \($0.title)" }.joined())
        }
    }
    print("")
}
if let digest = try await engine.digest() { print("######## LIBRARY DIGEST (\(digest.itemIDs.count) items)\n\(digest.text)\n") }
for row in try await engine.rows(.all).sorted(by: { ($0.category.rawValue, $0.id) < ($1.category.rawValue, $1.id) }) {
    guard let detail = try await engine.detail(row.id) else { print("MISSING \(row.id)"); continue }
    let i = detail.item
    let bad = Stage.allCases.compactMap { s in i.stages[s].flatMap { [.failed, .pending, .running].contains($0.status) ? "\(s.rawValue)=\($0.status.rawValue)(\($0.message ?? ""))" : nil } }
    print("\(row.category.title) | \(i.title.prefix(70)) | \(row.byline.prefix(30)) | \(i.publishedAt.map { $0.formatted(.iso8601.year().month().day()) } ?? "no date") | \(i.sourceKind?.rawValue ?? "-") | \(i.wordCount ?? 0)w | files \(i.attachments.map(\.fileName)) | links \(i.linkedItemIDs.count) | \(bad.isEmpty ? "ok" : bad.joined(separator: "; "))")
}
if let draft = try await engine.detail(idea[0].id)?.idea?.drafts.last { print("\nidea refs: \(draft.references.map(\.title))  invented dropped: \(!draft.references.contains { $0.title == "Invented" })") }
for q in ["attention", "low-rank adapt", "\"weird* query( AND"] {
    let t = clock.now; let hits = try await engine.search(q)
    print("search \(q): \(hits.count) hits in \(t.duration(to: clock.now).formatted(.units(allowed: [.milliseconds]))) \(hits.first?.row.title.prefix(50) ?? "")")
}
let again = try await engine.add(.link("https://www.arxiv.org/pdf/1706.03762v5.pdf")); print("add again existed: \(again[0].existed)")
engine.pauseAll()
