import AppState
import DesignSystem
import SwiftUI

struct ToastHost: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let toast = model.toast {
                ToastView(toast: toast) { if let id = toast.itemID { model.selection = id }; model.toast = nil }
                    .id(toast.id)
                    .transition(reduceMotion ? .opacity : .asymmetric(insertion: .offset(y: 24).combined(with: .opacity), removal: .scale(scale: 0.96).combined(with: .opacity)))
                    .task {
                        AccessibilityNotification.Announcement(toast.text).post()
                        try? await Task.sleep(for: .seconds(toast.tone == .problem ? 6 : 2.6))
                        if !Task.isCancelled { model.toast = nil }
                    }
            }
        }
        .animation(Motion.respecting(reduceMotion, Motion.settle), value: model.toast?.id)
    }
}

private struct ToastView: View {
    let toast: Toast, dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(spacing: Space.s) {
                switch toast.tone {
                case .plain: EmptyView()
                case .success: Image(systemName: "checkmark").foregroundStyle(Theme.success)
                case .problem: Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning)
                }
                Text(toast.text).foregroundStyle(Theme.text).lineLimit(3).multilineTextAlignment(.leading)
            }
            .type(.body, weight: .medium)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .surface(Theme.raised, radius: Radius.tile, shadow: true)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 440)
        .padding(.horizontal, Space.l)
        .accessibilityHint(toast.itemID == nil ? "Dismisses the message" : "Opens the item")
    }
}
