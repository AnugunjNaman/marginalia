import Foundation
import MarginaliaCore

struct OpenAIResponses: WireFormat {
    static func headers(_ key: String) -> [String: String] { ["authorization": "Bearer " + key] }

    static func request(_ request: LLMRequest, key: String) -> URLRequest {
        var body: [JSON.Member] = [
            .init(key: "model", value: .string(request.model.info.modelID)),
            .init(key: "instructions", value: .string(request.instructionsWithSchema)),
            .init(key: "input", value: .string(request.material)),
            .init(key: "stream", value: true),
            // Disable OpenAI's 30-day response retention.
            .init(key: "store", value: false),
            .init(key: "max_output_tokens", value: .int(request.maxTokens)),
        ]
        if let shape = request.shape, request.model.hasSchemaMode {
            body.append(.init(key: "text", value: ["format": [
                "type": "json_schema", "name": .string(shape.name), "strict": true, "schema": shape.schema.json(.openAI),
            ]]))
        }
        if let effort = request.effort, request.model.efforts.contains(effort.rawValue) {
            body.append(.init(key: "reasoning", value: ["effort": .string(effort.rawValue)]))
        }
        return request.model.info.provider == .openAI
            ? .post("https://api.openai.com/v1/responses", headers: headers(key), body: .object(body))
            : .post(request.model.openCodeGateway + "/openai/v1/responses", headers: OpenCode.headers(key), body: .object(body))
    }

    mutating func read(_ event: JSON, into reply: inout LLMReply) throws {
        let response = event["response"]
        if let model = response?["model"]?.string { reply.model = model }
        if let usage = response?["usage"], !usage.isNull {
            reply.inputTokens = usage["input_tokens"]?.int ?? 0
            reply.outputTokens = usage["output_tokens"]?.int ?? 0
        }
        switch event["type"]?.string {
        case "response.output_text.delta": reply.text += event["delta"]?.string ?? ""
        case "response.refusal.delta", "response.refusal.done": reply.stop = .refused
        case "response.completed": if reply.stop == nil { reply.stop = .done }
        case "response.incomplete":
            reply.stop = response?["incomplete_details"]?["reason"]?.string == "content_filter" ? .refused : .truncated
        case "response.failed": throw failure(response?["error"] ?? .null, reply)
        case "error": throw failure(event, reply)
        default: break
        }
    }

    private func failure(_ error: JSON, _ reply: LLMReply) -> StreamError {
        let status = switch error["code"]?.string ?? "" {
        case "rate_limit_exceeded", "slow_down", "insufficient_quota": 429
        case "context_length_exceeded", "invalid_prompt": 400
        default: 500
        }
        return StreamError(error: ["code": .int(status), "type": error["code"] ?? .null, "message": error["message"] ?? .null])
    }
}

/// OpenAI Chat Completions format (used for open models on OpenCode).
struct ChatCompletions: WireFormat {
    static func request(_ request: LLMRequest, key: String) -> URLRequest {
        var body: [JSON.Member] = [
            .init(key: "model", value: .string(request.model.info.modelID)),
            .init(key: "messages", value: [
                ["role": "system", "content": .string(request.instructionsWithSchema)],
                ["role": "user", "content": .string(request.material)],
            ]),
            .init(key: "stream", value: true),
            .init(key: "stream_options", value: ["include_usage": true]),
            .init(key: "max_tokens", value: .int(request.maxTokens)),
        ]
        if let shape = request.shape, request.model.hasSchemaMode {
            body.append(.init(key: "response_format", value: ["type": "json_schema", "json_schema": [
                "name": .string(shape.name), "strict": true, "schema": shape.schema.json(.openAI),
            ]]))
        }
        // Only send reasoning_effort when the model advertises support for it.
        if let effort = request.effort, request.model.efforts.contains(effort.rawValue) {
            body.append(.init(key: "reasoning_effort", value: .string(effort.rawValue)))
        }
        return .post(request.model.openCodeGateway + "/openai/v1/chat/completions", headers: OpenCode.headers(key), body: .object(body))
    }

    mutating func read(_ event: JSON, into reply: inout LLMReply) throws {
        if let model = event["model"]?.string, !model.isEmpty { reply.model = model }
        if let usage = event["usage"], !usage.isNull {
            reply.inputTokens = usage["prompt_tokens"]?.int ?? 0
            reply.outputTokens = usage["completion_tokens"]?.int ?? 0
        }
        guard let choice = event["choices"]?[0] else { return }
        reply.text += choice["delta"]?["content"]?.string ?? ""
        if choice["delta"]?["refusal"]?.string?.isEmpty == false { reply.stop = .refused }
        switch choice["finish_reason"]?.string {
        case nil: break
        case "length": reply.stop = .truncated
        case "content_filter": reply.stop = .refused
        default: if reply.stop == nil { reply.stop = .done }
        }
    }
}
