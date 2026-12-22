import AppState
import DesignSystem
import SwiftUI

struct Panels: ViewModifier {
    let slots: StudioSlots
    @Environment(AppModel.self) private var model
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif

    func body(content: Content) -> some View {
        @Bindable var model = model
        #if os(macOS)
        content
            .modifier(Floating(isPresented: $model.showsSearch) { SearchPalette() })
            .modifier(Floating(isPresented: $model.showsAdd) { slots.addPanel() })
            // Prevent accidental dismissal while recording.
            .modifier(Floating(isPresented: $model.showsRecorder, closesOutside: false) { slots.recorder() })
            .sheet(isPresented: $model.showsFirstRun) { slots.firstRun() }
            .onChange(of: model.showsSearch) { if model.showsSearch { model.showsAdd = false } }
            .onChange(of: model.showsAdd) { if model.showsAdd { model.showsSearch = false } }
        #else
        content
            .sheet(isPresented: $model.showsAdd) { slots.addPanel() }
            .sheet(isPresented: $model.showsRecorder) { slots.recorder() }
            .sheet(isPresented: $model.showsSettings) { slots.settings() }
            .fullScreenCover(isPresented: $model.showsFirstRun) { slots.firstRun() }
            .modifier(Floating(isPresented: Binding { model.showsSearch && width == .regular } set: { model.showsSearch = $0 }) { SearchPalette() })
        #endif
    }
}

private struct Floating<Panel: View>: ViewModifier {
    @Binding var isPresented: Bool
    var closesOutside = true
    @ViewBuilder var panel: Panel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(isPresented)
            .overlay {
                ZStack(alignment: .top) {
                    if isPresented {
                        Color.black.opacity(scheme == .dark ? 0.45 : 0.14).ignoresSafeArea()
                            .onTapGesture { if closesOutside { isPresented = false } }
                            .transition(.opacity)
                        GeometryReader { window in
                            panel
                                .background(Theme.raised, in: shape).clipShape(shape)
                                .overlay(shape.strokeBorder(Theme.line).allowsHitTesting(false))
                                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.16), radius: 30, y: 14)
                                .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                                .frame(maxWidth: 640).padding(.horizontal, 24)
                                .frame(width: window.size.width, height: window.size.height * 0.86, alignment: .top)
                                .padding(.top, window.size.height * 0.14)
                        }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.97, anchor: .top).combined(with: .offset(y: -8)).combined(with: .opacity))
                    }
                }
                .animation(Motion.respecting(reduceMotion, Motion.soft), value: isPresented)
            }
    }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.card, style: .continuous) }
}
