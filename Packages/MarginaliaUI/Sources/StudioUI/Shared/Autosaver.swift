import DesignSystem
import MarginaliaCore
import Observation
import SwiftUI

@MainActor @Observable final class Autosaver {
    enum State: Equatable { case idle, saving, saved, failed(String) }
    private(set) var state = State.idle
    @ObservationIgnored private var pending: (@MainActor () async throws -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?

    func schedule(after delay: Duration = .milliseconds(700), _ save: @escaping @MainActor () async throws -> Void) {
        pending = save
        timer?.cancel()
        timer = Task {
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { flush() }
        }
    }

    var hasPending: Bool { pending != nil || state == .saving }

    /// Runs in an unstructured Task so in-flight saves complete after the view disappears.
    func flush() {
        timer?.cancel()
        guard let save = pending else { return }
        pending = nil
        state = .saving
        Task {
            do { try await save(); if pending == nil { state = .saved } }
            catch { state = .failed((error as? AppFailure)?.message ?? "Couldn’t save. Your text is still here.") }
        }
    }
}

struct SaveStatus: View {
    let state: Autosaver.State
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack(alignment: .trailing) {
            switch state {
            case .idle: Text(verbatim: "")
            case .saving: Text("Saving")
            case .saved: Text("Saved")
            case .failed(let message): Text(message).foregroundStyle(Theme.danger)
            }
        }
        .type(.caption).foregroundStyle(Theme.muted)
        .contentTransition(.opacity)
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: state)
    }
}
