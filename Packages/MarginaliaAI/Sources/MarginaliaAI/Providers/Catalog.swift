import Foundation
import MarginaliaCore
import Synchronization

struct CatalogModel: Codable, Sendable, Hashable {
    enum API: String, Codable, Sendable { case messages, responses, chatCompletions, gemini, transcription }
    var info: ModelInfo
    var api: API
    /// Max input tokens when smaller than `contextTokens`.
    var inputTokens: Int?
    var maxOutput: Int?
    /// When false, the JSON schema is appended to instructions.
    var hasSchemaMode = true
    var efforts: [String] = []
    var thinksAdaptively = false
    /// OpenCode gateway base URL (`nil` for other providers).
    var gateway: String?
}

/// Fetches and caches provider model catalogs (24h TTL) and picks defaults.
final class Catalog: Sendable {
    struct Stored: Codable, Sendable {
        var at: Date
        var models: [CatalogModel]
    }

    private let session: URLSession
    private let defaults: SendableDefaults
    private let loaded = Mutex<[Provider: Stored]>([:])
    private static let lifetime: TimeInterval = 24 * 3600

    init(session: URLSession, defaults: SendableDefaults) {
        self.session = session
        self.defaults = defaults
    }

    private static func slot(_ provider: Provider) -> String { "ai.models.2." + provider.rawValue }

    /// Returns cached catalog regardless of age.
    func stored(_ provider: Provider) -> Stored? {
        loaded.withLock { loaded in
            if let known = loaded[provider] { return known }
            guard let data = defaults.value.data(forKey: Self.slot(provider)),
                  let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
            loaded[provider] = stored
            return stored
        }
    }

    func forget(_ provider: Provider) {
        loaded.withLock { $0[provider] = nil }
        defaults.value.removeObject(forKey: Self.slot(provider))
    }

    func models(_ provider: Provider, key: String) async throws -> [CatalogModel] {
        if let stored = stored(provider), abs(stored.at.timeIntervalSinceNow) < Self.lifetime { return stored.models }
        let models = try await fetch(provider, key: key)
        let stored = Stored(at: .now, models: models)
        loaded.withLock { $0[provider] = stored }
        if let data = try? JSONEncoder().encode(stored) { defaults.value.set(data, forKey: Self.slot(provider)) }
        return models
    }

    // MARK: - Fetching

    private func fetch(_ provider: Provider, key: String) async throws -> [CatalogModel] {
        do {
            let gateway = provider == .openCode ? try await OpenCode.gateway(for: key, session: session) : nil
            let (data, http) = try await list(provider, key: key, gateway: gateway)
            guard http?.statusCode == 200 else {
                throw Failure.http(http?.statusCode ?? 0, headers: http, body: data, provider: provider, model: nil)
            }
            guard let list = (JSON(data)?[provider == .gemini ? "models" : "data"])?.array else {
                throw AppFailure(.temporary, "\(provider.title) sent a model list that couldn't be read. Try again in a moment.")
            }
            // OpenCode returns unordered models; sort newest first.
            let ordered = provider == .openCode ? list.sorted { $0["release_date"]?.string ?? "" > $1["release_date"]?.string ?? "" } : list
            return ordered.compactMap { Self.model($0, provider, gateway: gateway) }
        } catch {
            throw Failure.transport(error, provider: provider)
        }
    }

