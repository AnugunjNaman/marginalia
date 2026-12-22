import Foundation
import MarginaliaCore

/// Enforces linked-folder privacy ("never send") on all AI requests.
struct AIGate: Sendable {
    private let ai: any AIWriting
    private let store: any LibraryStoring
    let writtenFrom: WrittenFrom
    static let refusal = AppFailure(.other, "This file is in a folder you chose never to send to AI.")

    static let nothingToRead = AppFailure(.other, "Add some of your papers or notes to My Research first.")
    static let privateBrief = AppFailure(.other, "Your research brief was written from a folder that is private now. Rewrite or edit the brief to continue.")

    init(_ ai: any AIWriting, _ store: any LibraryStoring) { self.ai = ai; self.store = store; writtenFrom = WrittenFrom(store: store) }

    // Unknown linked folders may be marked never-send on another device, so treat them as private.
    func maySend(_ item: Item) async -> Bool {
        guard let folder = item.linkedFolderID else { return true }
        return await sendableFolders().contains(folder)
    }

    func sendableFolders() async -> Set<String> {
        Set(await store.linkedFolders().filter { !$0.neverSend }.map(\.id))
    }

    struct Access: Sendable {
        var allowed: Set<ItemID> = []
        var hidden: Set<ItemID> = []
        var linked: Set<ItemID> = []
        // False when the index failed to load; treat all research-* items as private.
        var isKnown = false
        func isPrivate(_ id: ItemID) -> Bool { hidden.contains(id) || (!isKnown && id.hasPrefix("research-")) }
        // External arXiv papers may be cited even when not in the library.
        func isCitable(_ id: ItemID) -> Bool { allowed.contains(id) || (id.hasPrefix("arxiv-") && !hidden.contains(id)) }
    }

    func access() async -> Access {
        let folders = await sendableFolders()
        guard let rows = try? await store.rows(.all) else { return Access() }
        var access = Access(isKnown: true)
        for row in rows {
            if row.linkedFolderID != nil { access.linked.insert(row.id) }
            if row.linkedFolderID.map(folders.contains) ?? true { access.allowed.insert(row.id) } else { access.hidden.insert(row.id) }
        }
        return access
    }

    // Returns nil if any source became private; deleted items don't invalidate the digest until rewrite.
    func usableDigest(_ access: Access) async -> LibraryDigest? {
        guard let digest = try? await store.digest(), await isUsable(digest, access) else { return nil }
        return digest
    }

    func isUsable(_ digest: LibraryDigest, _ access: Access) async -> Bool {
        guard access.isKnown, !digest.text.isBlank, !digest.itemIDs.isEmpty, !digest.itemIDs.contains(where: access.isPrivate) else { return false }
        switch await origin(of: digest) {
        case .clean: return true
        case .spoiled: return false
        // Written on another device; may have used a brief that is now held.
        case .unknown: return (try? await isHeld(store.brief())) == false
        }
    }

    enum DigestOrigin { case clean, spoiled, unknown }

    func origin(of digest: LibraryDigest) async -> DigestOrigin {
        guard let sources = await writtenFrom.sources(of: digest.text, .digest) else { return .unknown }
        let briefs = sources.filter { $0.hasPrefix(WrittenFrom.brief("")) }
        if await !sources.subtracting(briefs).subtracting([WrittenFrom.unknown]).isSubset(of: sendableFolders()) { return .spoiled }
        if !briefs.isEmpty {
            do { if let held = try await store.heldBrief(), briefs.contains(WrittenFrom.brief(held)) { return .spoiled } } catch { return .unknown }
        }
        return sources.contains(WrittenFrom.unknown) ? .unknown : .clean
    }

    func isFromPrivateFolder(_ brief: String) async -> Bool {
        guard let sources = await writtenFrom.sources(of: brief, .brief) else { return false }
        return await !sources.isSubset(of: sendableFolders())
    }

    // Throws if the held-brief marker cannot be read; callers must treat that as held.
    func isHeld(_ brief: String) async throws -> Bool {
        if brief.isBlank { return false }
        if await isFromPrivateFolder(brief) { return true }
        return try await store.heldBrief() == Coding.hash(brief)
    }

    private func sendable(brief: String) async -> String { (try? await isHeld(brief)) == false ? brief : "" }

    // Re-filter right before sending in case folder privacy changed while building context.
    private func clean(_ context: ResearchContext, _ access: Access) async -> ResearchContext {
        var context = context
        context.brief = await sendable(brief: context.brief)
        context.passages.removeAll { !access.allowed.contains($0.itemID) }
        context.summaries.removeAll { !access.allowed.contains($0.itemID) }
        context.cards.removeAll { !access.allowed.contains($0.id) }
        context.cardRanking.removeAll { !access.allowed.contains($0) }
        if !context.digest.isEmpty { context.digest = await usableDigest(access)?.text ?? "" }
        return context
    }

    private func rows() async -> (allowed: [ItemRow], hasPrivate: Bool) {
        let folders = await sendableFolders()
        let all = (try? await store.rows(.all)) ?? []
        let allowed = all.filter { $0.linkedFolderID.map(folders.contains) ?? true }
        return (allowed, allowed.count < all.count)
    }

