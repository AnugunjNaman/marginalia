import AppState
import LibraryUI
import MarginaliaCore
import SwiftUI

@main struct MarginaliaApp: App {
    @State private var model: AppModel
    @State private var session: LibrarySession?
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: MacDelegate
    #endif

    init() {
        #if DEBUG
        // Prevent AppKit from treating unknown debug launch arguments as files to open.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
        #endif
        #if DEBUG
        if let sample = SampleLaunch.backend() { _model = State(initialValue: AppModel(backend: sample)); return }
        let backend = SampleLaunch.live() ?? LiveBackend()
        #else
        let backend = LiveBackend()
        #endif
        backend.beginOpening()
        _model = State(initialValue: AppModel(backend: backend))
        _session = State(initialValue: LibrarySession(backend: backend))
        #if os(iOS)
        BackgroundWork.register(backend)
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        Window("Marginalia", id: "main") { root }
            .defaultSize(width: 1280, height: 820)
            .windowToolbarStyle(.unified)
            .defaultLaunchBehavior(.presented)
            .restorationBehavior(.disabled)
            .commands { LibraryCommands(model: model) }
        Settings { StudioSlots.app(model, session).settings().environment(model) }
        #else
        WindowGroup { root }.commands { LibraryCommands(model: model) }
        #endif
    }

    private var root: some View {
        RootView(slots: .app(model, session))
            .modifier(LibraryLifecycle(session: session))
            #if DEBUG
            .modifier(DebugLaunch())
            #endif
            .environment(model)
    }
}
