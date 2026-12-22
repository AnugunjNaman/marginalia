import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI
import UniformTypeIdentifiers

public struct AddPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text: String
    @State private var clipboard: Clipboard.Offer?
    @State private var existing: ItemDetail?
    @State private var problem: String?
    @State private var isAdding = false
    @State private var added: [AddResult] = []
    @State private var isDropTarget = false
    @State private var choosesFiles = false
    @State private var isRecording = false
    @State private var height: CGFloat = 220
    @State private var isCollapsed: Bool
    @FocusState private var focused: Bool

    public init() { self.init(text: "") }
    init(text: String, clipboard: Clipboard.Offer? = nil, problem: String? = nil, isDropTarget: Bool = false) {
        _text = State(initialValue: text)
        _isCollapsed = State(initialValue: AddPlan(text).entries.count > 1)
        _clipboard = State(initialValue: clipboard)
        _problem = State(initialValue: problem)
        _isDropTarget = State(initialValue: isDropTarget)
    }

    private var plan: AddPlan { AddPlan(text) }

    public var body: some View {
        ZStack {
            if isRecording {
                RecorderView { model.showsAdd = false }.swaps(reduceMotion)
            } else {
                fitted.presentationDetents([.height(height)])
                    .swaps(reduceMotion)
            }
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: isRecording)
        .presentationBackground(Theme.raised)
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private var fitted: some View {
        #if os(macOS)
        panel.fixedSize(horizontal: false, vertical: true)
        #else
        ScrollView { panel.padding(.top, Space.s).onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 } }
            .scrollBounceBehavior(.basedOnSize)
        #endif
    }

    private var panel: some View {
        let plan = plan
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Space.m) {
                DestinationMark(plan: plan)
                VStack(alignment: .leading, spacing: Space.s) {
                    if isCollapsed { collapsedLinks(plan) } else { field.frame(minHeight: DestinationMark.size) }
                    if !isCollapsed || problem != nil { DestinationLine(plan: plan, existing: existing, added: added, problem: problem) }
                }
            }
            .padding(Metrics.page)
            if plan.entries.count > 1 { AddList(entries: plan.entries).padding([.horizontal, .bottom], Metrics.page).transition(.opacity) }
            if text.isEmpty, let clipboard { ClipboardOffer(offer: clipboard, paste: take).padding([.horizontal, .bottom], Metrics.page).transition(.opacity) }
            Hairline()
            footer(plan)
        }
        .frame(maxWidth: 580)
        .overlay { if isDropTarget { DropHint().transition(.opacity) } }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: plan)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: clipboard)
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: isDropTarget)
        .dropDestination(for: DropItem.self) { items, _ in take(items); return true } isTargeted: { isDropTarget = $0 }
        .fileImporter(isPresented: $choosesFiles, allowedContentTypes: UTType.researchFiles, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): add([.files(urls)], files: urls)
            case .failure(let error): problem = error.localizedDescription
            }
        }
        .onChange(of: text) { old, new in
            #if os(iOS)
            // Vertical TextField inserts "\n" on Return on iOS; submit single-char newlines while preserving pasted ones.
            if new.count == old.count + 1, new.hasSuffix("\n") { text = old; submit(keepOpen: false); return }
            #endif
            problem = nil
            if new.isEmpty { isCollapsed = false } else { added = [] }
            if new.count > old.count + 15, AddPlan(new).entries.count > 1 { isCollapsed = true }
        }
        .task { focused = true; if clipboard == nil { clipboard = await Clipboard.offer() } }
        .task(id: plan) { await lookUp(plan) }
        .onChange(of: plan.category) { if let category = plan.category { AccessibilityNotification.Announcement(String(localized: "Goes to \(category.title)")).post() } }
        #if os(macOS)
        .onExitCommand { model.showsAdd = false }
        #endif
    }

    private func collapsedLinks(_ plan: AddPlan) -> some View {
        Button { isCollapsed = false; focused = true } label: {
            HStack(spacing: Space.s) {
                Text("\(plan.entries.count) Links").entryType().foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                Text("Edit").type(.body, weight: .medium).foregroundStyle(Theme.secondary)
            }
            .frame(minHeight: DestinationMark.size).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private var field: some View {
        TextField("Link or Idea", text: $text, prompt: Text(typeSize.isAccessibilitySize ? "Link or idea" : "Paste a link, or type an idea").foregroundStyle(Theme.muted), axis: .vertical)
            .entryType().bareField()
            .lineLimit(1...6)
            .focused($focused)
            .submitLabel(.done)
            .autocorrectionDisabled(plan.entries.first?.link != nil)
            #if os(iOS)
            .textInputAutocapitalization(.sentences)
            #endif
            .onSubmit { submit(keepOpen: false) }
    }

    private func footer(_ plan: AddPlan) -> some View {
        Group {
            #if os(macOS)
            HStack(spacing: Space.s) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xs) { sources; Spacer(minLength: Space.l); shortcutHint(plan) }
                    HStack(spacing: Space.xs) { sources; Spacer(minLength: 0) }
                    HStack(spacing: Space.xs) { sources.labelStyle(.iconOnly); Spacer(minLength: 0) }
                }
                addButton(plan)
            }
            .padding(.leading, Space.m).padding(.trailing, Metrics.page).padding(.vertical, Space.m)
            #else
            ZStack {
                if plan.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.s) { sources }
                        VStack(spacing: Space.s) { sources }
                    }
                    .swaps(reduceMotion)
                } else { addButton(plan).swaps(reduceMotion) }
            }
            .padding(Metrics.page)
            #endif
        }
        // Supports external keyboards on iOS as well as macOS.
        .background { Button("Add and Stay Open") { submit(keepOpen: true) }.keyboardShortcut(.return, modifiers: .command).opacity(0).accessibilityHidden(true) }
    }

    private func shortcutHint(_ plan: AddPlan) -> some View {
        Text("⌘↩ Add and Stay Open").type(.caption).foregroundStyle(Theme.muted).lineLimit(1)
            .opacity(plan.isEmpty || existing != nil ? 0 : 1).padding(.trailing, Space.xs).accessibilityHidden(true)
    }

    @ViewBuilder private var sources: some View {
        Button(action: record) { Label("Record an Idea", systemImage: "mic").labelIconToTitleSpacing(6).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).fillsOnPhone() }
            .sourceButton()
        Button { choosesFiles = true } label: { Label("Choose Files", systemImage: "folder").labelIconToTitleSpacing(6).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).fillsOnPhone() }
            .sourceButton()
            .help("Your own papers and notes go to My Research.")
    }

    private func addButton(_ plan: AddPlan) -> some View {
        let title: LocalizedStringKey = existing != nil ? "Open" : plan.entries.count > 1 ? "Add \(plan.entries.count)" : "Add"
        return Button { submit(keepOpen: false) } label: {
            Text(title).contentTransition(.numericText()).fillsOnPhone()
        }
        .buttonStyle(.primary)
        .disabled(plan.isEmpty || isAdding)
        // While editing, TextField handles Return via onSubmit.
        .keyboardShortcut(isCollapsed ? .defaultAction : nil)
    }

    private func record() {
        model.recordingTarget = nil
        focused = false
        #if os(macOS)
        // Uses a separate panel on macOS so outside clicks do not dismiss it.
        model.showsAdd = false
        model.showsRecorder = true
        #else
        // Swap inline on iOS to avoid presenting a sheet while this one is dismissing.
        isRecording = true
        #endif
    }

    private func submit(keepOpen: Bool) {
        if plan.isEmpty { return }
        add(plan.entries.map(\.input), keepOpen: keepOpen)
    }

    private func add(_ inputs: [AddInput], files: [URL] = [], keepOpen: Bool = false) {
        guard !isAdding else { return }
        isAdding = true
        problem = nil
        Task {
            var results: [AddResult] = []
            do {
                try await withAccess(to: files) { for input in inputs { results += try await model.tryAdd(input) } }
                if results.count > 1, model.opensNewItems, let first = results.first { model.open(first.id, in: first.category) }
                if files.isEmpty { text = "" }
                if keepOpen { added = results; focused = true } else { model.showsAdd = false }
            } catch {
                let reason = (error as? AppFailure)?.message ?? error.localizedDescription
                problem = results.isEmpty ? reason : String(localized: "Added \(results.count) of \(inputs.count). \(reason)")
            }
            isAdding = false
        }
    }

    private func take(_ items: [DropItem]) {
        let files = items.compactMap { if case .file(let url) = $0 { url } else { nil } }
        if !files.isEmpty { add([.files(files)], files: files); return }
        let pasted = items.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
        guard !pasted.isEmpty else { return }
        text = text.isEmpty ? pasted : text + "\n" + pasted
        let plan = AddPlan(text)
        guard !plan.isEmpty, plan.entries.allSatisfy({ $0.link != nil }) else { return }
        Task {
            // Brief delay so the destination preview is visible before auto-submitting.
            try? await Task.sleep(for: .milliseconds(450))
            add(plan.entries.map(\.input))
        }
    }

    private func lookUp(_ plan: AddPlan) async {
        guard plan.entries.count == 1, let link = plan.entries[0].link else { existing = nil; return }
        let found = try? await model.backend.detail(link.itemID)
        if !Task.isCancelled { existing = found ?? nil }
    }
}
