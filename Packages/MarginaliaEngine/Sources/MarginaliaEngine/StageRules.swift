import Foundation
import MarginaliaCore

enum Readiness: Equatable {
    case ready
    case until(Date)
    case network, unconstrained, key
    case user
    case blocked
    case settled
}

/// Shared readiness rules used by both dispatch and stage execution.
struct StageRules {
    // Lease duration before another device may reclaim a running stage.
    static let claimLife: TimeInterval = 600
    static let maxAttempts = 5

    var now: Date
    var network: NetworkState
    var device: String
    // In-memory retry deadlines for this session; falls back to persisted backoff.
    var retryAt: [Stage: Date] = [:]

    func readiness(_ stage: Stage, _ item: Item) -> Readiness {
        guard let state = item.stages[stage], state.status != .done, state.status != .skipped else { return .settled }
        guard prerequisitesMet(stage, item) else { return .blocked }
        if let busy = Self.otherDeviceUntil(item, device: device, now: now) { return .until(busy) }
        switch state.status {
        case .done, .skipped: return .settled
        case .running: return .ready // stale claim from this device
        case .pending: return stage == .pdf && network.isConstrained ? .unconstrained : .ready
        case .failed: break
        }
        switch state.failure ?? .other {
        case .offline:
            if !network.isOnline { return .network }
            if retryAt[stage] == nil, state.attempts >= Self.maxAttempts { return .network }
            return due(stage, state)
        case .temporary: return state.attempts >= Self.maxAttempts ? .user : due(stage, state)
        case .needsKey, .badKey, .quota: return .key
        default: return .user
        }
    }

    func disposition(_ item: Item) -> Readiness {
        let all = item.stages.keys.map { readiness($0, item) }
        if all.contains(.ready) { return .ready }
        let dates = all.compactMap { if case .until(let date) = $0 { date } else { nil } }
        if let first = dates.min() { return .until(first) }
        for reason in [Readiness.network, .unconstrained, .key, .user] where all.contains(reason) { return reason }
        return .settled
    }

    private func due(_ stage: Stage, _ state: StageState) -> Readiness {
        let date = retryAt[stage] ?? (state.at ?? .distantPast).addingTimeInterval(Self.backoff(state.attempts))
        return date <= now ? .ready : .until(date)
    }

    private func prerequisitesMet(_ stage: Stage, _ item: Item) -> Bool {
        func isSettled(_ stage: Stage) -> Bool { item.stages[stage].map { $0.status == .done || $0.status == .skipped } ?? true }
        switch stage {
        case .metadata, .transcript: return true
        case .text, .pdf:
            // Proceed to text/PDF if metadata failed for a non-offline, non-404 reason.
            guard let state = item.stages[.metadata], state.status == .failed else { return isSettled(.metadata) }
            return state.failure != .offline && state.failure != .notFound
        case .summary:
            if isSettled(.text) { return true }
            guard let state = item.stages[.text], state.status == .failed, item.abstract?.nonBlank != nil else { return false }
            return state.failure?.retriesAutomatically != true || (state.failure == .temporary && state.attempts >= Self.maxAttempts)
        case .relevance: return item.stages[.summary]?.status == .done
        case .draft: return isSettled(.transcript)
        }
    }

    // Item-wide claim: another device's active stamp blocks all stages to avoid iCloud handoff thrash.
    static func otherDeviceUntil(_ item: Item, device: String, now: Date) -> Date? {
        let last = item.stages.values.filter { $0.device != nil && $0.device != device }.compactMap(\.at).max()
        guard let end = last?.addingTimeInterval(claimLife), end > now else { return nil }
        return end
    }

    // 4s, 12s, 36s, 108s...
    static func backoff(_ attempts: Int) -> TimeInterval { attempts <= 0 ? 0 : 4 * pow(3, Double(min(attempts, 6) - 1)) }
}
