import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

public struct RecorderView: View {
    enum Outcome: Equatable { case saved, writing }

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var recorder: VoiceRecorder
    @State private var asksToDiscard = false
    @State private var outcome: Outcome?
    @State private var recovered: FinishedRecording?
    @State private var targetTitle: String?
    private let onClose: (() -> Void)?

    public init() { self.init(recorder: VoiceRecorder()) }
    init(onClose: @escaping () -> Void) { self.init(recorder: VoiceRecorder(), onClose: onClose) }
    init(recorder: VoiceRecorder, outcome: Outcome? = nil, asksToDiscard: Bool = false, recovered: FinishedRecording? = nil, onClose: (() -> Void)? = nil) {
        _recorder = State(initialValue: recorder)
        _outcome = State(initialValue: outcome)
        _asksToDiscard = State(initialValue: asksToDiscard)
        _recovered = State(initialValue: recovered)
        self.onClose = onClose
    }

    public var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: Space.xl) {
                    if outcome == nil { heading.swaps(reduceMotion) }
                    RecorderIsland(recorder: recorder, outcome: outcome, addsToIdea: model.recordingTarget != nil, asksToDiscard: $asksToDiscard,
                                   start: { Task { recovered = nil; await recorder.start() } }, done: { Task { await save() } }, discard: discard, openSettings: openMicrophoneSettings)
                    if let recovered, recorder.phase == .ready, outcome == nil { recovery(recovered).transition(.opacity) }
                }
                .padding(.horizontal, Metrics.page).padding(.vertical, Space.xl)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        #if os(macOS)
        .frame(maxWidth: 580).frame(height: 320)
        #endif
        .overlay(alignment: .topTrailing) { closeButton }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: recorder.phase)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: outcome)
        .presentationBackground(Theme.raised)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(380), .large])
        .interactiveDismissDisabled(recorder.isActive)
        .task { await prepare() }
        .task(id: metersNow) { await runMeter() }
        .onChange(of: scenePhase) { if scenePhase == .active { recorder.recheckPermission() } }
        .onDisappear {
            if recorder.isActive { Task { await save() } } else if outcome == nil { model.recordingTarget = nil }
        }
    }

    private var heading: some View {
        VStack(spacing: Space.s) {
            if !recorder.isActive {
                Text(targetTitle == nil ? "Talk Through an Idea" : "Add to Your Idea").type(.title).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader).swaps(reduceMotion)
            }
            Group {
                if let targetTitle { Text(targetTitle) }
                else if recorder.isActive { Text("What’s the problem? What would you try? What does it remind you of?") }
                else { Text("Say what the problem is, what you’d try and what it reminds you of. It gets written up with your papers and research.") }
            }
            .type(.body).foregroundStyle(Theme.secondary).frame(maxWidth: recorder.isActive ? 460 : 420).swaps(reduceMotion)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var closeButton: some View {
        if !recorder.isActive, outcome == nil {
            Button("Close", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.icon).padding(Space.s)
                .keyboardShortcut(.cancelAction)
        }
    }

    private func recovery(_ recording: FinishedRecording) -> some View {
        Notice("waveform", Text("Unfinished Recording, \(Duration.seconds(recording.duration).formatted(.time(pattern: .minuteSecond)))")) {
            HStack(spacing: Space.xs) {
                Button("Delete") { try? FileManager.default.removeItem(at: recording.url); recovered = nil }.buttonStyle(.inline)
                Button("Save It") { recovered = nil; Task { await file(recording) } }.buttonStyle(.quiet)
            }
        }
        .frame(maxWidth: 460)
    }

    private func prepare() async {
        if let target = model.recordingTarget { targetTitle = (try? await model.backend.detail(target))??.title }
        if recorder.phase == .ready, recovered == nil, outcome == nil { recovered = await VoiceRecorder.recover() }
    }

    private func save() async {
        guard let recording = await recorder.finish() else { return }
        await file(recording)
    }

    private func file(_ recording: FinishedRecording) async {
        do {
            if let target = model.recordingTarget {
                try await model.backend.addToIdea(target, .recording(recording.url, duration: recording.duration))
            } else { try await model.tryAdd(.recording(recording.url, duration: recording.duration)) }
        } catch {
            model.report(error)
            recovered = recording
            return
        }
        outcome = .saved
        AccessibilityNotification.Announcement(String(localized: "Saved. Writing it up.")).post()
        try? await Task.sleep(for: .seconds(0.9))
        outcome = .writing
        // Avoid auto-dismissing under VoiceOver so focus does not jump unexpectedly.
        if voiceOver { return }
        try? await Task.sleep(for: .seconds(1.5))
        close()
    }

    private func discard() {
        if recorder.duration > 4, !asksToDiscard { asksToDiscard = true; return }
        asksToDiscard = false
        recorder.discard()
    }

    private func close() {
        model.recordingTarget = nil
        if let onClose { onClose() } else { model.showsRecorder = false }
    }

    private func openMicrophoneSettings() {
        #if os(iOS)
        let address = UIApplication.openSettingsURLString
        #else
        let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        #endif
        if let url = URL(string: address) { openURL(url) }
    }

    private var metersNow: Bool {
        #if os(macOS)
        // scenePhase does not track window visibility on macOS; runMeter checks occlusionState instead.
        recorder.phase == .recording && !asksToDiscard
        #else
        recorder.phase == .recording && !asksToDiscard && scenePhase != .background
        #endif
    }

    private func runMeter() async {
        while metersNow, !Task.isCancelled {
            #if os(macOS)
            // Pause UI metering while occluded or minimized.
            guard NSApp.occlusionState.contains(.visible) else { try? await Task.sleep(for: .milliseconds(500)); continue }
            #endif
            recorder.updateMeter()
            try? await Task.sleep(for: .milliseconds(34))
        }
    }
}
