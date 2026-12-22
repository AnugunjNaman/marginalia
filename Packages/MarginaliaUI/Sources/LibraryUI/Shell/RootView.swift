import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

public struct RootView: View {
    let slots: StudioSlots
    @Environment(AppModel.self) private var model
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif

    public init(slots: StudioSlots) { self.slots = slots }

    public var body: some View {
        shell
            .environment(\.slots, slots)
            .modifier(Panels(slots: slots))
            .modifier(DeleteQuestion())
            .modifier(DropAnywhere())
            #if os(macOS)
            .background { Color.clear.modifier(FreshItemMenu()) }
            #endif
            .overlay(alignment: .bottom) { ToastHost().padding(.bottom, toastInset) }
            .appearance(model.appearance)
            .task { model.start() }
    }

    @ViewBuilder private var shell: some View {
        #if os(macOS)
        SplitShell()
        #else
        if width == .compact { PhoneShell() } else { SplitShell() }
        #endif
    }

    private var toastInset: CGFloat {
        #if os(macOS)
        Space.xl
        #else
        // Clear the bottom search bar and add button on compact widths.
        width == .compact ? 84 : Space.xl
        #endif
    }
}

private struct DeleteQuestion: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        @Bindable var model = model
        content.alert(
            "Delete “\(model.deletion.map { LaTeXText.plain($0.title) } ?? "")”?",
            isPresented: Binding { model.deletion != nil } set: { if !$0 { model.deletion = nil } }, presenting: model.deletion
        ) { deletion in
            Button("Delete", role: .destructive) { model.delete(deletion.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            #if os(macOS)
            Text("Its summary, notes and files move to the Trash.")
            #else
            Text("Its summary, notes and files leave your library.")
            #endif
        }
    }
}

extension View {
    fileprivate func appearance(_ appearance: Appearance) -> some View {
        #if os(macOS)
        // `preferredColorScheme(nil)` doesn't reset to system appearance on macOS.
        onChange(of: appearance, initial: true) {
            NSApp.appearance = switch appearance { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
        }
        #else
        onChange(of: appearance, initial: true) {
            let style: UIUserInterfaceStyle = switch appearance { case .system: .unspecified; case .light: .light; case .dark: .dark }
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { for window in scene.windows { window.overrideUserInterfaceStyle = style } }
        }
        #endif
    }
}
