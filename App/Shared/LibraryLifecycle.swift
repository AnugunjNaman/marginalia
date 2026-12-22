import AppState
import SwiftUI

struct LibraryLifecycle: ViewModifier {
    let session: LibrarySession?
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var lastWake = ContinuousClock.now

    func body(content: Content) -> some View {
        content
            .task {
                guard let session, !session.isOpen else { return }
                model.chooseFolder = { await session.use($0); return session.problem }
                if await !session.start() { model.showsFirstRun = true }
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in catchUp(after: .seconds(60)) }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in catchUp(after: .zero) }
            #else
            .onChange(of: phase) { _, phase in
                switch phase {
                case .active: BackgroundWork.comeBack(); catchUp(after: .zero)
                case .background: if let session, session.isOpen { BackgroundWork.leave(session.backend) }
                default: break
                }
            }
            #endif
    }

    // File watching misses changes during sleep or suspension; reconcile on wake.
    private func catchUp(after pause: Duration) {
        guard let session, session.isOpen, lastWake.duration(to: .now) >= pause else { return }
        lastWake = .now
        Task { await session.backend.wake() }
    }
}
