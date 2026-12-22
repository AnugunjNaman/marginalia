import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct NotesField: View {
    let itemID: ItemID
    let saved: String
    @Environment(AppModel.self) private var model
    @State private var text: String
    // Last persisted text, used as the merge base for saves.
    @State private var base: String
    @State private var saver = Autosaver()
    @FocusState private var focused: Bool

    init(itemID: ItemID, saved: String) { self.itemID = itemID; self.saved = saved; _text = State(initialValue: saved); _base = State(initialValue: saved) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeading("My Notes") { SaveStatus(state: saver.state) }
            GrowingEditor(label: "My Notes", prompt: "Write a note", text: $text, focus: $focused)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Theme.hover, in: .rect(cornerRadius: Radius.row, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Theme.signal.opacity(focused ? 0.6 : 0), lineWidth: 1.5).allowsHitTesting(false))
                .contentShape(.rect).onTapGesture { focused = true }
        }
        .onChange(of: text) { if text != base { save() } }
        .onChange(of: focused) { if !focused { saver.flush() } }
        // Only adopt external updates when there are no unsaved local edits.
        .onChange(of: saved) { if text == base { text = saved; base = saved } }
        .onDisappear { saver.flush() }
    }

    private func save() {
        let words = text, id = itemID, backend = model.backend
        saver.schedule { try await backend.saveNotes(id, words, basedOn: base); base = words }
    }
}
