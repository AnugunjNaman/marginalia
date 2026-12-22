import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct DetailPane: View {
    @Environment(AppModel.self) private var model
    @Environment(\.slots) private var slots

    var body: some View {
        ZStack {
            Theme.card.ignoresSafeArea()
            if let detail = model.detail, model.selection != nil {
                if detail.item.category == .ideas, let slots { slots.ideaDetail(detail).id(detail.id) }
                else { ItemPage(detail: detail).id(detail.id) }
            } else if model.selection == nil, model.filter == .category(.research), let slots {
                slots.researchHome()
            } else if model.selection != nil || !model.rows.isEmpty {
                NothingOpen(isLoading: model.selection != nil)
            }
        }
        #if os(macOS)
        // Keeps detail toolbar space open so list toolbar buttons don't shift right.
        .toolbar { if model.detail == nil || model.detail?.item.category == .ideas { ToolbarSpacer(.flexible, placement: .primaryAction) } }
        #endif
    }
}

private struct NothingOpen: View {
    let isLoading: Bool
    @State private var isVisible = false
    var body: some View {
        VStack(spacing: Space.m) {
            GhostPage(category: nil)
            Text(isLoading ? "Opening" : "Choose Something to Read").type(.body).foregroundStyle(Theme.muted).shimmer(isLoading && isVisible)
        }
        .opacity(isVisible ? 1 : 0)
        .task { try? await Task.sleep(for: .milliseconds(350)); withAnimation(Motion.fade) { isVisible = true } }
    }
}

struct ItemPage: View {
    let detail: ItemDetail
    @Environment(AppModel.self) private var model
    @State private var notes: NotesDraft

    init(detail: ItemDetail) { self.detail = detail; _notes = State(initialValue: NotesDraft(detail)) }

    private var modes: [ReaderMode] {
        ReaderMode.allCases.filter {
            switch $0 {
            case .summary: true
            case .pdf: detail.item.pdf != nil
            // Tweets and research files already render their full content inline.
            case .text: detail.item.sourceKind != nil && detail.item.category != .tweets && detail.item.category != .research
            }
        }
    }

    var body: some View {
        ZStack {
            switch model.reader {
            case .pdf where detail.item.pdf != nil: PDFReader(item: detail.item, fileName: detail.item.pdf!.fileName, notes: notes)
            case .text: SourceReader(id: detail.id, title: detail.title)
            default: SummaryPage(detail: detail, notes: notes)
            }
        }
        .background(Theme.card)
        .onAppear { notes.model = model }
        .onChange(of: detail.notes) { notes.receive(detail.notes) }
        .onDisappear { notes.save(using: model) }
        .toolbar { ItemToolbar(detail: detail, modes: modes) }
        #if os(iOS)
        .toolbarTitleDisplayMode(.inline)
        #endif
    }
}

struct SummaryPage: View {
    let detail: ItemDetail, notes: NotesDraft
    @State private var width: CGFloat = 0

    var body: some View {
        let hasMargin = width >= Page.breakpoint
        ScrollView {
            if width > 0 {
                MarginLayout(hasMargin: hasMargin) {
                    ItemHeader(detail: detail, hasMargin: hasMargin)
                    if hasMargin { NotesSection(notes: notes).marginNote() }
                    StatusLine(detail: detail)
                    if let tweet = detail.item.tweet { ThreadView(id: detail.id, tweet: tweet).block(gap: Space.xl) }
                    SummarySections(detail: detail, hasMargin: hasMargin)
                    if !hasMargin { NotesSection(notes: notes).block(gap: Space.xxl) }
                    LinkedItems(ids: detail.item.linkedItemIDs)
                    if detail.item.category == .research { FileText(id: detail.id, title: detail.title).block(gap: Space.xxl) }
                }
                .padding(.horizontal, Page.side(width))
                .padding(.top, SummaryPage.top).padding(.bottom, 64)
            }
        }
        // Prevents empty ScrollView from collapsing to 0 width before measurement.
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .scrollDismissesKeyboard(.interactively)
    }

    static var top: CGFloat {
        #if os(macOS)
        Space.xl
        #else
        Space.s
        #endif
    }
}

// MARK: - Header

private struct ItemHeader: View {
    let detail: ItemDetail, hasMargin: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            EditableTitle(detail: detail).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            if let tweet = detail.item.tweet { Text("\(tweet.authorName) @\(tweet.handle)").type(.body).foregroundStyle(Theme.secondary).textSelection(.enabled) }
            else if !detail.item.authors.isEmpty { Byline(authors: detail.item.authors) }
            if !hasMargin { Facts(detail: detail, isStacked: false, typeSize: typeSize) }
            LabelsEditor(detail: detail).padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .block()
        if hasMargin { Facts(detail: detail, isStacked: true, typeSize: typeSize).marginNote() }
    }
}

private struct Byline: View {
    let authors: [String]
    @State private var isExpanded = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private let limit = 4
    var body: some View {
        Group {
            if isExpanded || authors.count <= limit { Text(Words.byline(authors, limit: .max)) }
            else if typeSize.isAccessibilitySize { Text(Words.byline(authors, limit: 1)) }
            else { ViewThatFits(in: .horizontal) { ForEach([4, 3, 2, 1], id: \.self) { Text(Words.byline(authors, limit: $0)).lineLimit(1) } } }
        }
        .type(.body).foregroundStyle(Theme.secondary)
        .contentShape(.rect)
        .onTapGesture(perform: toggle)
        .help(authors.count > limit && !isExpanded ? "Show All \(authors.count) Authors" : "")
        .textSelection(.enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("By " + Words.byline(authors, limit: isExpanded ? .max : limit)).accessibilityAddTraits(.isStaticText)
        .accessibilityActions { if authors.count > limit { Button(isExpanded ? "Show Fewer Authors" : "Show All \(authors.count) Authors", action: toggle) } }
    }

    private func toggle() { if authors.count > limit { withAnimation(Motion.soft) { isExpanded.toggle() } } }
}

private struct Facts: View {
    let detail: ItemDetail
    let isStacked: Bool

