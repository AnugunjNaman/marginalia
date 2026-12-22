import Foundation
import MarginaliaCore
import Synchronization
import Testing
@testable import MarginaliaAI

/// In-memory `URLProtocol` stub keyed by API key so parallel tests stay isolated.
final class FakeAPI: URLProtocol, @unchecked Sendable {
    struct Call: Sendable {
        var request: URLRequest
        var body: Data
        var json: JSON { JSON(body) ?? .null }
        var url: String { request.url!.absoluteString }
        func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }

        /// Extracted user payload across all provider wire formats.
        var material: String {
            if let blocks = json["messages"]?[0]?["content"]?.array { return blocks.compactMap { $0["text"]?.string }.joined() }
            return (json["messages"]?[1]?["content"] ?? json["input"] ?? json["contents"]?[0]?["parts"]?[0]?["text"])?.string ?? ""
        }
        var instructions: String {
            (json["system"]?[0]?["text"] ?? json["messages"]?[0]?["content"] ?? json["instructions"] ?? json["system_instruction"]?["parts"]?[0]?["text"])?.string ?? ""
        }
        var cacheMarks: [Bool] { (json["messages"]?[0]?["content"]?.array ?? []).map { $0["cache_control"] != nil } }
    }
    enum Reply: Sendable {
        case data(Int, Data, headers: [String: String] = [:])
        case stream(String, chunk: Int = 7, pause: TimeInterval = 0, breaksWith: URLError.Code? = nil)
        case error(URLError.Code)
        case never
        static func json(_ status: Int, _ json: JSON, headers: [String: String] = [:]) -> Reply { .data(status, json.data, headers: headers) }
    }
    typealias Script = @Sendable (Call, _ number: Int) -> Reply

    private static let scripts = Mutex<[String: (script: Script, calls: [Call])]>([:])
    static func install(_ key: String, _ script: @escaping Script) { scripts.withLock { $0[key] = (script, []) } }
    static func calls(_ key: String) -> [Call] { scripts.withLock { $0[key]?.calls ?? [] } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeAPI.self]
        return URLSession(configuration: configuration)
    }

    private let stopped = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let call = Call(request: request, body: body)
        let key = call.header("x-api-key") ?? call.header("x-goog-api-key") ?? call.header("authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let found = Self.scripts.withLock { scripts -> (Script, Int)? in
            guard scripts[key] != nil else { return nil }
            scripts[key]!.calls.append(call)
            return (scripts[key]!.script, scripts[key]!.calls.count)
        }
        guard let (script, number) = found else { finish(.error(.userAuthenticationRequired)); return }
        finish(script(call, number))
    }

    private func finish(_ reply: Reply) {
        func respond(_ status: Int, _ headers: [String: String]) {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        }
        switch reply {
        case .never: break
        case .error(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .data(let status, let data, let headers):
            respond(status, headers.merging(["content-type": "application/json"]) { a, _ in a })
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let text, let chunk, let pause, let broken):
            respond(200, ["content-type": "text/event-stream"])
            send(Data(text.utf8), chunk, pause, broken)
        }
    }

    /// Schedules pauses on the shared URLProtocol run loop to avoid blocking other tests.
    private func send(_ bytes: Data, _ chunk: Int, _ pause: TimeInterval, _ broken: URLError.Code?) {
        func later(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
            RunLoop.current.add(Timer(timeInterval: delay, repeats: false) { _ in work() }, forMode: .default)
        }
        guard !stopped.withLock(\.self) else { return }
        var rest = bytes[...]
        repeat {
            client?.urlProtocol(self, didLoad: Data(rest.prefix(chunk)))
            rest = rest.dropFirst(chunk)
        } while pause == 0 && !rest.isEmpty
        if !rest.isEmpty {
            let left = Data(rest)
            later(pause) { self.send(left, chunk, pause, broken) }
        } else if let broken {
            // Allow delivered bytes to flush before injecting the error.
            later(0.05) { self.client?.urlProtocol(self, didFailWithError: URLError(broken)) }
        } else { client?.urlProtocolDidFinishLoading(self) }
    }
}

// MARK: - Request validation

