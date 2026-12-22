import Foundation
import MarginaliaCore
import Network
import Security
import Synchronization
import Testing
@testable import MarginaliaAI

@Suite struct ModelTests {
    @Test(arguments: [
        (Provider.anthropic, ["claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-4-5-20251001"], [String](), "claude-opus-5-6"),
        (.openAI, ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-luna", "gpt-5.4-mini"], ["gpt-transcribe"], "gpt-6.2-sol"),
        (.gemini, ["gemini-4-carbon", "gemini-4-neon", "gemini-helium", "gemini-3.8-flash"], [], "gemini-helium"),
        (.openCode, ["claude-opus-5-6", "qwen3.6-plus", "gpt-6.2-sol", "gemini-helium", "glm-5.3", "minimax-m3"], ["gpt-transcribe"], "claude-opus-5-6"),
    ]) func lists(_ provider: Provider, writes: [String], hears: [String], best: String) async throws {
        let bench = try Bench([provider]) { call, _ in Lists.reply(call)! }
        #expect(bench.writer.choice(for: .reading) == .init(provider: provider, modelID: best))
        let models = try await bench.writer.models(for: provider)
        #expect(models.filter { !$0.canTranscribe }.map(\.modelID) == writes)
        #expect(models.filter(\.canTranscribe).map(\.modelID) == hears)
        #expect(models.filter { !$0.canTranscribe }.allSatisfy { ($0.contextTokens ?? 0) >= 400_000 && $0.name != $0.modelID })
        #expect(bench.writer.choice(for: .ideas) == .init(provider: provider, modelID: best))
        #expect(bench.writer.choice(for: .transcription)?.modelID == hears.first)

        _ = try await bench.writer.models(for: provider)
        let asked = provider == .openCode ? 2 : 1
        #expect(FakeAPI.calls(bench.key).count == asked, "kept for a day")
        let later = AIWriter(session: FakeAPI.session(), keys: bench.keys, defaults: bench.defaults)
        #expect(try await later.models(for: provider) == models)
        #expect(FakeAPI.calls(bench.key).count == asked, "and across launches")
    }

    @Test func newerModelsWinWithinAFamily() {
        func best(_ ids: [String], _ provider: Provider) -> String? {
            Catalog.best(ids.map { CatalogModel(info: .init(provider: provider, modelID: $0, name: $0), api: .messages) }, provider, transcription: false)?.info.modelID
        }
        #expect(best(["claude-sonnet-6", "claude-opus-6", "claude-opus-6-1", "claude-haiku-7"], .anthropic) == "claude-opus-6-1")
        #expect(best(["claude-opus-6", "claude-opus-5-6"], .anthropic) == "claude-opus-5-6")
        #expect(best(["claude-something-9"], .anthropic) == "claude-something-9")
        #expect(best(["gpt-6.10-sol", "gpt-6.9-sol", "gpt-7-astra"], .openAI) == "gpt-6.10-sol")
        #expect(best(["gpt-8", "gpt-8-mini"], .openAI) == "gpt-8")
        #expect(best(["gemini-4-neon", "gemini-5-neon"], .gemini) == "gemini-5-neon")
        #expect(best([], .openAI) == nil)
    }

    @Test func choices() async throws {
        let bench = try Bench([.openAI, .gemini]) { call, _ in Lists.reply(call) ?? .stream(SSE.responses("{}")) }
        let writer = bench.writer
        #expect(writer.hasKey(.openAI) && writer.hasKey(.gemini) && !writer.hasKey(.anthropic))
        writer.setChoice(.init(provider: .gemini, modelID: "gemini-4-neon"), for: .ideas)
        #expect(writer.choice(for: .ideas)?.modelID == "gemini-4-neon" && writer.choice(for: .reading)?.provider == .openAI)
        writer.setChoice(.init(provider: .gemini, modelID: "gemini-4-neon"), for: .transcription)
        #expect(writer.choice(for: .transcription)?.provider == .openAI, "Gemini can't transcribe here, and its key must not go elsewhere")
        _ = try await writer.models(for: .openAI)
        writer.setChoice(.init(provider: .openAI, modelID: "gpt-6.2-sol"), for: .transcription)
        writer.setChoice(.init(provider: .openAI, modelID: "gpt-transcribe"), for: .research)
        #expect(writer.choice(for: .transcription)?.modelID == "gpt-transcribe" && writer.choice(for: .research)?.modelID == "gpt-6.2-sol")
        writer.setChoice(.onDevice, for: .transcription)
        #expect(writer.choice(for: .transcription)?.isOnDevice == true)
        writer.setChoice(.onDevice, for: .reading)
        #expect(writer.choice(for: .reading)?.isOnDevice == false, "only speech runs on this device")
        writer.setChoice(nil, for: .transcription)
        try writer.setKey(nil, for: .gemini)
        #expect(writer.choice(for: .ideas)?.provider == .openAI, "a pick without a key gives way")
        writer.setChoice(nil, for: .ideas)
        try writer.setKey(nil, for: .openAI)
        #expect(writer.choice(for: .reading) == nil && writer.choice(for: .transcription) == nil)
        await #expect { try await writer.models(for: .openAI) } throws: { ($0 as? AppFailure)?.kind == .needsKey }
        await #expect { try await writer.searchQueries(for: [.init(text: "x")], brief: "") } throws: { ($0 as? AppFailure)?.kind == .needsKey }
    }

    @Test func badKeyShowsUpInTheList() async throws {
        for provider in Provider.allCases {
            let bench = try Bench([provider]) { _, _ in .json(401, ["error": ["type": "authentication_error", "message": "Invalid credential"]]) }
            await #expect { try await bench.writer.models(for: provider) } throws: { ($0 as? AppFailure)?.kind == .badKey }
        }
    }

    @Test func worksWithoutAList() async throws {
        func failure(_ provider: Provider) async throws -> (AppFailure?, posts: Int) {
            let bench = try Bench([provider]) { call, _ in
                if call.request.httpMethod == "GET" { return .json(500, [:]) }
                return .json(404, ["error": ["type": "not_found_error", "message": "x"]])
            }
            bench.writer.setChoice(.init(provider: provider, modelID: "gpt-5.1"), for: .ideas)
            do { _ = try await bench.writer.searchQueries(for: [.init(text: "x")], brief: ""); return (nil, 0) } catch { return (error as? AppFailure, bench.calls.count) }
        }
        #expect(try await failure(.openAI).0?.message == "gpt-5.1 isn't available with your OpenAI key. Pick another model in Settings.")
        // OpenCode must resolve billing gateway from the list before sending requests.
        let blind = try await failure(.openCode)
        #expect(blind.0?.kind == .temporary && blind.posts == 0)
    }

    // MARK: - Checking a key

    private static func unknown(_ provider: Provider) -> FakeAPI.Reply {
        switch provider {
        case .anthropic: .json(401, Failures.claude("authentication_error"))
        case .openAI: .json(401, Failures.openAI("invalid_api_key"))
        case .gemini: .json(400, Failures.gemini(400, "INVALID_ARGUMENT", "API key not valid.", [["@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "API_KEY_INVALID"]]))
        case .openCode: .json(401, ["error": ["type": "authentication_error", "message": "Invalid credential"]])
        }
    }
    private static func limited(_ provider: Provider) -> FakeAPI.Reply {
        switch provider {
        case .anthropic: .json(403, Failures.claude("permission_error"))
        case .openAI: .json(403, ["error": ["message": "You have insufficient permissions for this operation. Missing scopes: api.model.read.", "type": "invalid_request_error", "code": .null]])
        case .gemini: .json(403, Failures.gemini(403, "PERMISSION_DENIED"))
        case .openCode: .json(403, Failures.claude("EntitlementError", "OpenCode Go subscription required."))
        }
    }

    @Test(arguments: Provider.allCases) func checkKey(_ provider: Provider) async throws {
        let bench = try Bench([provider]) { call, _ in Lists.reply(call)! }
        let models = try await bench.writer.models(for: provider)
        let before = FakeAPI.calls(bench.key).count

        func check(_ reply: FakeAPI.Reply) async throws -> AppFailure? {
            let key = "candidate-" + UUID().uuidString
            FakeAPI.install(key) { _, _ in reply }
            var found: AppFailure?
            do { try await bench.writer.checkKey("  \(key)\n", for: provider) } catch { found = try #require(error as? AppFailure) }
            let calls = FakeAPI.calls(key)
            let call = try #require(calls.first)
            #expect(calls.count == 1 && call.request.httpMethod == "GET" && call.body.isEmpty && !call.url.contains(key))
            switch provider {
            case .anthropic:
                #expect(call.url == "https://api.anthropic.com/v1/models?limit=1000&lifecycle%5B%5D=active" && call.header("x-api-key") == key && call.header("anthropic-version") == "2026-10-21")
            case .openAI: #expect(call.url == "https://api.openai.com/v1/models" && call.header("authorization") == "Bearer " + key)
            case .gemini: #expect(call.url == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000" && call.header("x-goog-api-key") == key)
            case .openCode:
                #expect(call.url == "https://opencode.ai/inference/go/v1/usage" && call.header("authorization") == "Bearer " + key && call.header("x-opencode-session")?.hasPrefix("ses_") == true)
            }
            #expect(found?.message.contains(key) != true)
            return found
        }

        #expect(try await check(.json(200, ["data": [], "models": []])) == nil)
        #expect(try await check(Self.limited(provider)) == nil, "known, but may not list models; for OpenCode, a Console key")
        #expect(try await check(.json(402, ["error": ["type": "billing_error", "message": "x"]])) == nil, "the right key, only out of credit")
        #expect(try await check(Self.unknown(provider))?.kind == .badKey)
        #expect(try await check(.json(429, ["error": ["type": "rate_limit_error", "message": "x"]], headers: ["retry-after": "7"])) == AppFailure(.temporary, "\(provider.title) is limiting how fast requests can be sent. Marginalia will try again.", retryAfter: 7))
        #expect(try await check(.json(529, ["error": ["type": "overloaded_error", "message": "x"]]))?.kind == .temporary)
        #expect(try await check(.error(.notConnectedToInternet))?.kind == .offline)
        for nonsense in ["", " \n", "two words", "a\r\nX-Evil: 1", "кey"] {
            await #expect("nothing is sent") { try await bench.writer.checkKey(nonsense, for: provider) } throws: { ($0 as? AppFailure)?.kind == .badKey }
        }

        #expect(bench.keys.key(provider) == bench.key && bench.writer.hasKey(provider))
        #expect(try await bench.writer.models(for: provider) == models && FakeAPI.calls(bench.key).count == before)
    }

    @Test func checkKeyWithoutASavedOneSavesNothing() async throws {
        let bench = try Bench([]) { _, _ in .never }
        FakeAPI.install("first-key-ever") { _, _ in .json(200, Lists.openAI) }
        try await bench.writer.checkKey("first-key-ever", for: .openAI)
        #expect(!bench.writer.hasKey(.openAI) && bench.defaults.data(forKey: "ai.models.2.openAI") == nil && bench.writer.choice(for: .reading) == nil)
    }

    @Test func keyThatMayNotListModels() async throws {
        for (provider, stream) in [(Provider.anthropic, SSE.anthropic("{\"queries\": [\"a b\"]}")), (.openAI, SSE.responses("{\"queries\": [\"a b\"]}")), (.gemini, SSE.gemini("{\"queries\": [\"a b\"]}"))] {
            let bench = try Bench([provider]) { call, _ in call.request.httpMethod == "GET" ? Self.limited(provider) : .stream(stream) }
            await #expect { try await bench.writer.models(for: provider) } throws: { ($0 as? AppFailure)?.kind == .other }
            #expect(try await bench.writer.searchQueries(for: [.init(text: "x")], brief: "") == ["a b"])
            #expect(bench.keys.key(provider) == bench.key)
        }
    }

    // MARK: - Keychain

    @Test func keychain() throws {
        let service = "marginalia-tests." + UUID().uuidString
        let store = KeyStore(service: service)
        defer { for provider in Provider.allCases { try? store.set(nil, for: provider) } }
        #expect(store.key(.gemini) == nil)
        try store.set("  first-key\n", for: .gemini)
        try store.set("second-key", for: .gemini)
        try store.set("other", for: .openAI)
        #expect(store.key(.gemini) == "second-key")
        #expect(KeyStore(service: service).key(.gemini) == "second-key", "read back from the Keychain itself")
        #expect(throws: AppFailure.self) { try store.set("two words", for: .gemini) }
        #expect(throws: AppFailure.self) { try store.set("line\r\nX-Evil: 1", for: .gemini) }
        #expect(store.key(.gemini) == "second-key")
        let clock = ContinuousClock()
        #expect(clock.measure { for _ in 0..<10_000 { _ = store.key(.gemini) } } < .seconds(1))
        try store.set("", for: .gemini)
        #expect(store.key(.gemini) == nil && KeyStore(service: service).key(.gemini) == nil && KeyStore(service: service).key(.openAI) == "other")
        try store.set(nil, for: .openAI)
        let left = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecMatchLimit: kSecMatchLimitAll] as CFDictionary, nil)
        #expect(left == errSecItemNotFound)
    }

    // MARK: - Real sockets

    private struct LocalFormat: WireFormat {
        static let port = Mutex<UInt16>(0)
        static func request(_ request: LLMRequest, key: String) -> URLRequest {
            .post("http://127.0.0.1:\(port.withLock(\.self))/", headers: AnthropicMessages.headers(key), body: ["model": "m"])
        }
        var inner = AnthropicMessages()
        mutating func read(_ event: JSON, into reply: inout LLMReply) throws { try inner.read(event, into: &reply) }
    }

    @Test func realSockets() async throws {
        let text = String(repeating: "steady words ", count: 12)
        let steady = SSE.anthropic("{\"tldr\": \"\(text)\"}")
        let connections = Mutex(0)
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            let number = connections.withLock { $0 += 1; return $0 }
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                func send(_ text: String) { connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in }) }
                send("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: \(number == 1 ? steady.utf8.count : 9_999)\r\n\r\n")
                switch number {
                case 1:
                    let bytes = Array(steady), size = bytes.count / 10 + 1
                    for part in 0..<10 {
                        Thread.sleep(forTimeInterval: 0.8)
                        send(String(bytes.dropFirst(part * size).prefix(size)))
                    }
                case 2: send("event: ping\ndata: {\"type\": \"ping\"}\n\n")
                default:
                    send(String(steady.prefix(300)))
                    Thread.sleep(forTimeInterval: 0.2)
                    connection.cancel()
                }
            }
        }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }
        LocalFormat.port.withLock { $0 = listener.port!.rawValue }

        let client = StreamingClient<LocalFormat>(session: AIWriter.makeSession(), idleTimeout: 5)
        let request = LLMRequest(model: Catalog.fallback(.anthropic, transcription: false)!, instructions: "", input: "")
        var arrivals: [ContinuousClock.Instant] = []
        #expect(try await client.answer(request, key: "k") { _ in arrivals.append(.now) }.text.contains("steady words"), "eight seconds in all, never five without a byte")
        #expect(try #require(arrivals.first).duration(to: #require(arrivals.last)) > .seconds(2), "text is passed on while it arrives, not at the end")
        await #expect { try await client.answer(request, key: "k") { _ in } } throws: { ($0 as? AppFailure)?.message.contains("stopped responding") == true }
        await #expect { try await client.answer(request, key: "k") { _ in } } throws: { ($0 as? AppFailure)?.kind == .temporary }
    }
}