    private func list(_ provider: Provider, key: String, gateway: String?) async throws -> (Data, HTTPURLResponse?) {
        let (url, headers) = switch provider {
        case .anthropic: ("https://api.anthropic.com/v1/models?limit=1000&lifecycle%5B%5D=active", AnthropicMessages.headers(key))
        case .openAI: ("https://api.openai.com/v1/models", OpenAIResponses.headers(key))
        case .gemini: ("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000", GeminiContent.headers(key))
        case .openCode: ((gateway ?? OpenCode.console) + "/v1/models", OpenCode.headers(key))
        }
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 30)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        return (data, response as? HTTPURLResponse)
    }

    /// Validates a key without persisting it; restricted-scope or zero-credit keys still pass.
    func check(_ provider: Provider, key: String) async throws {
        do {
            if provider == .openCode { _ = try await OpenCode.gateway(for: key, session: session); return }
            let (data, http) = try await list(provider, key: key, gateway: nil)
            let status = http?.statusCode ?? 0
            guard status != 200 else { return }
            let failure = Failure.http(status, headers: http, body: data, provider: provider, model: nil)
            if [401, 403].contains(status), failure.kind != .badKey { return }
            throw failure
        } catch let failure as AppFailure where failure.kind == .quota {
            return
        } catch {
            throw Failure.transport(error, provider: provider)
        }
    }

    /// Parses a catalog entry; returns `nil` for unsupported, deprecated, or unusable models.
    static func model(_ json: JSON, _ provider: Provider, gateway: String? = nil) -> CatalogModel? {
        switch provider {
        case .anthropic: anthropic(json)
        case .openAI: openAI(json)
        case .gemini: gemini(json)
        case .openCode: openCode(json, gateway ?? OpenCode.console)
        }
    }

    private static func anthropic(_ json: JSON) -> CatalogModel? {
        guard let id = json["id"]?.string, json["lifecycle"]?.string ?? "active" == "active" else { return nil }
        let abilities = json["capabilities"]
        func can(_ json: JSON?) -> Bool { json?["supported"]?.bool == true }
        guard abilities == nil || abilities!.isNull || can(abilities?["structured_outputs"]) else { return nil }
        return CatalogModel(
            info: .init(provider: .anthropic, modelID: id, name: json["display_name"]?.string ?? id, contextTokens: json["max_input_tokens"]?.int),
            api: .messages, maxOutput: json["max_tokens"]?.int,
            efforts: ["low", "medium", "high"].filter { can(abilities?["effort"]?[$0]) },
            thinksAdaptively: can(abilities?["thinking"]?["types"]?["adaptive"]))
    }

    /// OpenAI's `/v1/models` omits capabilities, so filter and size by model ID.
    private static func openAI(_ json: JSON) -> CatalogModel? {
        guard let id = json["id"]?.string, json["shutdown_date"]?.string == nil else { return nil }
        if id == "gpt-transcribe" || id.hasPrefix("gpt-transcribe-") { return transcriber(.openAI, id, "GPT Transcribe") }
        guard let match = id.wholeMatch(of: /gpt-(\d+)(?:\.(\d+))?(?:-[a-z]+)*/), let major = Int(match.1), major >= 5,
              id.firstMatch(of: /pro|codex|cyber|image|audio|live|realtime|transcribe|tts|embed|search|chat|instruct|decision|research|preview|oss/) == nil
        else { return nil }
        let version = (major, match.2.flatMap { Int($0) } ?? 0)
        let isSmall = version < (5, 4) || (version < (5, 5) && id.contains(/mini|nano/))
        return CatalogModel(
            info: .init(provider: .openAI, modelID: id, name: openAIName(id), contextTokens: isSmall ? 400_000 : 1_050_000),
            api: .responses, inputTokens: isSmall ? 272_000 : 922_000, maxOutput: 128_000, efforts: ["low", "medium", "high"])
    }

    private static func gemini(_ json: JSON) -> CatalogModel? {
        guard let name = json["name"]?.string, name.hasPrefix("models/gemini-"),
              json["supportedGenerationMethods"]?.array?.contains("generateContent") == true else { return nil }
        let id = String(name.dropFirst("models/".count))
        // Exclude deprecated models and moving `-latest` aliases.
        guard id.firstMatch(of: /embedding|image|banana|tts|audio|live|transcribe|translate|omni|video|robotics|computer|decision|latest|preview|argon|exp|gemini-[12][.-]/) == nil,
              json["description"]?.string?.lowercased().contains("deprecated") != true else { return nil }
        return CatalogModel(
            info: .init(provider: .gemini, modelID: id, name: json["displayName"]?.string ?? id, contextTokens: json["inputTokenLimit"]?.int),
            api: .gemini, maxOutput: json["outputTokenLimit"]?.int)
    }

    private static func openCode(_ json: JSON, _ gateway: String) -> CatalogModel? {
        guard let id = json["id"]?.string, json["status"]?.string != "deprecated", let apis = json["api"] else { return nil }
        var name = json["name"]?.string ?? id
        if json["type"]?.string == "transcription", apis["transcriptions"] != nil {
            var model = transcriber(.openCode, id, name)
            model.gateway = gateway
            return model
        }
        guard json["type"]?.string == "chat", let price = json["cost"]?["text"]?["input"]?["price"]?.number,
              !id.contains("codex"), json["capabilities"]?["structured_output"]?.bool != false else { return nil }
        if price == 0 || id.hasSuffix("-free") {
            // Free models require OpenCode Go; Console keys cannot call them externally.
            guard gateway == OpenCode.go else { return nil }
            if id.contains("contributor") { name += " (Trains on Your Text)" }
        }
        let api: CatalogModel.API
        if apis["messages"] != nil { api = .messages } else if apis["responses"] != nil { api = .responses }
        else if apis["generate-content"] != nil { api = .gemini } else if apis["chat-completions"] != nil { api = .chatCompletions }
        else { return nil }
        let isClaude = id.hasPrefix("claude-")
        let efforts = json["capabilities"]?["reasoning"]?["effort"]?.array?.compactMap(\.string) ?? []
        return CatalogModel(
            info: .init(provider: .openCode, modelID: id, name: name, contextTokens: json["limit"]?["context"]?.int),
            api: api, inputTokens: json["limit"]?["input"]?.int, maxOutput: json["limit"]?["output"]?.int,
            // Older Claude entries omit `structured_output` despite supporting it.
            hasSchemaMode: isClaude || json["capabilities"]?["structured_output"]?.bool == true,
            efforts: isClaude || api == .responses || api == .chatCompletions ? efforts : [], gateway: gateway)
    }

    private static func transcriber(_ provider: Provider, _ id: String, _ name: String) -> CatalogModel {
        CatalogModel(info: .init(provider: provider, modelID: id, name: name, canTranscribe: true), api: .transcription)
    }

    private static func openAIName(_ id: String) -> String {
        let parts = id.split(separator: "-")
        return "GPT-" + ([parts[1]] + parts.dropFirst(2).map { $0.prefix(1).uppercased() + $0.dropFirst() }).joined(separator: " ")
    }

    // MARK: - Defaults

    /// Preferred model families in priority order; highest version within a family wins.
    private static func ranking(_ provider: Provider) -> [String] {
        switch provider {
        case .anthropic: ["claude opus", "claude sonnet", "claude haiku"]
        case .openAI: ["gpt sol", "gpt", "gpt terra", "gpt astra", "gpt luna"]
        // Helium also works on Gemini's free tier; Neon and Carbon need billing.
        case .gemini: ["gemini helium", "gemini neon", "gemini carbon", "gemini hydrogen", "gemini flash", "gemini pro"]
        // Go has none of the first four.
        case .openCode: ["claude opus", "claude sonnet", "gpt sol", "gemini helium", "deepseek flash", "glm", "kimi k3"]
        }
    }
    private static let preferred = "claude-opus-5-6"

    /// Splits a model ID into family name and version tuple (unversioned IDs sort highest).
    private static func parse(_ id: String) -> (family: String, version: [Int]) {
        let parts = id.replacing(/-v(\d)/) { "-" + $0.1 }.split { "-.@".contains($0) }
        let version = parts.compactMap { Int($0) }
        return (parts.filter { Int($0) == nil }.joined(separator: " "), version.isEmpty ? [.max] : version)
    }

    static func best(_ models: [CatalogModel], _ provider: Provider, transcription: Bool) -> CatalogModel? {
        let usable = models.filter { $0.info.canTranscribe == transcription }
        if transcription { return usable.first { $0.info.modelID == "gpt-transcribe" } ?? usable.first }
        if let model = usable.first(where: { $0.info.modelID == preferred }) { return model }
        for family in ranking(provider) {
            let matches = usable.map { ($0, parse($0.info.modelID)) }.filter { $0.1.family == family }
            if let best = matches.max(by: { $0.1.version.lexicographicallyPrecedes($1.1.version) }) { return best.0 }
        }
        return usable.first { !$0.info.modelID.contains("contributor") && !$0.info.modelID.hasSuffix("-free") }
    }

    static func fallback(_ provider: Provider, transcription: Bool) -> CatalogModel? {
        func model(_ id: String, _ name: String, _ api: CatalogModel.API, efforts: [String] = []) -> CatalogModel {
            CatalogModel(info: .init(provider: provider, modelID: id, name: name, contextTokens: 1_000_000), api: api, efforts: efforts)
        }
        let efforts = ["low", "medium", "high"]
        switch (provider, transcription) {
        case (.openAI, true), (.openCode, true): return transcriber(provider, "gpt-transcribe", "GPT Transcribe")
        case (_, true): return nil
        case (.anthropic, _), (.openCode, _): return model("claude-opus-5-6", "Claude Opus 5.6", .messages, efforts: efforts)
        case (.openAI, _): return model("gpt-6.2-sol", "GPT-6.2 Sol", .responses, efforts: efforts)
        case (.gemini, _): return model("gemini-helium", "Gemini Helium", .gemini)
        }
    }
}

/// `UserDefaults` is documented as thread safe but isn't marked `Sendable`.
struct SendableDefaults: @unchecked Sendable {
    let value: UserDefaults
}