    init(detail: ItemDetail, isStacked: Bool, typeSize: DynamicTypeSize) { self.detail = detail; self.isStacked = isStacked || typeSize.isAccessibilitySize }

    var body: some View {
        let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(FlowLayout(spacing: 6, lineSpacing: 3))
        layout {
            if let url = detail.item.url {
                SwiftUI.Link(destination: url) {
                    HStack(spacing: 3) {
                        Text(sourceName).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(Theme.text).fontWeight(.medium)
                        Image(systemName: "arrow.up.right").imageScale(.small)
                        if !isStacked, !facts.isEmpty { Text("·").padding(.leading, 3) }
                    }
                }
                .buttonStyle(.plain).linkPointer()
            }
            ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                // Append separator to the preceding item so wrapped lines never start with a dot.
                Text(isStacked || index == facts.count - 1 ? fact : fact + "  ·").monospacedDigit()
            }
        }
        .type(.caption).foregroundStyle(Theme.muted)
    }

    private var sourceName: String {
        if let arxiv = detail.item.arxiv { return "arXiv \(arxiv.id)" }
        if detail.item.category == .arxiv { return "arXiv" }
        if detail.item.tweet != nil { return "View on X" }
        return detail.item.siteName ?? detail.item.url?.host() ?? "Open"
    }

    private var facts: [String] {
        let item = detail.item
        var facts: [String] = []
        if let category = item.arxiv?.primaryCategory { facts.append(category) }
        if let date = item.publishedAt { facts.append(date.formatted(date: .long, time: .omitted)) }
        if item.category == .research, let file = item.attachments.first { facts.append(file.fileName) }
        if let words = item.wordCount, words > 0 { facts.append("\(words.formatted()) words") }
        if item.category == .research {
            facts.append(item.linkedFolderID == nil ? "Added \(item.addedAt.formatted(date: .abbreviated, time: .omitted))" : "In a linked folder, read only")
        }
        if item.sourceKind == .abstractOnly { facts.append("Only the abstract was available") }
        return facts
    }
}

private struct EditableTitle: View {
    let detail: ItemDetail
    @Environment(AppModel.self) private var model
    @State private var draft: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        if let draft {
            TextField("Title", text: Binding { draft } set: { self.draft = $0 }, prompt: Text(detail.item.title), axis: .vertical)
                .textFieldStyle(.plain).type(.title).foregroundStyle(Theme.text)
                .focused($isFocused)
                .onAppear { isFocused = true }
                .onSubmit(commit)
                .onChange(of: draft) { _, new in if new.contains("\n") { self.draft = new.replacing("\n", with: ""); commit() } }
                .onChange(of: isFocused) { if !isFocused { commit() } }
                #if os(macOS)
                .onExitCommand { self.draft = nil }
                #endif
        } else {
            MathText(detail.title.keepingCompounds, style: .title).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .shimmer(detail.item.stages[.metadata]?.status == .running)
                .contentTransition(.opacity)
                .animation(Motion.fade, value: detail.title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityAction(named: "Rename") { draft = detail.title }
                .contextMenu { Button("Rename", systemImage: "pencil") { draft = detail.title } }
                .onTapGesture(count: 2) { draft = detail.title }
                .help("Double-Click to Rename")
        }
    }

    private func commit() {
        guard let text = draft?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        draft = nil
        if text == detail.title { return }
        let title = text.isEmpty || text == detail.item.title ? nil : text, id = detail.id
        model.perform { try await $0.rename(id, to: title) }
    }
}

// MARK: - Status

private struct StatusLine: View {
    let detail: ItemDetail
    @Environment(AppModel.self) private var model

    var body: some View {
        switch detail.item.activity {
        case .idle: EmptyView()
        case .working(let stage):
            Text(Words.working(stage, detail.item.category)).type(.body, weight: .medium).foregroundStyle(Theme.secondary).shimmer()
                .block(gap: Space.xl)
        case .waiting(let kind):
            notice(kind == .needsKey ? "key" : kind == .offline ? "wifi.slash" : "clock", detail.item.problem ?? Words.waiting(kind)) {
                if kind == .needsKey { SettingsButton() } else { Button("Try Now", action: retry) }
            }
        case .failed(_, let message): notice("exclamationmark.triangle", message, isProblem: true) { Button("Try Again", action: retry) }
        }
    }

    private func retry() { ItemActions(model: model).retry(detail.id) }

    private func notice(_ symbol: String, _ message: String, isProblem: Bool = false, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: Space.m) {
            Image(systemName: symbol).foregroundStyle(isProblem ? Theme.warning : Theme.secondary)
            Text(message).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.s)
            action().buttonStyle(.quiet)
        }
        .type(.body)
        .padding(.leading, 14).padding([.vertical, .trailing], 8)
        .background(Theme.hover, in: .rect(cornerRadius: Radius.control + 8, style: .continuous))
        .block(gap: Space.xl)
    }
}

struct SettingsButton: View {
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #else
    @Environment(AppModel.self) private var model
    #endif
    var body: some View {
        Button("Open Settings") {
            #if os(macOS)
            openSettings()
            #else
            model.showsSettings = true
            #endif
        }
    }
}
