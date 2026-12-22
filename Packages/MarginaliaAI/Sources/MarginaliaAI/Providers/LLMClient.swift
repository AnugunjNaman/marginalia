import Foundation
import MarginaliaCore

struct LLMRequest: Sendable {
    struct Shape: Sendable {
        var name: String
        var schema: Schema
    }
    enum Effort: String, Sendable { case low, medium, high }
    struct Shared: Sendable {
        var text: String
        /// Enables Anthropic ephemeral cache breakpoint at this block.
        var isCached = false
    }

    var model: CatalogModel
    var instructions: String
    /// Stable prefix blocks sent before `input` for prompt caching.
    var shared: [Shared] = []
    var input: String
    var shape: Shape?
    var maxTokens = 32_000
    var effort: Effort?

    /// Concatenated `shared` + `input` for providers with automatic prefix caching.
    var material: String { shared.map(\.text).joined() + input }

    /// Appends the JSON schema to `instructions` when the model lacks native schema mode.
    var instructionsWithSchema: String {
        guard let shape, !model.hasSchemaMode else { return instructions }
        return instructions + "\n\nAnswer with one JSON object that follows this JSON Schema, and nothing else:\n" + shape.schema.json(.openAI).text
    }
}

struct LLMReply: Sendable {
    enum Stop: Sendable, Equatable {
        case done
        case truncated
        case malformed
        case refused
    }
    var text = ""
    /// Actual serving model ID (may differ from requested on fallback).
    var model: String
    var stop: Stop?
    var inputTokens = 0
    var outputTokens = 0
}

/// `onText` receives cumulative text as chunks arrive.
protocol LLMClient: Sendable {
    func answer(_ request: LLMRequest, key: String, onText: (String) -> Void) async throws -> LLMReply
}

protocol WireFormat: Sendable {
    init()
    static func request(_ request: LLMRequest, key: String) -> URLRequest
    mutating func read(_ event: JSON, into reply: inout LLMReply) throws
}

struct StreamError: Error {
    var error: JSON
}

struct StreamingClient<Format: WireFormat>: LLMClient {
    var session: URLSession
    var idleTimeout: TimeInterval

    func answer(_ request: LLMRequest, key: String, onText: (String) -> Void) async throws -> LLMReply {
        let provider = request.model.info.provider
        var http = Format.request(request, key: key)
        http.timeoutInterval = idleTimeout
        var format = Format()
        var reply = LLMReply(model: request.model.info.modelID)
        do {
            let (bytes, response) = try await session.bytes(for: http, delegate: NoRedirects())
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw Failure.http(status, headers: response as? HTTPURLResponse, body: try await bytes.start(64_000),
                                   provider: provider, model: request.model.info.name)
            }
            var events = SSEReader()
            var length = 0
            var last: UInt8 = 0
            for try await byte in bytes {
                guard let data = events.read(byte, after: last) else { last = byte; continue }
                last = byte
                guard let event = JSON(data) else { continue }      // "[DONE]" and comments
                if let error = event["error"], !error.isNull, event["type"]?.string.map({ $0 == "error" }) ?? true {
                    throw Failure.streamed(error, provider: provider, model: request.model.info.name)
                }
                try format.read(event, into: &reply)
                if reply.text.utf8.count != length { length = reply.text.utf8.count; onText(reply.text) }
            }
            if let data = events.finish(), let event = JSON(data) { try format.read(event, into: &reply) }
        } catch let error as StreamError {
            throw Failure.streamed(error.error, provider: provider, model: request.model.info.name)
        } catch {
            throw Failure.transport(error, provider: provider)
        }
        try Task.checkCancellation()
        guard reply.stop != nil else {
            throw AppFailure(.temporary, "The connection to \(provider.title) closed before the answer was finished.")
        }
        return reply
    }
}

struct SSEReader {
    private var line: [UInt8] = []
    private var data: [UInt8] = []

    /// Returns completed event payload bytes; handles LF, CR, and CRLF.
    mutating func read(_ byte: UInt8, after previous: UInt8) -> [UInt8]? {
        if byte == 0x0A, previous == 0x0D { return nil }
        guard byte == 0x0A || byte == 0x0D else { line.append(byte); return nil }
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty { return finish() }
        if line.starts(with: "data:".utf8) {
            if !data.isEmpty { data.append(0x0A) }
            data.append(contentsOf: line.dropFirst(line.count > 5 && line[5] == 0x20 ? 6 : 5))
        }
        return nil
    }

    mutating func finish() -> [UInt8]? {
        defer { data.removeAll(keepingCapacity: true) }
        return data.isEmpty ? nil : data
    }
}

/// Blocks HTTP redirects so API keys are never forwarded to another host.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

extension URLSession.AsyncBytes {
    func start(_ limit: Int) async throws -> Data {
        var data = Data()
        for try await byte in self {
            data.append(byte)
            if data.count >= limit { break }
        }
        return data
    }
}

extension URLRequest {
    static func post(_ url: String, headers: [String: String], body: JSON) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = body.data
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("text/event-stream", forHTTPHeaderField: "accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }
}
