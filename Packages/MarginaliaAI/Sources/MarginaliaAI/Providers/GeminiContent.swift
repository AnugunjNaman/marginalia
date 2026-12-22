import Foundation
import MarginaliaCore

struct GeminiContent: WireFormat {
    static func headers(_ key: String) -> [String: String] { ["x-goog-api-key": key] }

    static func request(_ request: LLMRequest, key: String) -> URLRequest {
        var config: [JSON.Member] = [.init(key: "maxOutputTokens", value: .int(request.maxTokens))]
        if let shape = request.shape, request.model.hasSchemaMode {
            config.append(.init(key: "responseFormat", value: ["text": ["mimeType": "APPLICATION_JSON", "schema": shape.schema.json(.gemini)]]))
        }
        let body: JSON = [
            "system_instruction": ["parts": [["text": .string(request.instructionsWithSchema)]]],
            "contents": [["role": "user", "parts": [["text": .string(request.material)]]]],
            "generationConfig": .object(config),
        ]
        let path = "/v1beta/models/\(request.model.info.modelID):streamGenerateContent?alt=sse"
        return request.model.info.provider == .gemini
            ? .post("https://generativelanguage.googleapis.com" + path, headers: headers(key), body: body)
            : .post(request.model.openCodeGateway + "/google" + path, headers: OpenCode.headers(key), body: body)
    }

    mutating func read(_ event: JSON, into reply: inout LLMReply) throws {
        if let model = event["modelVersion"]?.string { reply.model = model }
        if let usage = event["usageMetadata"] {
            reply.inputTokens = usage["promptTokenCount"]?.int ?? reply.inputTokens
            reply.outputTokens = (usage["candidatesTokenCount"]?.int ?? 0) + (usage["thoughtsTokenCount"]?.int ?? 0)
        }
        if event["promptFeedback"]?["blockReason"]?.string != nil { reply.stop = .refused }
        guard let candidate = event["candidates"]?[0] else { return }
        for part in candidate["content"]?["parts"]?.array ?? [] where part["thought"]?.bool != true {
            reply.text += part["text"]?.string ?? ""
        }
        switch candidate["finishReason"]?.string {
        case nil, "FINISH_REASON_UNSPECIFIED": break
        case "STOP": reply.stop = .done
        case "MAX_TOKENS", "CONTINUATION": reply.stop = .truncated
        case "SAFETY", "RECITATION", "LANGUAGE", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "ESCALATION", "PUP_LIMITED_DISABLED": reply.stop = .refused
        default: reply.stop = .malformed
        }
    }
}
