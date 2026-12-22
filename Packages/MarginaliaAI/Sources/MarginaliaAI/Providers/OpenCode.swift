import Foundation

/// OpenCode routing: Console (pay-as-you-go) vs Go (subscription) gateways.
enum OpenCode {
    static let console = "https://opencode.ai/inference"
    static let go = console + "/go"
    /// Sticky session ID so the gateway can reuse prompt caches.
    private static let session = "ses_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")

    /// Probes `/go/v1/usage`: 200 selects Go gateway, 403 falls back to Console.
    static func gateway(for key: String, session: URLSession) async throws -> String {
        var request = URLRequest(url: URL(string: go + "/v1/usage")!, timeoutInterval: 30)
        for (name, value) in headers(key) { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        let http = response as? HTTPURLResponse
        switch http?.statusCode {
        case 200: return go
        case 403: return console
        default: throw Failure.http(http?.statusCode ?? 0, headers: http, body: data, provider: .openCode, model: nil)
        }
    }

    static func headers(_ key: String) -> [String: String] {
        ["authorization": "Bearer " + key, "x-opencode-session": session]
    }

    /// Heuristic API format for unlisted model IDs.
    static func likelyAPI(for id: String) -> CatalogModel.API {
        if id.hasPrefix("claude") { .messages } else if id.hasPrefix("gemini") { .gemini } else if id.hasPrefix("gpt") { .responses } else { .chatCompletions }
    }
}

extension CatalogModel {
    var openCodeGateway: String { gateway ?? OpenCode.console }
}
