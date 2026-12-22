import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct IdeaEntries: View {
    let itemID: ItemID
    let entries: [Idea.Entry]
    let isTranscribing: Bool
    @Binding var isOpen: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var player = AudioPlayer()

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Button { withAnimation(Motion.respecting(reduceMotion, Motion.soft)) { isOpen.toggle() } } label: {
                HStack(spacing: Space.s) {
                    Text("What You Said").type(.heading).foregroundStyle(Theme.text)
                    if !isOpen { Text(summary).type(.caption).foregroundStyle(Theme.muted).transition(.opacity) }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.muted).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .frame(minHeight: Metrics.inline).contentShape(.rect.inset(by: Metrics.inlineReach))
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Shown" : "Hidden").accessibilityAddTraits(.isHeader)
            if isOpen {
                VStack(alignment: .leading, spacing: Space.l) { ForEach(entries) { EntryView(itemID: itemID, entry: $0, isTranscribing: isTranscribing, player: player) } }
                    .transition(.opacity)
            }
        }
        .onDisappear { player.stop() }
    }

    private var summary: String {
        let spoken = entries.count { $0.audioFile != nil }, typed = entries.count - spoken
        return [spoken > 0 ? String(localized: "\(spoken) recorded") : nil, typed > 0 ? String(localized: "\(typed) typed") : nil].compactMap(\.self).joined(separator: ", ")
    }
}

private struct EntryView: View {
    let itemID: ItemID, entry: Idea.Entry, isTranscribing: Bool
    let player: AudioPlayer
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                if let file = entry.audioFile { playButton(file) }
                Text(entry.createdAt, format: .dateTime.day().month(.abbreviated).hour().minute()).type(.caption).foregroundStyle(Theme.muted)
                if entry.audioFile == nil { Text("Typed").type(.caption).foregroundStyle(Theme.muted) }
            }
            if case .failed(let message) = state { Text(message).type(.caption).foregroundStyle(Theme.danger) }
            // Transcription progress is already shown by IdeaStatusLine.
            if entry.text.isEmpty {
                if !isTranscribing { Text("Not turned into text yet").type(.body).foregroundStyle(Theme.muted) }
            } else {
                Text(entry.text).type(.quote).foregroundStyle(Theme.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var state: AudioPlayer.State { player.state(of: entry.id) }

    private func playButton(_ file: String) -> some View {
        Button { player.toggle(entry.id) { [backend = model.backend, itemID] in try await backend.fileURL(itemID, file) } } label: {
            HStack(spacing: 7) {
                ZStack {
                    if state == .loading { ProgressView().controlSize(.mini) }
                    else { Image(systemName: state == .playing ? "pause.fill" : "play.fill").contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace)) }
                }
                .font(.system(size: 11, weight: .semibold)).frame(width: 14, height: 14)
                if state == .playing || state == .paused { ProgressTrack(value: player.progress).frame(width: 64).transition(.opacity) }
                Text(Duration.seconds(remaining), format: .time(pattern: .minuteSecond)).type(.caption, weight: .medium).monospacedDigit()
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 10).frame(height: Metrics.inline)
            .background(Theme.hover, in: .capsule)
            .contentShape(.capsule.inset(by: Metrics.inlineReach))
            .animation(Motion.respecting(reduceMotion, Motion.soft), value: state)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state == .playing ? "Pause Recording" : "Play Recording")
    }

    private var remaining: TimeInterval {
        let length = entry.duration ?? 0
        return state == .playing || state == .paused ? length * (1 - player.progress) : length
    }
}

struct ProgressTrack: View {
    let value: Double
    var body: some View {
        Capsule().fill(Theme.lineStrong).frame(height: 3).overlay(alignment: .leading) {
            GeometryReader { Capsule().fill(Theme.text).frame(width: max(3, $0.size.width * value)) }
        }
        .accessibilityHidden(true)
    }
}
