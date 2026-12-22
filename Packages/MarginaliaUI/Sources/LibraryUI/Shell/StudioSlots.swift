import MarginaliaCore
import SwiftUI

/// Factory hooks for `StudioUI` screens injected into `LibraryUI`.
@MainActor public struct StudioSlots {
    public var addPanel: () -> AnyView
    public var recorder: () -> AnyView
    public var ideaDetail: (ItemDetail) -> AnyView
    public var researchHome: () -> AnyView
    public var settings: () -> AnyView
    public var firstRun: () -> AnyView

    public init(addPanel: @escaping () -> AnyView, recorder: @escaping () -> AnyView, ideaDetail: @escaping (ItemDetail) -> AnyView,
                researchHome: @escaping () -> AnyView, settings: @escaping () -> AnyView, firstRun: @escaping () -> AnyView) {
        self.addPanel = addPanel; self.recorder = recorder; self.ideaDetail = ideaDetail
        self.researchHome = researchHome; self.settings = settings; self.firstRun = firstRun
    }
}

private struct SlotsKey: @preconcurrency EnvironmentKey {
    @MainActor static let defaultValue: StudioSlots? = nil
}
extension EnvironmentValues {
    var slots: StudioSlots? { get { self[SlotsKey.self] } set { self[SlotsKey.self] = newValue } }
}
