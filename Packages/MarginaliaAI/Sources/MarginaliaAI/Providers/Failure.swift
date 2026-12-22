import Foundation
import MarginaliaCore

/// Maps provider/network errors to `AppFailure`. Never forwards raw server messages (may echo keys or prompts).
enum Failure {
    static func http(_ status: Int, headers: HTTPURLResponse?, body: Data, provider: Provider, model: String?) -> AppFailure {
        let parsed = JSON(body)
        // Gemini wraps streaming errors in a JSON array.
        let error = parsed?["error"] ?? parsed?[0]?["error"] ?? .null
        return describe(status: status, error, wait: retryAfter(headers) ?? retryDelay(error), provider: provider, model: model,
                        canRetry: headers?.value(forHTTPHeaderField: "x-should-retry") != "false")
    }

    /// Maps in-stream errors (which lack an HTTP status) to `AppFailure`.
    static func streamed(_ error: JSON, provider: Provider, model: String?) -> AppFailure {
        let status = error["code"]?.int ?? {
            switch error["type"]?.string ?? "" {
            case "overloaded_error": 529
            case "rate_limit_error": 429
            case "authentication_error": 401
            case "billing_error": 402
            case "permission_error": 403
            case "not_found_error": 404
            case "request_too_large": 413
            case "invalid_request_error": 400
            default: 500
            }
        }()
        return describe(status: status, error, wait: retryDelay(error), provider: provider, model: model)
    }

    private static func describe(status: Int, _ error: JSON, wait: TimeInterval?, provider: Provider, model: String?, canRetry: Bool = true) -> AppFailure {
        let name = provider.title
        let details = error["details"]?.array ?? []
        let codes = Set([error["code"]?.string, error["type"]?.string, error["status"]?.string, error["details"]?["error_code"]?.string]
            .compactMap { $0?.lowercased() } + details.compactMap { $0["reason"]?.string?.lowercased() })
        let message = error["message"]?.string?.lowercased() ?? ""
        func has(_ words: String...) -> Bool { words.contains { word in codes.contains { $0.contains(word) } } }
        func says(_ words: String...) -> Bool { words.contains(where: message.contains) }

        if provider == .openCode, has("entitlementerror") || says("opencode go") {
            return AppFailure(.quota, "Your OpenCode Go plan doesn't cover this, or it isn't active any more. Check it on opencode.ai, then try again.")
        }
        // OpenAI may return 401 for missing scopes; only unknown keys map to `.badKey`.
        let isLimited = status == 403 || (status == 401 && says("missing scopes", "insufficient permissions"))
        if (status == 401 && !isLimited) || has("api_key_invalid", "invalid_api_key") {
            return AppFailure(.badKey, "\(name) didn't accept the API key. Check it in Settings.")
        }
        if has("unsupported_country") || (status == 400 && says("location is not supported")) {
            return AppFailure(.other, "\(name) isn't available in your region.")
        }
        let isBilling = has("insufficient_quota", "credit_balance", "spend_limit", "usage_limit", "billing", "creditserror")
            || (status < 500 && says("credit balance", "spend limit", "usage limits", "insufficient account funds"))
        if status == 402 || isBilling {
            return AppFailure(.quota, "\(name) says the account is out of credit or has reached its spending limit. Check billing on \(name)'s website, then try again.")
        }
        if isLimited {
            return provider == .openCode && says("free")
                ? AppFailure(.other, "\(model ?? "This model") only works inside OpenCode. Pick a paid model in Settings.")
                : AppFailure(.other, "This \(name) key isn't allowed to use \(model ?? "this service"). Check the key's permissions, or pick another model in Settings.")
        }
        if status == 429 {
            let daily = details.flatMap { $0["violations"]?.array ?? [] }.contains { $0["quotaId"]?.string?.contains("PerDay") == true }
            if daily || has("quota_exceeded") {
                return AppFailure(.quota, "Today's \(name) limit is used up. Try again tomorrow, or raise the limit on \(name)'s website.")
            }
            return AppFailure(.temporary, "\(name) is limiting how fast requests can be sent. Marginalia will try again.", retryAfter: wait)
        }
        if status == 413 || has("context_length_exceeded", "request_too_large")
            || (status == 400 && says("prompt is too long", "maximum context length", "exceeds the maximum number of tokens", "context window")) {
            return AppFailure(.tooLong, "This is too long for \(model ?? "the model"). Pick a model with a larger context in Settings.")
        }
        if has("content_policy", "content_filter", "bio_policy", "cyber_policy", "policy_violation", "invalid_prompt") { return refused(provider) }
        if status == 404 || has("model_not_found") {
            return AppFailure(.other, "\(model ?? "This model") isn't available with your \(name) key. Pick another model in Settings.")
        }
        if [408, 409, 425].contains(status) || status >= 500 {
            return AppFailure(canRetry ? .temporary : .other, "\(name) is having trouble right now." + (canRetry ? " Marginalia will try again." : ""), retryAfter: wait)
        }
        let code = codes.sorted().first { $0.wholeMatch(of: /[a-z0-9_.-]{1,60}/) != nil }
        return AppFailure(.other, "\(name) couldn't handle the request (\(status)\(code.map { ", " + $0 } ?? "")). Try another model in Settings.")
    }

    static func refused(_ provider: Provider) -> AppFailure {
        AppFailure(.refused, "\(provider.title) declined to write about this. Another model may accept it.")
    }

    static func transport(_ error: any Error, provider: Provider) -> any Error {
        if error is AppFailure { return error }
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        guard let error = error as? URLError else {
            return AppFailure(.temporary, "The connection to \(provider.title) failed. Marginalia will try again.")
        }
        switch error.code {
        case .cancelled: return CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .cannotFindHost, .dnsLookupFailed:
            return AppFailure(.offline, "You're offline. This will continue when you're connected.")
        case .timedOut:
            return AppFailure(.temporary, "\(provider.title) stopped responding. Marginalia will try again.")
        default:
            // Dropped connections retry via backoff rather than waiting for reachability change.
            return AppFailure(.temporary, "The connection to \(provider.title) was lost. Marginalia will try again.")
        }
    }

    static func retryAfter(_ response: HTTPURLResponse?, now: Date = .now) -> TimeInterval? {
        if let ms = response?.value(forHTTPHeaderField: "retry-after-ms").flatMap(Double.init), ms >= 0 { return ms / 1000 }
        guard let value = response?.value(forHTTPHeaderField: "retry-after") else { return nil }
        if let seconds = Double(value) { return seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    /// Parses Gemini's body `"retryDelay"` (e.g., `"34s"`).
    private static func retryDelay(_ error: JSON) -> TimeInterval? {
        (error["details"]?.array ?? []).lazy.compactMap { $0["retryDelay"]?.string }.first
            .flatMap { TimeInterval($0.trimmingCharacters(in: CharacterSet(charactersIn: "s"))) }
    }
}
