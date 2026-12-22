import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct IdeaTitle: View {
    let itemID: ItemID, title: String
    @Binding var isRenaming: Bool
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        if isRenaming {
            TextField("Title", text: $text, axis: .vertical).type(.title).bareField().focused($focused)
                .onAppear { text = title; focused = true }
                .onSubmit(finish)
                .onChange(of: focused) { if !focused { finish() } }
                #if os(macOS)
                .onExitCommand { isRenaming = false }
                #endif
        } else {
            Text(title.keepingCompounds).type(.title).foregroundStyle(Theme.text).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        }
    }

    private func finish() {
        guard isRenaming else { return }
        isRenaming = false
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines), id = itemID
        guard name != title else { return }
        // Passing nil clears the override and restores the generated title.
        model.perform { try await $0.rename(id, to: name.isEmpty ? nil : name) }
    }
}

struct IdeaActions: View {
    let detail: ItemDetail, draft: IdeaDraft?, status: IdeaStatus
    @Binding var version: String?
    @Binding var composes: Bool
    @Binding var isRenaming: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false

    private var drafts: [IdeaDraft] { detail.idea?.drafts ?? [] }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s) { add; Spacer(minLength: 0); tools }
            VStack(alignment: .leading, spacing: Space.s) { add; HStack(spacing: Space.s) { tools } }
        }
        .lineLimit(1)
    }

    @ViewBuilder private var add: some View {
        Button { model.recordingTarget = detail.id; model.showsRecorder = true } label: { Label("Say More", systemImage: "mic").labelIconToTitleSpacing(6) }
            .buttonStyle(.quiet)
        Button { composes.toggle() } label: { Label("Type More", systemImage: "keyboard").labelIconToTitleSpacing(6) }
            .buttonStyle(.quiet)
    }

    @ViewBuilder private var tools: some View {
        if draft != nil {
            Button(action: copy) {
                Label("Copy as Markdown", systemImage: copied ? "checkmark" : "doc.on.doc").labelStyle(.iconOnly)
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
            }
            .buttonStyle(.icon).help("Copy as Markdown")
        }
        Menu("More", systemImage: "ellipsis") { menu }
            .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(.icon).fixedSize()
    }

    @ViewBuilder private var menu: some View {
        Button("Rewrite", systemImage: "arrow.clockwise") { rewrite() }.disabled(status.isWorking || detail.idea?.entries.isEmpty != false)
        Button("Rename", systemImage: "pencil") { isRenaming = true }
        if drafts.count > 1 {
            Picker("Versions", systemImage: "clock.arrow.circlepath", selection: Binding { version ?? drafts.last?.id } set: { version = $0 == drafts.last?.id ? nil : $0 }) {
                ForEach(Array(drafts.enumerated().reversed()), id: \.element.id) { index, draft in
                    Text(index == drafts.count - 1 ? "Latest, \(draft.createdAt.formatted(.dateTime.day().month().hour().minute()))" : "\(draft.createdAt.formatted(.dateTime.day().month().hour().minute()))")
                        .tag(Optional(draft.id))
                }
            }
            .pickerStyle(.menu)
        }
    }

    private func rewrite() {
        version = nil
        let id = detail.id
        model.perform { try await $0.redo(id, from: .draft) }
    }

    private func copy() {
        guard let draft else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft.markdown, forType: .string)
        #else
        UIPasteboard.general.string = draft.markdown
        #endif
        copied = true
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
        Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
    }
}

struct IdeaComposer: View {
    let itemID: ItemID
    @Binding var isShown: Bool
    @Environment(AppModel.self) private var model
    @State private var text = ""
    @State private var problem: String?
    @State private var isSending = false
    @FocusState private var focused: Bool

    private var isEmpty: Bool { text.allSatisfy(\.isWhitespace) }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            GrowingEditor(label: "More for This Idea", prompt: "What else? The idea is written up again with it.", text: $text, style: .reading, minLines: 2, focus: $focused)
            HStack(spacing: Space.s) {
                if let problem { Text(problem).type(.caption).foregroundStyle(Theme.danger) }
                Spacer(minLength: 0)
                Button("Cancel") { isShown = false }.buttonStyle(.inline).keyboardShortcut(.cancelAction)
                Button("Add", action: send).buttonStyle(.primary).disabled(isEmpty || isSending).keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(Space.m)
        .fieldSurface(focused: focused, radius: Radius.tile)
        .onAppear { focused = true }
    }

    private func send() {
        guard !isEmpty, !isSending else { return }
        isSending = true; problem = nil
        Task {
            do { try await model.backend.addToIdea(itemID, .text(text.trimmingCharacters(in: .whitespacesAndNewlines))); isShown = false }
            catch { problem = (error as? AppFailure)?.message ?? error.localizedDescription }
            isSending = false
        }
    }
}

struct IdeaStatusLine: View {
    let itemID: ItemID, status: IdeaStatus, hasDraft: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        switch status {
        case .idle: EmptyView()
        case .working(let stage):
            Text(hasDraft && stage == .draft ? "Writing a new version" : LocalizedStringKey(stage.ideaProgress))
                .type(.body, weight: .medium).foregroundStyle(Theme.secondary).shimmer().accessibilityAddTraits(.updatesFrequently)
        case .waiting(.needsKey):
            Notice("key", Text("Add an API key and this gets written up. Your words are saved.")) { OpenSettingsButton() }
        case .waiting(.offline):
            Notice("wifi.slash", Text("You’re offline. This gets written up when you’re back."))
        case .waiting:
            Notice("clock", Text("The AI service is busy. It will be tried again by itself."))
        case .failed(_, let message):
            Notice("exclamationmark.circle", Text(message), tone: .problem) {
                Button("Try Again") { [itemID] in model.perform { try await $0.retry(itemID) } }.buttonStyle(.quiet)
            }
        }
    }
}

struct OpenSettingsButton: View {
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    var body: some View { Button("Open Settings") { openSettings() }.buttonStyle(.quiet) }
    #else
    @Environment(AppModel.self) private var model
    var body: some View { Button("Open Settings") { model.showsSettings = true }.buttonStyle(.quiet) }
    #endif
}
