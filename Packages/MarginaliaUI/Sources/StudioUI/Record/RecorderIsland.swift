import DesignSystem
import SwiftUI

struct RecorderIsland: View {
    let recorder: VoiceRecorder
    let outcome: RecorderView.Outcome?
    let addsToIdea: Bool
    @Binding var asksToDiscard: Bool
    let start: () -> Void, done: () -> Void, discard: () -> Void, openSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private static let pillHeight: CGFloat = 56
    private enum Shape: Equatable { case pill, card }
    private var shape: Shape {
        if outcome != nil { return .pill }
        return switch recorder.phase { case .ready, .finishing: .pill; default: .card }
    }

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: shape == .pill ? Self.pillHeight / 2 : Radius.sheet, style: .circular)
        ZStack {
            if let outcome { result(outcome).swaps(reduceMotion) }
            else {
                switch recorder.phase {
                case .ready: startButton.swaps(reduceMotion)
                case .recording, .paused: live.swaps(reduceMotion)
                case .finishing: pill { ProgressView().controlSize(.small); Text("Saving") }.swaps(reduceMotion)
                case .denied: denied.swaps(reduceMotion)
                case .failed(let message): failed(message).swaps(reduceMotion)
                }
            }
        }
        .background(Theme.raised.opacity(shape == .pill ? 1 : 0), in: outline)
        .overlay(outline.strokeBorder(Theme.lineStrong.opacity(shape == .pill ? 1 : 0)).allowsHitTesting(false))
        // Expand clip shape in card mode so corner buttons are not clipped.
        .clipShape(outline.inset(by: shape == .pill ? 0 : -Radius.sheet))
        .shadow(color: .black.opacity(shape == .pill && scheme == .light ? 0.06 : 0), radius: 14, y: 8)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: asksToDiscard)
    }

    private var startButton: some View {
        Button(action: start) {
            pill { Circle().fill(Theme.danger).frame(width: 14, height: 14); Text("Start Recording") }
        }
        .buttonStyle(IslandButtonStyle())
        .keyboardShortcut(.defaultAction)
    }

    private var isRecording: Bool { recorder.phase == .recording }

    private var live: some View {
        VStack(spacing: Space.m) {
            HStack(alignment: .firstTextBaseline) {
                HStack(spacing: 7) {
                    Circle().fill(isRecording ? Theme.danger : Theme.muted).frame(width: 9, height: 9)
                    Text(status).type(.body, weight: .medium).foregroundStyle(isRecording ? Theme.text : Theme.secondary).contentTransition(.opacity)
                }
                .accessibilityElement(children: .combine).accessibilityAddTraits(.updatesFrequently)
                Spacer(minLength: Space.m)
                Text(Duration.seconds(recorder.seconds), format: .time(pattern: .minuteSecond))
                    .type(.title, weight: .medium).monospacedDigit().foregroundStyle(isRecording ? Theme.text : Theme.secondary)
                    .contentTransition(.numericText()).animation(Motion.respecting(reduceMotion, Motion.fade), value: recorder.seconds)
                    .accessibilityLabel("Length \(Duration.seconds(recorder.seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide)))")
            }
            if asksToDiscard { discardQuestion.swaps(reduceMotion) } else { controls.swaps(reduceMotion) }
        }
        .frame(maxWidth: 500)
    }

    private var status: LocalizedStringKey {
        switch recorder.phase {
        case .paused(byUser: false): "Paused. The microphone was needed elsewhere."
        case .paused: "Paused"
        default: "Recording"
        }
    }

    private var controls: some View {
        VStack(spacing: Space.l) {
            Waveform(meter: recorder.meter, live: isRecording).frame(height: 84)
            ViewThatFits(in: .horizontal) { buttons; buttons.labelStyle(.iconOnly) }
        }
    }

    private var buttons: some View {
        HStack(spacing: Space.s) {
            Button("Discard", systemImage: "trash", action: discard).labelStyle(.iconOnly).buttonStyle(.icon).help("Discard")
                .padding(.leading, (Metrics.icon - Metrics.control) / 2)
            Spacer()
            Button { isRecording ? recorder.pause() : recorder.resume() } label: {
                Label(isRecording ? "Pause" : "Resume", systemImage: isRecording ? "pause.fill" : "mic.fill").labelIconToTitleSpacing(6)
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            }
            .buttonStyle(.quiet).keyboardShortcut(.space, modifiers: [])
            Button("Done", action: done).buttonStyle(.primary).keyboardShortcut(.defaultAction)
        }
        .lineLimit(1)
    }

    private var discardQuestion: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("Discard this recording? It can’t be brought back.").type(.body).foregroundStyle(Theme.text)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            HStack(spacing: Space.s) {
                Spacer()
                Button("Keep It") { asksToDiscard = false }.buttonStyle(.quiet).keyboardShortcut(.cancelAction)
                Button("Discard", role: .destructive, action: discard).buttonStyle(.destructive)
            }
        }
    }

    private var denied: some View {
        message("mic.slash", "Marginalia Can’t Use the Microphone", "Allow it in Settings, then come back here.") {
            Button("Open Settings", action: openSettings).buttonStyle(.primary)
        }
    }

    private func failed(_ text: String) -> some View {
        message("exclamationmark.circle", "Not Recording", LocalizedStringKey(text)) { Button("Try Again", action: start).buttonStyle(.primary) }
    }

    @ViewBuilder private func result(_ outcome: RecorderView.Outcome) -> some View {
        pill {
            switch outcome {
            case .saved:
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.success).transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
                Text("Saved").swaps(reduceMotion)
            case .writing:
                Text(addsToIdea ? "Working It Into Your Idea" : "Writing It Up").shimmer().swaps(reduceMotion)
            }
        }
    }

    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 10, content: content).type(.heading).foregroundStyle(Theme.text).padding(.horizontal, 24).frame(minHeight: Self.pillHeight)
    }

    private func message(_ symbol: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey, @ViewBuilder action: () -> some View) -> some View {
        VStack(spacing: Space.m) {
            Image(systemName: symbol).font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.secondary).accessibilityHidden(true)
            VStack(spacing: Space.xs) {
                Text(title).type(.heading).foregroundStyle(Theme.text)
                Text(text).type(.body).foregroundStyle(Theme.secondary)
            }
            action().padding(.top, Space.xs)
        }
        .multilineTextAlignment(.center)
        .padding(Space.xl)
        .frame(maxWidth: 380)
    }
}

private struct IslandButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Theme.pressed : hovering ? Theme.hover : .clear)
            .contentShape(.rect)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

struct DestructiveButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .semibold)
            .foregroundStyle(Theme.danger)
            .padding(.horizontal, 14).frame(minHeight: Metrics.control)
            .background(Theme.danger.opacity(configuration.isPressed ? 0.22 : 0.13), in: .rect(cornerRadius: Radius.control, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
    }
}
extension ButtonStyle where Self == DestructiveButtonStyle { static var destructive: DestructiveButtonStyle { .init() } }
