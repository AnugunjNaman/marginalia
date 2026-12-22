import Foundation
import MarginaliaCore
import Synchronization

public final class AIWriter: AIWriting {
    private let keys: KeyStore
    private let defaults: SendableDefaults
    private let catalog: Catalog
    private let clients: [CatalogModel.API: any LLMClient]
    private let transcriber: CloudTranscriber
    private let deviceTranscriber: @Sendable (URL, [String]) async throws -> Transcript
    private let customPrompts = Mutex<[PromptKind: String]>([:])
    /// Tracks recent prompt prefixes to gate Anthropic cache writes.
    private let recent = Mutex<[String: ContinuousClock.Instant]>([:])

    public convenience init(session: URLSession = AIWriter.makeSession(), keys: KeyStore = KeyStore(), defaults: UserDefaults = .standard) {
        self.init(session: session, keys: keys, defaults: defaults, idleTimeout: 900)
    }

    /// Long idle timeout accommodates extended reasoning pauses before first token.
    init(session: URLSession, keys: KeyStore, defaults: UserDefaults, idleTimeout: TimeInterval,
         deviceTranscriber: @escaping @Sendable (URL, [String]) async throws -> Transcript = { try await DeviceTranscriber.transcribe($0, keywords: $1) }) {
        self.keys = keys
        self.defaults = SendableDefaults(value: defaults)
        self.deviceTranscriber = deviceTranscriber
        catalog = Catalog(session: session, defaults: self.defaults)
        transcriber = CloudTranscriber(session: session, idleTimeout: idleTimeout)
        clients = [
            .messages: StreamingClient<AnthropicMessages>(session: session, idleTimeout: idleTimeout),
            .responses: StreamingClient<OpenAIResponses>(session: session, idleTimeout: idleTimeout),
            .chatCompletions: StreamingClient<ChatCompletions>(session: session, idleTimeout: idleTimeout),
            .gemini: StreamingClient<GeminiContent>(session: session, idleTimeout: idleTimeout),
        ]
    }

