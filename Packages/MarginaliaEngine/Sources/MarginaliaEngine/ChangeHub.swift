import Foundation
import MarginaliaCore
import Synchronization

/// Broadcasts coalesced library changes at most every 100ms.
final class ChangeHub: Sendable {
    private struct State {
        var listeners: [UUID: AsyncStream<LibraryChange>.Continuation] = [:]
        var ids: Set<ItemID> = []
        var everything = false
        var lastSent: ContinuousClock.Instant?
        var isScheduled = false

        mutating func flush() {
            isScheduled = false
            guard everything || !ids.isEmpty else { return }
            // Above 300 IDs, a full reload is cheaper than incremental diffing.
            let change: LibraryChange = everything || ids.count > 300 ? .everything : .items(ids)
            ids = []; everything = false; lastSent = .now
            for listener in listeners.values { listener.yield(change) }
        }
    }
    private static let interval = Duration.milliseconds(100)
    private let state = Mutex(State())

    func stream() -> AsyncStream<LibraryChange> {
        AsyncStream { continuation in
            let key = UUID()
            state.withLock { $0.listeners[key] = continuation }
            continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.listeners.removeValue(forKey: key) } }
        }
    }

    func items(_ ids: Set<ItemID>) { note { $0.ids.formUnion(ids) } }
    func everything() { note { $0.everything = true } }

    // Flush pending changes for `id` first to preserve ordering, then yield immediately.
    func partial(_ change: LibraryChange, for id: ItemID) {
        state.withLock { state in
            if state.everything || state.ids.contains(id) { state.flush() }
            for listener in state.listeners.values { listener.yield(change) }
        }
    }

    private func note(_ change: (inout State) -> Void) {
        let delay: Duration? = state.withLock { state in
            change(&state)
            guard !state.isScheduled else { return nil }
            let wait = state.lastSent.map { Self.interval - (.now - $0) } ?? .zero
            if wait <= .zero { state.flush(); return nil }
            state.isScheduled = true
            return wait
        }
        guard let delay else { return }
        Task { try? await Task.sleep(for: delay); self.state.withLock { $0.flush() } }
    }
}

/// Drops streaming partial updates once closed so late chunks cannot arrive after final save.
final class PartialGate: Sendable {
    private let isOpen = Mutex(true)
    private let hub: ChangeHub
    private let id: ItemID
    init(_ hub: ChangeHub, _ id: ItemID) { self.hub = hub; self.id = id }
    func send(_ change: LibraryChange) { isOpen.withLock { if $0 { hub.partial(change, for: id) } } }
    func close() { isOpen.withLock { $0 = false } }
}
