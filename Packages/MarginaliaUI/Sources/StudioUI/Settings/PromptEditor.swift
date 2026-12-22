import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct PromptEditor: View {
    let kind: PromptKind
    let store: PromptStore
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isFocused = false
    @State private var asksToRestore = false
    @State private var handle = EditorHandle()
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @State private var asksToLeave = false
    #endif

    private var info: PromptInfo? { store.info(kind) }
    private var motion: Animation { Motion.respecting(reduceMotion, Motion.soft) }

    var body: some View {
        page
            .animation(motion, value: isFocused)
            .animation(motion, value: store.isEmpty(kind))
            .confirmationDialog("Restore Default Prompt?", isPresented: $asksToRestore, titleVisibility: .visible) {
                Button("Restore Default", role: .destructive, action: restore)
            } message: { Text("Your version of this prompt is replaced by the one Marginalia came with.") }
    }

    #if os(macOS)
    private var page: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            VStack(alignment: .leading, spacing: 3) {
                SectionHeading(LocalizedStringKey(kind.title)) {
                    Button("Find", systemImage: "magnifyingglass") { handle.find() }.labelStyle(.iconOnly).buttonStyle(.icon).help("Find in This Prompt")
                        .padding(.vertical, -Space.xs).padding(.trailing, (Metrics.icon - Metrics.control) / 2)
                }
                Text(kind.explanation).type(.body).foregroundStyle(Theme.secondary)
            }
            text
            messages
            HStack(spacing: Space.s) {
                Button("Restore Default…") { asksToRestore = true }.buttonStyle(.quiet).disabled(info?.isCustom != true)
                Spacer()
                if store.isUnsaved(kind) { Button("Revert") { store.revert(kind) }.buttonStyle(.quiet).transition(.opacity) }
                saveButton.buttonStyle(.primary).keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(Metrics.page)
    }
    #else
    private var page: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            if !isFocused { Text(kind.explanation).type(.body).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true).transition(.opacity) }
            text
            if !isFocused || store.isEmpty(kind) || store.problem != nil { messages.transition(.opacity) }
        }
        .padding(.horizontal, Space.l).padding(.vertical, Space.m)
        .background { Theme.app.ignoresSafeArea() }
        .navigationTitle(kind.title).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(store.isUnsaved(kind))
        .toolbar {
            if store.isUnsaved(kind) {
                ToolbarItem(placement: .cancellationAction) { Button("Back", systemImage: "chevron.backward") { asksToLeave = true } }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Find", systemImage: "magnifyingglass") { handle.find() }
                    Button("Revert", systemImage: "arrow.uturn.backward") { store.revert(kind) }.disabled(!store.isUnsaved(kind))
                    Button("Restore Default…", systemImage: "arrow.counterclockwise", role: .destructive) { asksToRestore = true }.disabled(info?.isCustom != true)
                }
            }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!store.canSave(kind)) }
        }
        .confirmationDialog("Save Your Changes?", isPresented: $asksToLeave, titleVisibility: .visible) {
            if !store.isEmpty(kind) { Button("Save") { Task { if await store.save(kind, model.backend) { dismiss() } } } }
            Button("Discard Changes", role: .destructive) { store.revert(kind); dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
    }
    #endif

    private var text: some View {
        VStack(spacing: 0) {
            PlainTextEditor(label: kind.title, text: Binding { store.text(kind) } set: { store.edit(kind, $0) }, isFocused: $isFocused, handle: handle)
                .id(kind)
            if let added = info?.alwaysAdded, !added.isEmpty, showsAlwaysAdded {
                Hairline()
                VStack(alignment: .leading, spacing: 5) {
                    Label("Always Added", systemImage: "lock").type(.caption, weight: .medium).foregroundStyle(Theme.muted).labelIconToTitleSpacing(5).accessibilityAddTraits(.isHeader)
                    ViewThatFits(in: .vertical) {
                        fixedText(added)
                        ScrollView { fixedText(added) }
                    }
                }
                .padding(PlainTextEditor.inset)
                .frame(maxHeight: 128)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
            }
        }
        .frame(maxHeight: .infinity)
        .fieldSurface(focused: isFocused, radius: Radius.tile)
        .clipShape(.rect(cornerRadius: Radius.tile, style: .continuous))
    }

    private var showsAlwaysAdded: Bool {
        #if os(macOS)
        true
        #else
        !isFocused
        #endif
    }

    private func fixedText(_ added: String) -> some View {
        Text(added).type(.caption).monospaced().foregroundStyle(Theme.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var messages: some View {
        if let problem = store.problem {
            Text(problem).type(.body).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
        } else if store.isEmpty(kind), info != nil {
            Notice("exclamationmark.circle", Text("A prompt can’t be empty. Write one, or go back to the default."), tone: .problem) {
                Button("Use Default", action: restore).buttonStyle(.quiet)
            }
        } else {
            Text(kind.effect).type(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var saveButton: some View {
        WorkButton(title: "Save", working: "Saving", done: "Saved", phase: store.saving == kind ? .working : store.saved == kind && !store.isUnsaved(kind) ? .done : .idle, action: save)
            .disabled(!store.canSave(kind))
    }

    private func save() { Task { await store.save(kind, model.backend) } }

    // If using the default prompt, revert the local draft instead of calling restoreDefault.
    private func restore() {
        if info?.isCustom == true { Task { await store.restoreDefault(kind, model.backend) } } else { store.revert(kind) }
    }
}