    /// Ephemeral session avoids caching prompts or responses on disk.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "Marginalia/1.0"]
        return URLSession(configuration: configuration)
    }

    // MARK: - Prompts

    public func prompts(with custom: [PromptKind: String]) -> [PromptInfo] {
        PromptKind.allCases.map { kind in
            let standard = Prompts.standard(kind)
            return PromptInfo(kind: kind, text: Self.usable(custom[kind]) ?? standard, defaultText: standard, alwaysAdded: Prompts.untrusted)
        }
    }

    public func usePrompts(_ custom: [PromptKind: String]) { customPrompts.withLock { $0 = custom } }

    /// Output schema is enforced separately so custom prompts cannot break parsing.
    private func instructions(_ kind: PromptKind) -> String {
        (Self.usable(customPrompts.withLock { $0[kind] }) ?? Prompts.standard(kind)) + "\n\n" + Prompts.untrusted
    }

    private static func usable(_ text: String?) -> String? { text.flatMap { $0.isBlank ? nil : $0 } }

    // MARK: - Writing

    public func summarize(title: String, category: MarginaliaCore.Category, text: SourceText, knownTags: [String],
                          onPartial: (@Sendable (Summary) -> Void)?) async throws -> Summary {
        guard !text.markdown.isBlank else { throw AppFailure(.unreadable, "There is no text to summarise.") }
        let instructions = instructions(PromptKind(summarizing: category))
        var (summary, provenance) = try await ask(.reading, partial: onPartial.map { show in { show(Summary($0, knownTags: knownTags).unchecked) } }) { model in
            var request = LLMRequest(model: model, instructions: instructions, input: "", shape: .init(name: "summary", schema: .summary), effort: .high)
            request.limitOutput()
            let room = request.room(besides: 2_000 + Budget.tokens(title))
            guard room > 1_000 else { throw AppFailure(.tooLong, "\(model.info.name) can't take in enough text for a summary. Pick another model in Settings.") }
            request.input = Prompts.summaryInput(title: title, text: text, fitted: Budget.fit(text.markdown, tokens: room), knownTags: knownTags)
            return request
        } read: { json in
            let summary = Summary(json, knownTags: knownTags)
            return summary.tldr.isEmpty ? nil : summary
        }
        summary = summary.checked(against: text.markdown)
        summary.provenance = provenance
        return summary
    }

    public func relevance(title: String, category: MarginaliaCore.Category, summary: Summary, context: ResearchContext) async throws -> Relevance {
        guard !context.brief.isBlank || context.passages.contains(where: { !$0.text.isBlank }) else {
            return Relevance(level: .little, headline: "Add your papers or write a research brief to see how this could help your work.", briefHash: Coding.hash(context.brief))
        }
        let source = Prompts.newSource(title: title, category: category, summary: summary)
        var (relevance, provenance) = try await ask(.research) { model in
            var request = LLMRequest(model: model, instructions: instructions(.relevance), input: "", shape: .init(name: "relevance", schema: .relevance), effort: .high)
            request.maxTokens = 48_000
            request.limitOutput()
            guard let fitted = ContextFitter(context, room: request.room(besides: Budget.tokens(source))) else { throw Self.briefTooLong(model) }
            request.shared = fitted.shared.map { .init(text: $0) }
            request.input = Prompts.relevanceInput(fitted, source: source)
            markCache(&request)
            return request
        } read: { Relevance($0, context: context) }
        relevance.provenance = provenance
        return relevance
    }

    public func researchBrief(from passages: [Passage], current: String?) async throws -> String {
        let current = current.flatMap { $0.isBlank ? nil : $0 }
        let passages = passages.filter { !$0.text.isBlank }
        guard current != nil || !passages.isEmpty else {
            throw AppFailure(.unreadable, "Add some of your papers or notes to My Research first, so there is something to write the brief from.")
        }
        let (model, key) = try await resolve(.research)
        var request = LLMRequest(model: model, instructions: instructions(.brief), input: "", effort: .high)
        request.maxTokens = 48_000
        request.limitOutput()
        // Never truncate the existing brief since the response replaces it.
        let room = request.room(besides: current.map(Budget.tokens) ?? 0)
        guard room > 0 else { throw Self.briefTooLong(model) }
        let kept = ContextFitter.prefix(passages, room: room, Prompts.passage).kept
        request.input = Prompts.briefInput(passages: Prompts.passages(kept), left: passages.count - kept.count, current: current)
        return try await write(request, key: key).text
    }

    public func libraryDigest(cards: [LibraryCard], brief: String, current: String?) async throws -> LibraryDigest {
        let current = current.flatMap { $0.isBlank ? nil : $0 }
        let cited = current.map(Citations.ids) ?? []
        guard !cards.isEmpty else {
            guard let current else { throw AppFailure(.unreadable, "Your library has nothing to condense yet.") }
            return LibraryDigest(text: current, itemIDs: cited)
        }
        let (model, key) = try await resolve(.research)
        let brief = Prompts.brief(brief)
        var known = Set(cited), digest = current, rest = cards[...]
        var provenance = Provenance(provider: model.info.provider, model: model.info.modelID)
        // Batch cards into incremental rounds if they exceed a single context window.
        repeat {
            var request = LLMRequest(model: model, instructions: instructions(.digest), input: "", effort: .high)
            request.maxTokens = 48_000
            request.limitOutput()
            let room = request.room(besides: Budget.tokens(brief) + (digest.map(Budget.tokens) ?? 0) + 200)
            let batch = ContextFitter.prefix(Array(rest), room: room, Prompts.card).kept
            guard !batch.isEmpty else { throw Self.briefTooLong(model) }
            rest = rest.dropFirst(batch.count)
            known.formUnion(batch.map(\.id))
            request.input = Prompts.digestInput(brief: brief, current: digest, cards: batch)

            let reply = try await write(request, key: key, longest: 1_200)
            provenance.model = reply.model
            provenance.inputTokens += reply.inputTokens
            provenance.outputTokens += reply.outputTokens
            digest = Citations.clean(reply.text, known: known)
        } while !rest.isEmpty
        provenance.at = .now
        return LibraryDigest(text: digest!, itemIDs: (cards.map(\.id) + cited).unique, provenance: provenance)
    }

    public func searchQueries(for idea: [Idea.Entry], brief: String) async throws -> [String] {
        try Self.requireText(idea)
        return try await ask(.ideas) { model in
            var request = LLMRequest(model: model, instructions: instructions(.queries), input: "", shape: .init(name: "queries", schema: .queries), effort: .low)
            request.maxTokens = 8_000
            request.limitOutput()
            let brief = Prompts.brief(brief)
            let room = request.room(besides: Budget.tokens(brief))
            guard room > 1_000 else { throw Self.briefTooLong(model) }
            request.input = Prompts.queriesInput(entries: Budget.clip(Prompts.entries(idea), tokens: room), brief: brief)
            return request
        } read: { json -> [String]? in
            let queries = json.list("queries", max: 6).map { $0.filter { !"\"“”".contains($0) } }
            return queries.isEmpty ? nil : queries
        }.0
    }

    public func ideaDraft(_ request: IdeaRequest, onPartial: (@Sendable (IdeaDraft) -> Void)?) async throws -> IdeaDraft {
        try Self.requireText(request.entries)
        let spoken = Evidence(request.entries.map(\.text).joined(separator: "\n\n"))
        let id = UUID().uuidString, start = Date.now
        func draft(_ json: JSON) -> IdeaDraft {
            var draft = IdeaDraft(json, request: request, spoken: spoken)
            draft.id = id
            draft.createdAt = start
            return draft
        }
        var (result, provenance) = try await ask(.ideas, partial: onPartial.map { show in { show(draft($0)) } }) { model in
            var ask = LLMRequest(model: model, instructions: instructions(.idea), input: "", shape: .init(name: "idea", schema: .idea), effort: .high)
            ask.maxTokens = 64_000
            ask.limitOutput()
            let entries = Prompts.entries(request.entries), previous = request.previous.map(Prompts.draft)
            let room = ask.room(besides: Budget.tokens(entries) + (previous.map(Budget.tokens) ?? 0))
            guard let fitted = ContextFitter(request.context, candidates: request.candidates, room: room) else {
                throw AppFailure(.tooLong, "This idea is too long for \(model.info.name). Pick a model with a larger context in Settings.")
            }
            ask.shared = fitted.shared.map { .init(text: $0) }
            ask.input = Prompts.ideaInput(fitted, previous: previous, entries: entries)
            markCache(&ask)
            return ask
        } isThin: { $0.problem.isEmpty || $0.approach.isEmpty || $0.pitch.isEmpty || $0.title.count > 140 } read: { json in
            let result = draft(json)
            return result.title.isEmpty || (result.pitch.isEmpty && result.approach.isEmpty) ? nil : result
        }
        result.provenance = provenance
        return result
    }

    public func contextTokens(for task: AITask) -> Int {
        guard let choice = choice(for: task),
              let model = catalog.stored(choice.provider)?.models.first(where: { $0.info.modelID == choice.modelID }) else { return Budget.usualContext }
        return model.inputTokens ?? model.info.contextTokens ?? Budget.usualContext
    }

    /// Anthropic cache writes cost +25% and expire in 5m (280s margin), so only mark prefixes seen at least twice.
    private func markCache(_ request: inout LLMRequest) {
        guard request.model.api == .messages else { return }
        var beginning = Coding.hash(request.model.info.id + request.instructionsWithSchema)
        recent.withLock { recent in
            recent = recent.filter { $0.value.duration(to: .now) < .seconds(280) }
            for index in request.shared.indices {
                beginning = Coding.hash(beginning + request.shared[index].text)
                request.shared[index].isCached = recent.updateValue(.now, forKey: beginning) != nil
            }
        }
    }

    // MARK: - Speech

    public func transcribe(_ audio: URL, keywords: [String]) async throws -> Transcript {
        guard let choice = choice(for: .transcription), !choice.isOnDevice else { return try await deviceTranscriber(audio, keywords) }
        let model: CatalogModel, key: String
        do { (model, key) = try await resolve(.transcription) } catch let failure as AppFailure where failure.kind == .needsKey {
            // Key has no speech models (e.g., OpenCode Go).
            return try await deviceTranscriber(audio, keywords)
        }
        do {
            return try await transcriber.transcribe(audio, model: model, key: key, keywords: keywords)
        } catch let failure as AppFailure where failure.kind == .offline {
            // Preserve the original offline error if on-device fallback also fails.
            do { return try await deviceTranscriber(audio, keywords) } catch is CancellationError { throw CancellationError() } catch { throw failure }
        } catch let failure as AppFailure {
            if failure.kind == .badKey { keys.recheck(model.info.provider) }
            throw failure
        }
    }

    // MARK: - Keys and models

    public func hasKey(_ provider: Provider) -> Bool { keys.key(provider) != nil }

    public func checkKey(_ key: String, for provider: Provider) async throws {
        try await catalog.check(provider, key: KeyStore.clean(key, for: provider))
    }

    public func setKey(_ key: String?, for provider: Provider) throws {
        try keys.set(key, for: provider)
        // Invalidate cached models so the new key is validated on next fetch.
        catalog.forget(provider)
    }

    public func models(for provider: Provider) async throws -> [ModelInfo] {
        guard let key = keys.key(provider) else { throw Self.needsKey(provider) }
        do {
            return try await catalog.models(provider, key: key).map(\.info)
        } catch let failure as AppFailure where failure.kind == .badKey {
            keys.recheck(provider)
            throw failure
        }
    }

    public func choice(for task: AITask) -> ModelChoice? {
        if let saved = saved(task) { return saved }
        return bestModel(for: task).map { ModelChoice(provider: $0.info.provider, modelID: $0.info.modelID) }
    }

    public func setChoice(_ choice: ModelChoice?, for task: AITask) {
        defaults.value.set(choice.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.slot(task))
    }

    private static func slot(_ task: AITask) -> String { "ai.choice." + task.rawValue }

    private func saved(_ task: AITask) -> ModelChoice? {
        guard let data = defaults.value.data(forKey: Self.slot(task)), let choice = try? JSONDecoder().decode(ModelChoice.self, from: data) else { return nil }
        if choice.isOnDevice { return task == .transcription ? choice : nil }
        guard providers(for: task).contains(choice.provider) else { return nil }
        let known = catalog.stored(choice.provider)?.models.first { $0.info.modelID == choice.modelID }
        return known.map { $0.info.canTranscribe == (task == .transcription) } ?? true ? choice : nil
    }

    private func providers(for task: AITask) -> [Provider] {
        (task == .transcription ? [.openAI, .openCode] : [.anthropic, .openAI, .gemini, .openCode]).filter(hasKey)
    }

    private func bestModel(for task: AITask) -> CatalogModel? {
        let speech = task == .transcription
        return providers(for: task).lazy.compactMap { provider in
            // Cached list with no speech models (e.g., OpenCode Go) means this key cannot transcribe.
            guard let stored = self.catalog.stored(provider) else { return Catalog.fallback(provider, transcription: speech) }
            return Catalog.best(stored.models, provider, transcription: speech) ?? (speech ? nil : Catalog.fallback(provider, transcription: false))
        }.first
    }

    private func resolve(_ task: AITask) async throws -> (CatalogModel, String) {
        guard let provider = saved(task)?.provider ?? providers(for: task).first, let key = keys.key(provider) else { throw Self.needsKey(nil) }
        if catalog.stored(provider) == nil {
            do {
                _ = try await catalog.models(provider, key: key)
            } catch let failure as AppFailure where failure.kind != .badKey && provider != .openCode {
            } catch {
                // OpenCode requires fetching the list to determine billing gateway (Go vs Console).
                if (error as? AppFailure)?.kind == .badKey { keys.recheck(provider) }
                throw error
            }
        } else {
            // Refresh stale catalog in background; returns immediately if fresh.
            Task { [catalog] in try? await catalog.models(provider, key: key) }
        }
        let models = catalog.stored(provider)?.models ?? []
        if let saved = saved(task) {
            if let model = models.first(where: { $0.info.modelID == saved.modelID }) { return (model, key) }
            // Fallback descriptor for custom or unlisted model IDs.
            var model = Catalog.fallback(provider, transcription: task == .transcription)!
            model.info.modelID = saved.modelID
            model.info.name = saved.modelID
            model.info.contextTokens = nil
            model.efforts = []
            if provider == .openCode {
                model.gateway = models.first?.gateway
                if task != .transcription { model.api = OpenCode.likelyAPI(for: saved.modelID) }
            }
            return (model, key)
        }
        guard let model = bestModel(for: task) else { throw Self.needsKey(provider) }
        return (model, key)
    }

    private static func needsKey(_ provider: Provider?) -> AppFailure {
        AppFailure(.needsKey, provider.map { "Add your \($0.title) API key in Settings." } ?? "Add an API key in Settings to use AI.")
    }

    private static func briefTooLong(_ model: CatalogModel) -> AppFailure {
        AppFailure(.tooLong, "Your research brief is too long for \(model.info.name). Shorten it, or pick a model with a larger context in Settings.")
    }

    private static func requireText(_ entries: [Idea.Entry]) throws {
        guard entries.contains(where: { !$0.text.isBlank }) else { throw AppFailure(.unreadable, "This idea has no words yet. Say or type something first.") }
    }

    // MARK: - Asking

    /// Executes a structured JSON request with one retry on invalid or thin responses.
    private func ask<Answer>(_ task: AITask, partial: ((JSON) -> Void)? = nil, _ build: (CatalogModel) throws -> LLMRequest,
                             isThin: (Answer) -> Bool = { _ in false }, read: (JSON) -> Answer?) async throws -> (Answer, Provenance) {
        let (model, key) = try await resolve(task)
        var request = try build(model)
        var spent = (input: 0, output: 0)
        var thin: (Answer, Provenance)?
        for attempt in 1...2 {
            var shown = ContinuousClock.now - .seconds(1)
            let reply = try await send(request, key: key) { text in
                guard let partial, shown.duration(to: .now) >= .milliseconds(200), let (json, _) = JSON.partial(text) else { return }
                shown = .now
                partial(json)
            }
            spent.input += reply.inputTokens
            spent.output += reply.outputTokens
            if reply.stop == .done, let (json, isComplete) = JSON.partial(reply.text), isComplete, let answer = read(json) {
                let result = (answer, Provenance(provider: model.info.provider, model: reply.model, inputTokens: spent.input, outputTokens: spent.output))
                // Retry once on thin answers, keeping the first as fallback.
                guard isThin(answer) else { return result }
                thin = result
            }
            if attempt == 1 { request.widen(after: reply) }
        }
        if let thin { return thin }
        throw Self.unusable(model)
    }

    /// Executes a Markdown request, retrying once if over `longest` words and keeping the shorter reply.
    private func write(_ request: LLMRequest, key: String, longest: Int = .max) async throws -> LLMReply {
        var request = request
        var best: LLMReply?
        var spent = (input: 0, output: 0)
        for attempt in 1...2 {
            var reply = try await send(request, key: key)
            spent.input += reply.inputTokens
            spent.output += reply.outputTokens
            reply.text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines).withoutFence
            if reply.stop == .done, !reply.text.isEmpty {
                if reply.text.utf8.count < best?.text.utf8.count ?? .max { best = reply }
                if Budget.words(reply.text) <= longest { break }
                if attempt == 1 { request.input += "\n\nAn earlier answer was far too long. Keep to the length you were asked for." }
            } else if attempt == 1 { request.widen(after: reply) }
        }
        guard var best else { throw Self.unusable(request.model) }
        (best.inputTokens, best.outputTokens) = spent
        return best
    }

    private func send(_ request: LLMRequest, key: String, onText: (String) -> Void = { _ in }) async throws -> LLMReply {
        let provider = request.model.info.provider
        guard let client = clients[request.model.api] else {
            throw AppFailure(.other, "\(request.model.info.name) can't write text. Pick another model in Settings.")
        }
        do {
            let reply = try await client.answer(request, key: key, onText: onText)
            if reply.stop == .refused { throw Failure.refused(provider) }
            return reply
        } catch let failure as AppFailure where failure.kind == .badKey {
            keys.recheck(provider)
            throw failure
        }
    }

    private static func unusable(_ model: CatalogModel) -> AppFailure {
        AppFailure(.other, "\(model.info.name) gave an incomplete answer twice. Try again, or pick another model in Settings.")
    }
}