    // Computed from allowed rows instead of sidebar, which includes private items.
    private func knownTags() async -> [String] {
        let counts = Dictionary(await rows().allowed.flatMap(\.tags).map { ($0, 1) }, uniquingKeysWith: +)
        return counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(200).map(\.key)
    }

    // Store keyTerms don't track origin, so filter to terms appearing in allowed rows when private items exist.
    private func keywords() async -> [String] {
        let terms = (try? await store.keyTerms(limit: 80)) ?? []
        let (allowed, hasPrivate) = await rows()
        guard hasPrivate else { return terms }
        let text = allowed.map { "\($0.title) \($0.snippet) \($0.tags.joined(separator: " "))" }.joined(separator: "\n")
        return terms.filter { text.localizedCaseInsensitiveContains($0) }
    }

    func summarize(_ item: Item, title: String, text: SourceText, onPartial: @escaping @Sendable (Summary) -> Void) async throws -> Summary {
        guard await maySend(item) else { throw Self.refusal }
        await usePrompts()
        return try await ai.summarize(title: title, category: item.category, text: text, knownTags: await knownTags(), onPartial: onPartial)
    }

    func relevance(_ item: Item, title: String, summary: Summary, context: ResearchContext) async throws -> Relevance {
        guard await maySend(item) else { throw Self.refusal }
        guard (try? await isHeld(context.brief)) == false else { throw Self.privateBrief }
        await usePrompts()
        let context = await clean(context, access())
        var result = try await ai.relevance(title: title, category: item.category, summary: summary, context: context)
        let known = Set(context.passages.map(\.itemID) + context.summaries.map(\.itemID) + context.cards.map(\.id))
        for index in result.uses.indices { result.uses[index].relatedItemIDs.removeAll { !known.contains($0) } }
        result.briefHash = Coding.hash(context.brief)
        return result
    }

    func libraryDigest(_ cards: [LibraryCard], brief: String, current: LibraryDigest?) async throws -> LibraryDigest {
        await usePrompts()
        let access = await access()
        if let current, await !isUsable(current, access) { throw Self.refusal }
        let cards = cards.filter { access.allowed.contains($0.id) }
        guard !cards.isEmpty else { throw Self.refusal }
        return try await ai.libraryDigest(cards: cards, brief: await sendable(brief: brief), current: current?.text)
    }

    func contextTokens(for task: AITask) -> Int { ai.contextTokens(for: task) }

    func researchBrief(from passages: [Passage], current: String?) async throws -> String {
        let access = await access()
        let passages = passages.filter { access.allowed.contains($0.itemID) }
        guard !passages.isEmpty else { throw Self.nothingToRead }
        var current = current
        if let text = current { current = await sendable(brief: text).nonBlank }
        await usePrompts()
        return try await ai.researchBrief(from: passages, current: current)
    }

    func searchQueries(for entries: [Idea.Entry], brief: String) async throws -> [String] {
        await usePrompts()
        return try await ai.searchQueries(for: entries, brief: await sendable(brief: brief))
    }

    func ideaDraft(_ request: IdeaRequest, onPartial: @escaping @Sendable (IdeaDraft) -> Void) async throws -> IdeaDraft {
        var request = request
        await usePrompts()
        let access = await access()
        request.context = await clean(request.context, access)
        request.candidates.removeAll { !access.isCitable($0.id) }
        request.previous = request.previous?.citing(only: request.candidates)
        return try await ai.ideaDraft(request, onPartial: onPartial).citing(only: request.candidates)
    }

    func transcribe(_ audio: URL) async throws -> Transcript {
        try await ai.transcribe(audio, keywords: await keywords())
    }

    // Reload each time in case prompts were edited on another device.
    private func usePrompts() async {
        if let custom = try? await store.customPrompts() { ai.usePrompts(custom) }
    }

    func hasModel(for task: AITask) -> Bool { ai.choice(for: task) != nil }
    func model(for task: AITask) -> String? { ai.choice(for: task).map { $0.provider.rawValue + "/" + $0.modelID } }
}

extension IdeaDraft {
    // Strips citations not in `candidates` and replaces model-supplied metadata with candidate records.
    func citing(only candidates: [Reference]) -> IdeaDraft {
        let known = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func clean(_ points: [Point]) -> [Point] {
            points.map { Point(text: $0.text, origin: $0.origin, referenceIDs: $0.referenceIDs.filter { known[$0] != nil }) }
        }
        var draft = self
        draft.problem = clean(problem); draft.approach = clean(approach)
        draft.experiments = clean(experiments); draft.openQuestions = clean(openQuestions)
        draft.priorWork = priorWork.filter { known[$0.referenceID] != nil }
        var seen: Set<ItemID> = []
        let cited = references.map(\.id) + draft.priorWork.map(\.referenceID)
            + [draft.problem, draft.approach, draft.experiments, draft.openQuestions].joined().flatMap(\.referenceIDs)
        draft.references = cited.compactMap { seen.insert($0).inserted ? known[$0] : nil }
        return draft
    }
}
