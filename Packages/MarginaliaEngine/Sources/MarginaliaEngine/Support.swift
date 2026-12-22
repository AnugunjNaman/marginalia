import Foundation
import MarginaliaCore
import Network
import Synchronization

struct EngineClock: Sendable {
    var now: @Sendable () -> Date
    var sleep: @Sendable (TimeInterval) async throws -> Void

    static let system = EngineClock(
        now: { .now },
        sleep: { try await Task.sleep(for: .seconds(max(0, $0)), tolerance: .seconds(min(max(0, $0) * 0.1, 30))) })
}

struct NetworkState: Sendable, Equatable {
    var isOnline = true
    // Low Data Mode.
    var isConstrained = false

    static func live() -> AsyncStream<NetworkState> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = {
                continuation.yield(NetworkState(isOnline: $0.status != .unsatisfied, isConstrained: $0.isConstrained))
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "marginalia.network", qos: .utility))
        }
    }
}

private final class Race<T: Sendable>: Sendable {
    private struct State { var result: Result<T, any Error>?; var waiter: CheckedContinuation<T, any Error>? }
    private let state = Mutex(State())

    @discardableResult func finish(_ result: Result<T, any Error>) -> Bool {
        let (won, waiter) = state.withLock { state -> (Bool, CheckedContinuation<T, any Error>?) in
            guard state.result == nil else { return (false, nil) }
            state.result = result
            defer { state.waiter = nil }
            return (true, state.waiter)
        }
        waiter?.resume(with: result)
        return won
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state in
                if state.result == nil { state.waiter = continuation }
                return state.result
            }
            if let ready { continuation.resume(with: ready) }
        }
    }
}

/// Enforces a timeout even if `work` ignores cancellation; late values are passed to `discard`.
func limited<T: Sendable>(
    _ seconds: TimeInterval, _ clock: EngineClock, discard: (@Sendable (T) -> Void)? = nil,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let race = Race<T>()
    let worker = Task {
        let result: Result<T, any Error>
        do { result = .success(try await work()) } catch { result = .failure(error) }
        if !race.finish(result), case .success(let late) = result { discard?(late) }
    }
    let timer = Task {
        guard (try? await clock.sleep(seconds)) != nil else { return }
        race.finish(.failure(AppFailure(.temporary, "This took too long. It will be tried again.")))
    }
    defer { worker.cancel(); timer.cancel() }
    return try await withTaskCancellationHandler { try await race.value() } onCancel: { race.finish(.failure(CancellationError())) }
}

func concurrently<T: Sendable, R: Sendable>(_ items: some Collection<T>, _ work: @escaping @Sendable (T) async -> R) async -> [R] {
    await withTaskGroup(of: (Int, R).self) { group in
        for (index, item) in items.enumerated() { group.addTask { (index, await work(item)) } }
        var results: [(Int, R)] = []
        for await result in group { results.append(result) }
        return results.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

/// Per-key FIFO lock; started operations complete even if the caller is cancelled.
actor KeyedLock {
    private var tails: [String: (token: Int, task: Task<Void, Never>)] = [:]
    private var counter = 0

    func run<T: Sendable>(_ key: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tails[key]?.task
        counter += 1
        let token = counter
        let work = Task { await previous?.value; return try await body() }
        tails[key] = (token, Task { _ = await work.result })
        defer { if tails[key]?.token == token { tails[key] = nil } }
        return try await work.value
    }
}

struct Ticket: Sendable, Hashable { let id: ItemID; fileprivate let generation: Int }

/// Generation-checked write gate; `revoke` blocks new writes and drains in-flight ones.
actor Turnstile {
    private var generations: [ItemID: Int] = [:]
    private var writing: [ItemID: Int] = [:]
    private var waiting: [ItemID: [CheckedContinuation<Void, Never>]] = [:]

    func ticket(for id: ItemID) -> Ticket { Ticket(id: id, generation: generations[id, default: 0]) }

    func write<T: Sendable>(_ ticket: Ticket, _ body: @Sendable () async throws -> T) async throws -> T {
        guard ticket.generation == generations[ticket.id, default: 0] else { throw CancellationError() }
        writing[ticket.id, default: 0] += 1
        defer { leave(ticket.id) }
        return try await body()
    }

    func revoke(_ id: ItemID) async {
        generations[id, default: 0] += 1
        guard writing[id] != nil else { return }
        await withCheckedContinuation { waiting[id, default: []].append($0) }
    }

    private func leave(_ id: ItemID) {
        writing[id, default: 1] -= 1
        guard writing[id] == 0 else { return }
        writing[id] = nil
        waiting.removeValue(forKey: id)?.forEach { $0.resume() }
    }
}

extension AppFailure {
    init(wrapping error: any Error) {
        switch error {
        case let failure as AppFailure: self = failure
        case is CancellationError: self.init(.temporary, "This was interrupted. It will be tried again.")
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                self.init(.offline, "You're offline. This continues when you're connected.")
            case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .cancelled:
                self.init(.temporary, "The server isn't responding. It will be tried again.")
            default: self.init(.other, error.localizedDescription)
            }
        default: self.init(.other, error.localizedDescription)
        }
    }
}

extension FailureKind {
    var waitsForKey: Bool { self == .needsKey || self == .badKey || self == .quota }
}

extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nonBlank: String? { isBlank ? nil : self }
}