extension LLMRequest {
    fileprivate func room(besides used: Int) -> Int {
        let schema = model.hasSchemaMode ? shape.map { Budget.tokens($0.schema.json(.openAI).text) } ?? 0 : 0
        return Budget.room(for: model, answer: maxTokens, besides: used + Budget.tokens(instructionsWithSchema) + schema + 500)
    }

    /// Caps output (including reasoning tokens) to at most one-third of context.
    fileprivate mutating func limitOutput() {
        maxTokens = min(maxTokens, model.maxOutput ?? maxTokens, (model.info.contextTokens ?? Budget.usualContext) / 3)
    }

    /// Doubles `maxTokens` on truncation, bounded by model limits and remaining context.
    fileprivate mutating func widen(after reply: LLMReply) {
        guard reply.stop == .truncated else { return }
        let free = (model.info.contextTokens ?? Budget.usualContext) - Budget.tokens(instructionsWithSchema) - Budget.tokens(material)
        maxTokens = max(maxTokens, min(maxTokens * 2, model.maxOutput ?? .max, free))
    }
}

extension String {
    /// Strips a surrounding Markdown code fence if present.
    fileprivate var withoutFence: String {
        guard let match = wholeMatch(of: /```[a-z]*\s*\n([\s\S]*?)\n?```/) else { return self }
        return String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
