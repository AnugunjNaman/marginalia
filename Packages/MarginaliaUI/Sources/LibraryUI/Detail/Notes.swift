import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

@MainActor @Observable final class NotesDraft {
    let id: ItemID
    var text: String { didSet { if text != oldValue { textChanged() } } }
    @ObservationIgnored private var saved: String
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored weak var model: AppModel?

    init(_ detail: ItemDetail) { id = detail.id; text = detail.notes; saved = detail.notes }

    /// Applies external updates only when there are no unsaved local edits.
    func receive(_ notes: String) {
        guard text == saved else { return }
        saved = notes
        if text != notes { text = notes }
    }

    private func textChanged() {
        pending?.cancel()
        guard text != saved, let model else { return }
        pending = Task { try? await Task.sleep(for: .milliseconds(700)); if !Task.isCancelled { save(using: model) } }
    }

    func save(using model: AppModel) {
        pending?.cancel()
        guard text != saved else { return }
        let id = id, text = text, before = saved
        saved = text
        Task {
            do { try await model.backend.saveNotes(id, text, basedOn: before) } catch { if saved == text { saved = before }; model.report(error) }
        }
    }
}

struct NotesSection: View {
    @Bindable var notes: NotesDraft
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("My Notes").type(.heading).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
            ZStack(alignment: .topLeading) {
                // Hidden text mirror sizes the TextEditor to its content height.
                Text(notes.text.isEmpty || notes.text.hasSuffix("\n") ? notes.text + " " : notes.text).padding(.vertical, 1).frame(maxWidth: .infinity, alignment: .leading).hidden().accessibilityHidden(true)
                if notes.text.isEmpty { Text("Write a note").foregroundStyle(Theme.muted).padding(.vertical, 1).allowsHitTesting(false).accessibilityHidden(true) }
                TextEditor(text: $notes.text)
                    .scrollContentBackground(.hidden).scrollDisabled(true)
                    .foregroundStyle(Theme.text).tint(Theme.signal)
                    .focused($isFocused)
                    .padding(Self.editorInset)
                    .accessibilityLabel("My Notes")
            }
            .type(.body)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Theme.hover, in: .rect(cornerRadius: Radius.row, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Theme.signal.opacity(isFocused ? 0.6 : 0), lineWidth: 1.5).allowsHitTesting(false))
            .contentShape(.rect).onTapGesture { isFocused = true }
            .animation(Motion.fade, value: isFocused)
        }
        .onChange(of: isFocused) { if !isFocused { notes.save(using: model) } }
        .onChange(of: phase) { if phase != .active { notes.save(using: model) } }
    }

    /// Cancels TextEditor's default internal padding so text aligns with surrounding content.
    private static var editorInset: EdgeInsets {
        #if os(macOS)
        .init(top: 1, leading: -5, bottom: 0, trailing: -5)
        #else
        .init(top: -7, leading: -5, bottom: -7, trailing: -5)
        #endif
    }
}