enum Strict {
    static func check(_ call: FakeAPI.Call, _ provider: Provider, _ api: CatalogModel.API) {
        let body = call.json
        #expect(call.request.httpMethod == "POST")
        #expect(call.header("content-type") == "application/json")
        #expect(!call.url.contains("key="), "keys never go into the address")
        for name in ["temperature", "top_p", "top_k"] { #expect(body[name] == nil, "current models reject \(name)") }
        if provider == .openCode {
            #expect(call.header("authorization")?.hasPrefix("Bearer ") == true)
            #expect(call.header("x-opencode-session")?.hasPrefix("ses_") == true)
            #expect(call.header("x-api-key") == nil && call.header("x-goog-api-key") == nil && call.header("anthropic-beta") == nil)
        }
        switch api {
        case .messages: messages(call, body, provider)
        case .responses: responses(call, body, provider)
        case .chatCompletions: chat(call, body)
        case .gemini: gemini(call, body, provider)
        case .transcription: Issue.record("not a text API")
        }
    }

    private static func keys(_ json: JSON?) -> Set<String> {
        guard case .object(let members)? = json else { return [] }
        #expect(Set(members.map(\.key)).count == members.count)
        return Set(members.map(\.key))
    }

    private static func messages(_ call: FakeAPI.Call, _ body: JSON, _ provider: Provider) {
        if provider == .anthropic {
            #expect(call.url == "https://api.anthropic.com/v1/messages")
            #expect(call.header("anthropic-version") == "2026-10-21")
            #expect(call.header("x-api-key") != nil && call.header("authorization") == nil)
            #expect((body["fallbacks"] == "default") == (call.header("anthropic-beta") == "server-side-fallback-2026-07-01"))
        } else {
            #expect(call.url == "https://opencode.ai/inference/anthropic/v1/messages")
            #expect(body["fallbacks"] == nil)
        }
        #expect(keys(body).isSubset(of: ["model", "max_tokens", "stream", "system", "messages", "output_config", "thinking", "fallbacks"]))
        #expect(body["model"]?.string?.isEmpty == false && body["max_tokens"]?.int ?? 0 > 0 && body["stream"] == true)
        #expect(body["messages"]?.array?.count == 1 && body["messages"]?[0]?["role"] == "user")
        let content = body["messages"]?[0]?["content"]?.array ?? []
        #expect(body["system"]?.array?.count == 1 && !content.isEmpty)
        for block in (body["system"]?.array ?? []) + content {
            #expect(block["type"] == "text" && block["text"]?.string?.isBlank == false, "empty text blocks are refused")
            if let cache = block["cache_control"] { #expect(cache == ["type": "ephemeral"]) }
        }
        #expect(call.cacheMarks.count { $0 } <= 4 && call.cacheMarks.last == false)
        if let thinking = body["thinking"] { #expect(thinking == ["type": "adaptive"]) }
        if let output = body["output_config"] {
            #expect(keys(output).isSubset(of: ["effort", "format"]))
            if let effort = output["effort"]?.string { #expect(["low", "medium", "high"].contains(effort)) }
            if let format = output["format"] {
                #expect(keys(format) == ["type", "schema"] && format["type"] == "json_schema")
                schema(format["schema"], allowing: [])
            }
        }
    }

    private static func responses(_ call: FakeAPI.Call, _ body: JSON, _ provider: Provider) {
        #expect(call.url == (provider == .openAI ? "https://api.openai.com/v1/responses" : "https://opencode.ai/inference/openai/v1/responses"))
        #expect(call.header("authorization")?.hasPrefix("Bearer ") == true)
        #expect(keys(body).isSubset(of: ["model", "instructions", "input", "stream", "store", "max_output_tokens", "text", "reasoning"]))
        #expect(body["stream"] == true && body["store"] == false && body["input"]?.string?.isEmpty == false)
        if let format = body["text"]?["format"] {
            #expect(keys(format) == ["type", "name", "strict", "schema"] && format["type"] == "json_schema" && format["strict"] == true)
            #expect(format["name"]?.string?.wholeMatch(of: /[A-Za-z0-9_-]{1,64}/) != nil)
            schema(format["schema"], allowing: ["maxItems"])
        }
        if let effort = body["reasoning"]?["effort"]?.string { #expect(["low", "medium", "high"].contains(effort)) }
    }

    private static func chat(_ call: FakeAPI.Call, _ body: JSON) {
        #expect(call.url == "https://opencode.ai/inference/openai/v1/chat/completions")
        #expect(keys(body).isSubset(of: ["model", "messages", "stream", "stream_options", "max_tokens", "response_format", "reasoning_effort"]))
        #expect(["low", "medium", "high", nil].contains(body["reasoning_effort"]?.string))
        #expect(body["messages"]?.array?.compactMap { $0["role"]?.string } == ["system", "user"])
        #expect(body["stream_options"] == ["include_usage": true])
        if let format = body["response_format"] {
            #expect(format["type"] == "json_schema" && keys(format["json_schema"]) == ["name", "strict", "schema"])
            schema(format["json_schema"]?["schema"], allowing: ["maxItems"])
        }
    }

    private static func gemini(_ call: FakeAPI.Call, _ body: JSON, _ provider: Provider) {
        let base = provider == .gemini ? #"https://generativelanguage\.googleapis\.com"# : #"https://opencode\.ai/inference/google"#
        #expect(call.url.range(of: "^" + base + #"/v1beta/models/[a-z0-9.-]+:streamGenerateContent\?alt=sse$"#, options: .regularExpression) != nil)
        if provider == .gemini { #expect(call.header("x-goog-api-key") != nil && call.header("authorization") == nil) }
        #expect(keys(body) == ["system_instruction", "contents", "generationConfig"])
        #expect(body["contents"]?[0]?["role"] == "user" && body["contents"]?[0]?["parts"]?[0]?["text"]?.string?.isEmpty == false)
        #expect(body["system_instruction"]?["parts"]?[0]?["text"]?.string?.isEmpty == false)
        let config = body["generationConfig"]
        #expect(keys(config).isSubset(of: ["maxOutputTokens", "responseFormat"]))
        if let format = config?["responseFormat"] {
            #expect(keys(format) == ["text"] && keys(format["text"]) == ["mimeType", "schema"] && format["text"]?["mimeType"] == "APPLICATION_JSON")
            schema(format["text"]?["schema"], allowing: ["maxItems"])
        }
    }

    private static func schema(_ json: JSON?, allowing extra: Set<String>, isRoot: Bool = true) {
        guard let json else { Issue.record("no schema"); return }
        #expect(keys(json).isSubset(of: Set(["type", "description", "properties", "required", "additionalProperties", "items", "enum"]).union(extra)))
        if isRoot { #expect(json["type"] == "object") }
        switch json["type"] {
        case "object":
            #expect(json["additionalProperties"] == false)
            guard case .object(let properties)? = json["properties"] else { Issue.record("object without properties"); return }
            #expect(json["required"]?.array == properties.map { .string($0.key) })
            for property in properties { schema(property.value, allowing: extra, isRoot: false) }
        case "array": schema(json["items"], allowing: extra, isRoot: false)
        case "string", ["string", "null"]: break
        default: Issue.record("unexpected type \(json["type"]?.text ?? "none")")
        }
    }
}

// MARK: - Realistic streams

enum SSE {
    static func pieces(_ text: String, _ size: Int = 11) -> [String] {
        var out: [String] = [], rest = text[...]
        while !rest.isEmpty { out.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
        return out
    }
    private static func events(_ events: [(String?, JSON)], newline: String = "\n") -> String {
        events.map { name, data in (name.map { "event: \($0)" + newline } ?? "") + "data: \(data.text)" + newline + newline }.joined()
    }

    static func anthropic(_ text: String, stop: String = "end_turn", model: String = "claude-opus-5-6", ends: Bool = true, newline: String = "\n") -> String {
        var list: [(String?, JSON)] = [
            ("message_start", ["type": "message_start", "message": ["id": "msg_1", "type": "message", "role": "assistant", "content": [], "model": .string(model),
                "stop_reason": .null, "stop_sequence": .null, "usage": ["input_tokens": 100, "cache_creation_input_tokens": 20, "cache_read_input_tokens": 3, "output_tokens": 1]]]),
            ("content_block_start", ["type": "content_block_start", "index": 0, "content_block": ["type": "thinking", "thinking": "", "signature": ""]]),
            ("ping", ["type": "ping"]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "thinking_delta", "thinking": ""]]),
            ("content_block_delta", ["type": "content_block_delta", "index": 0, "delta": ["type": "signature_delta", "signature": "EqQB"]]),
            ("content_block_stop", ["type": "content_block_stop", "index": 0]),
            ("content_block_start", ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]]),
        ]
        list += pieces(text).map { ("content_block_delta", ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": .string($0)]]) }
        if ends {
            list += [("content_block_stop", ["type": "content_block_stop", "index": 1]),
                     ("message_delta", ["type": "message_delta", "delta": ["stop_reason": .string(stop), "stop_sequence": .null], "usage": ["output_tokens": 55]]),
                     ("message_stop", ["type": "message_stop"])]
        }
        return events(list, newline: newline)
    }

    static func responses(_ text: String, model: String = "gpt-6.2-sol", last: JSON? = nil) -> String {
        var list: [(String?, JSON)] = [
            ("response.created", ["type": "response.created", "response": ["id": "resp_1", "object": "response", "status": "in_progress", "error": .null, "incomplete_details": .null, "model": .string(model), "output": [], "usage": .null], "sequence_number": 0]),
            ("response.in_progress", ["type": "response.in_progress", "response": ["id": "resp_1", "status": "in_progress", "error": .null, "model": .string(model), "usage": .null], "sequence_number": 1]),
            ("response.output_item.added", ["type": "response.output_item.added", "output_index": 0, "item": ["id": "rs_1", "type": "reasoning", "summary": []], "sequence_number": 2]),
        ]
        list += pieces(text).map { ("response.output_text.delta", ["type": "response.output_text.delta", "item_id": "msg_1", "output_index": 1, "content_index": 0, "delta": .string($0), "logprobs": []]) }
        list.append((last?["type"]?.string ?? "response.completed", last ?? ["type": "response.completed", "response": ["id": "resp_1", "status": "completed", "error": .null,
            "incomplete_details": .null, "model": .string(model), "usage": ["input_tokens": 120, "input_tokens_details": ["cached_tokens": 0], "output_tokens": 60, "total_tokens": 180]]]))
        return ": keep-alive\n\n" + events(list)
    }
    static func incomplete(_ reason: String) -> JSON {
        ["type": "response.incomplete", "response": ["id": "resp_1", "status": "incomplete", "error": .null, "incomplete_details": ["reason": .string(reason)], "usage": ["input_tokens": 1, "output_tokens": 2]]]
    }
    static func failed(_ code: String) -> JSON {
        ["type": "response.failed", "response": ["id": "resp_1", "status": "failed", "error": ["code": .string(code), "message": "SECRET server text"], "usage": .null]]
    }

    static func chat(_ text: String, finish: String = "stop", ends: Bool = true) -> String {
        var list: [(String?, JSON)] = [(nil, ["id": "c1", "object": "chat.completion.chunk", "model": "glm-5.3", "choices": [["index": 0, "delta": ["role": "assistant", "content": "", "reasoning_content": "hmm"], "finish_reason": .null]]])]
        list += pieces(text).map { (nil, ["id": "c1", "object": "chat.completion.chunk", "model": "glm-5.3", "choices": [["index": 0, "delta": ["content": .string($0)], "finish_reason": .null]]]) }
        guard ends else { return events(list) }
        list.append((nil, ["id": "c1", "model": "glm-5.3", "choices": [["index": 0, "delta": [:], "finish_reason": .string(finish)]]]))
        list.append((nil, ["id": "c1", "model": "glm-5.3", "choices": [], "usage": ["prompt_tokens": 90, "completion_tokens": 40, "cost": .double(0.004)]]))
        return events(list) + "data: [DONE]\n\n"
    }

    static func gemini(_ text: String, finish: String = "STOP", ends: Bool = true) -> String {
        var list: [(String?, JSON)] = [(nil, ["candidates": [["index": 0, "content": ["role": "model", "parts": [["text": "planning", "thought": true]]]]], "modelVersion": "gemini-helium"])]
        list += pieces(text, 40).map { (nil, ["candidates": [["index": 0, "content": ["role": "model", "parts": [["text": .string($0)]]]]], "usageMetadata": ["promptTokenCount": 80], "modelVersion": "gemini-helium"]) }
        if ends {
            list.append((nil, ["candidates": [["index": 0, "content": ["role": "model", "parts": [["text": ""]]], "finishReason": .string(finish)]],
                               "usageMetadata": ["promptTokenCount": 80, "candidatesTokenCount": 30, "thoughtsTokenCount": 12, "totalTokenCount": 122], "modelVersion": "gemini-helium"]))
        }
        return events(list, newline: "\r\n")
    }
}

// MARK: - Setup

/// In-memory `UserDefaults` stub for test isolation.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let values = Mutex<[String: Data]>([:])
    override func data(forKey name: String) -> Data? { values.withLock { $0[name] } }
    override func set(_ value: Any?, forKey name: String) { let data = value as? Data; values.withLock { $0[name] = data } }
    override func removeObject(forKey name: String) { values.withLock { $0[name] = nil } }
}

struct Bench: Sendable {
    let writer: AIWriter
    let key = "test-" + UUID().uuidString
    let keys: KeyStore
    let defaults = MemoryDefaults()

    init(_ providers: [Provider] = [.anthropic], idleTimeout: TimeInterval = 120,
         device: @escaping @Sendable (URL, [String]) async throws -> Transcript = { _, _ in Transcript(text: "device words", by: "On this device") },
         _ script: @escaping FakeAPI.Script) throws {
        keys = KeyStore(service: "marginalia-tests." + UUID().uuidString)
        for provider in providers { keys.remember(key, for: provider) }
        writer = AIWriter(session: FakeAPI.session(), keys: keys, defaults: defaults, idleTimeout: idleTimeout, deviceTranscriber: device)
        FakeAPI.install(key, script)
    }

    var calls: [FakeAPI.Call] { FakeAPI.calls(key).filter { $0.request.httpMethod == "POST" } }
}

enum Lists {
    static let anthropic: JSON = ["data": .array([claude("claude-opus-5-6", "Claude Opus 5.6"), claude("claude-sonnet-5-6", "Claude Sonnet 5.6"), claude("claude-haiku-4-5-20251001", "Claude Haiku 4.5", adaptive: false),
                                                  claude("claude-opus-4-5-20251101", "Claude Opus 4.5", lifecycle: "deprecated")]), "has_more": false]
    static func claude(_ id: String, _ name: String, adaptive: Bool = true, lifecycle: String = "active") -> JSON {
        let yes: JSON = ["supported": true], maybe: JSON = ["supported": .bool(adaptive)]
        return ["type": "model", "id": .string(id), "display_name": .string(name), "lifecycle": .string(lifecycle), "max_input_tokens": 1_000_000, "max_tokens": 128_000,
                "capabilities": ["structured_outputs": yes, "effort": ["supported": .bool(adaptive), "low": maybe, "medium": maybe, "high": maybe], "thinking": ["supported": true, "types": ["adaptive": maybe]]]]
    }
    static let openAI: JSON = ["object": "list", "has_more": false, "data": .array(
        ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-luna", "gpt-5.4-mini", "gpt-transcribe", "gpt-live-transcribe", "gpt-image-2.5-sunburst", "text-embedding-3-large",
         "gpt-6.2-cyber", "gpt-live-1.1", "gpt-5.5-pro", "omni-moderation-latest", "gpt-6.2-sol-2026-11-17", "sora-3", "gpt-4.1"].map(gpt) +
        ["whisper-1", "gpt-4o-transcribe", "gpt-5.1", "gpt-5.3-codex"].map { gpt($0, shutdown: "2027-02-26") })]
    static func gpt(_ id: String) -> JSON { gpt(id, shutdown: nil) }
    static func gpt(_ id: String, shutdown: String?) -> JSON {
        ["id": .string(id), "object": "model", "created": 1_786_935_002, "owned_by": "openai", "shutdown_date": shutdown.map(JSON.string) ?? .null]
    }
    static let gemini: JSON = ["models": .array([("gemini-4-carbon", "Gemini Carbon"), ("gemini-4-neon", "Gemini Neon"), ("gemini-helium", "Gemini Helium"), ("gemini-3.8-flash", "Gemini 3.8 Flash"),
        ("gemini-4-argon", "Gemini 4"), ("gemini-nano-banana-3", "Nano Banana 3"), ("gemini-3.8-flash-tts", "TTS"), ("gemini-2.5-flash", "Gemini 2.5 Flash"), ("gemini-transcribe-1", "Transcribe"), ("gemma-4", "Gemma")].map {
            ["name": .string("models/" + $0.0), "displayName": .string($0.1), "inputTokenLimit": 1_048_576, "outputTokenLimit": 65_536, "supportedGenerationMethods": ["generateContent", "countTokens"]]
        } + [["name": "models/gemini-embedding-2", "displayName": "Embedding", "supportedGenerationMethods": ["embedContent"]]])]
    static let openCode: JSON = ["object": "list", "data": .array([
        zen("claude-opus-5-6", "Claude Opus 5.6", "messages", structured: nil), zen("qwen3.6-plus", "Qwen3.6 Plus", "messages", structured: nil), zen("gpt-6.2-sol", "GPT-6.2 Sol", "responses"),
        zen("gemini-helium", "Gemini Helium", "generate-content"), zen("glm-5.3", "GLM-5.3", "chat-completions"), zen("minimax-m3", "MiniMax M3", "chat-completions", structured: nil),
        zen("big-pickle", "Big Pickle", "chat-completions", price: 0), zen("hy4-flash-free", "Hy4 flash Free", "chat-completions", price: 0), zen("gpt-5.5-pro", "GPT-5.5 Pro", "responses", structured: false),
        zen("gpt-transcribe", "GPT Transcribe", "transcriptions", type: "transcription"), zen("voyage-4", "Voyage 4", "embeddings", type: "embedding"), zen("seedream-5.5", "Seedream", "images", type: "image"),
        zen("jev-1.14", "Jev", "systemone", type: "decision"),
    ])]
    static func zen(_ id: String, _ name: String, _ api: String, type: String = "chat", price: Double = 2, structured: Bool? = true) -> JSON {
        ["id": .string(id), "object": "model", "name": .string(name), "type": .string(type), "limit": ["context": 1_050_000, "input": 922_000, "output": 128_000],
         "cost": ["text": ["input": ["price": .double(price)]]], "capabilities": structured.map { ["structured_output": .bool($0), "reasoning": ["supported": true, "effort": ["low", "medium", "high", "max"]]] } ?? ["reasoning": ["supported": true, "effort": ["low", "medium", "high"]]],
         "api": .object([.init(key: api, value: ["base_url": "https://opencode.ai/inference/x"])]), "release_date": "2026-12-01"]
    }
    static func go(_ call: FakeAPI.Call) -> FakeAPI.Reply? {
        switch call.url {
        case "https://opencode.ai/inference/go/v1/usage": .json(200, ["usage": ["monthly": ["status": "ok", "percent": 17]]])
        case "https://opencode.ai/inference/go/v1/models": .json(200, ["data": .array([
            zen("iceman-contributor-free", "Iceman Contributor Free", "chat-completions", price: 0, structured: nil), zen("kimi-k3", "Kimi K3", "chat-completions"),
            zen("deepseek-v4.1-flash-fast", "DeepSeek V4.1 Flash Fast", "chat-completions"), zen("deepseek-v4.1-flash", "DeepSeek V4.1 Flash", "chat-completions"),
            zen("claude-haiku-5-5", "Claude Haiku 5.5", "messages"), zen("subq-savant-1.4-free", "SubQ Savant 1.4 Free", "responses", price: 0),
            zen("text-embedding-3-small", "Embedding", "embeddings", type: "embedding")])])
        default: nil
        }
    }

    static func reply(_ call: FakeAPI.Call) -> FakeAPI.Reply? {
        guard call.request.httpMethod == "GET" else { return nil }
        switch call.request.url!.host()! {
        case "api.anthropic.com":
            #expect(call.url == "https://api.anthropic.com/v1/models?limit=1000&lifecycle%5B%5D=active")
            #expect(call.header("anthropic-version") == "2026-10-21")
            return .json(200, anthropic)
        case "api.openai.com": #expect(call.url == "https://api.openai.com/v1/models"); return .json(200, openAI)
        case "opencode.ai":
            #expect(call.header("x-opencode-session")?.hasPrefix("ses_") == true)
            if call.url == "https://opencode.ai/inference/go/v1/usage" {
                return .json(403, ["type": "error", "error": ["type": "EntitlementError", "message": "OpenCode Go subscription required."]])
            }
            #expect(call.url == "https://opencode.ai/inference/v1/models")
            return .json(200, openCode)
        default: #expect(call.url == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000"); return .json(200, gemini)
        }
    }
}
