import Foundation
import MarginaliaCore

/// Anthropic Messages API (direct and via OpenCode).
struct AnthropicMessages: WireFormat {
    static let version = "2026-10-21"
    /// Enables server-side fallback to another Claude model on false-positive refusals.
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    private var blocks: [Int: String] = [:]

    static func headers(_ key: String) -> [String: String] { ["x-api-key": key, "anthropic-version": version] }

    static func request(_ request: LLMRequest, key: String) -> URLRequest {
        let model = request.model
        var body: [JSON.Member] = [
            .init(key: "model", value: .string(model.info.modelID)),
            .init(key: "max_tokens", value: .int(request.maxTokens)),
            .init(key: "stream", value: true),
        ]
        body.append(.init(key: "system", value: [["type": "text", "text": .string(request.instructionsWithSchema)]]))
        // Keep untrusted library context in the user message rather than the system prompt.
        let content: [JSON] = request.shared.map { part in
            part.isCached ? ["type": "text", "text": .string(part.text), "cache_control": ["type": "ephemeral"]] : ["type": "text", "text": .string(part.text)]
        } + [["type": "text", "text": .string(request.input)]]
        body.append(.init(key: "messages", value: [["role": "user", "content": .array(content)]]))

        var output: [JSON.Member] = []
        if let effort = request.effort, model.efforts.contains(effort.rawValue) {
            output.append(.init(key: "effort", value: .string(effort.rawValue)))
        }
        if let shape = request.shape, model.hasSchemaMode {
            output.append(.init(key: "format", value: ["type": "json_schema", "schema": shape.schema.json(.anthropic)]))
        }
        if !output.isEmpty { body.append(.init(key: "output_config", value: .object(output))) }
        if model.thinksAdaptively { body.append(.init(key: "thinking", value: ["type": "adaptive"])) }

        guard model.info.provider == .anthropic else {
            return .post(model.openCodeGateway + "/anthropic/v1/messages", headers: OpenCode.headers(key), body: .object(body))
        }
        var headers = headers(key)
        if hasFallback(model.info.modelID) {
            headers["anthropic-beta"] = fallbackBeta
            body.append(.init(key: "fallbacks", value: "default"))
        }
        return .post("https://api.anthropic.com/v1/messages", headers: headers, body: .object(body))
    }

    private static func hasFallback(_ id: String) -> Bool {
        id.wholeMatch(of: /claude-(?:(?:fable|opus)-5(?:-\d)?|sonnet-5-[56])/) != nil
    }

    mutating func read(_ event: JSON, into reply: inout LLMReply) throws {
        func count(_ usage: JSON?) {
            guard let usage else { return }
            let input = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { usage[$0]?.int }
            // Usage counts are cumulative; `message_delta` may omit input fields.
            if !input.isEmpty { reply.inputTokens = max(reply.inputTokens, input.reduce(0, +)) }
            if let output = usage["output_tokens"]?.int { reply.outputTokens = output }
        }
        switch event["type"]?.string {
        case "message_start":
            if let model = event["message"]?["model"]?.string { reply.model = model }
            count(event["message"]?["usage"])
        case "content_block_start":
            guard let block = event["content_block"], let index = event["index"]?.int else { return }
            if block["type"]?.string == "text" { blocks[index] = block["text"]?.string ?? "" }
            if block["type"]?.string == "fallback", let model = block["to"]?["model"]?.string { reply.model = model }
        case "content_block_delta":
            guard let index = event["index"]?.int, event["delta"]?["type"]?.string == "text_delta" else { return }
            let text = event["delta"]?["text"]?.string ?? ""
            blocks[index, default: ""] += text
            // Multi-block concatenation handles mid-stream fallback handoffs.
            if blocks.count == 1 { reply.text += text } else { reply.text = blocks.sorted { $0.key < $1.key }.map(\.value).joined() }
        case "message_delta":
            count(event["usage"])
            switch event["delta"]?["stop_reason"]?.string {
            case nil: break
            case "max_tokens", "model_context_window_exceeded": reply.stop = .truncated
            case "refusal": reply.stop = .refused
            case "schema_enforcement_failed": reply.stop = .malformed
            default: reply.stop = .done
            }
        default: break
        }
    }
}
