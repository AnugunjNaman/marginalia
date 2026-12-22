import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

/// Apply `.id(detail.id)` so per-idea view state resets when switching items.
public struct IdeaDetailView: View {
    let detail: ItemDetail
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var width: CGFloat = 0
    @State private var version: String?
    @State private var showsWords = false
    @State private var composes = false
    @State private var isRenaming = false
    @State private var known: [ItemID: MarginaliaCore.Category] = [:]

    public init(detail: ItemDetail) { self.init(detail: detail, composes: false) }
    init(detail: ItemDetail, composes: Bool, version: String? = nil, showsWords: Bool = false) {
        self.detail = detail
        _composes = State(initialValue: composes)
        _version = State(initialValue: version)
        _showsWords = State(initialValue: showsWords)
    }

    private var drafts: [IdeaDraft] { detail.idea?.drafts ?? [] }
    private var entries: [Idea.Entry] { detail.idea?.entries ?? [] }
    private var status: IdeaStatus { IdeaStatus(detail.item) }
    private var draft: IdeaDraft? {
        if let version, let picked = drafts.first(where: { $0.id == version }) { return picked }
        if status.isWorking, let partial = model.partialDrafts[detail.id], !partial.pitch.isEmpty { return partial }
        return drafts.last
    }
    private var isWide: Bool { width >= Page.breakpoint }

    public var body: some View {
        ScrollView {
            let page = Page.columns(in: width - 2 * Page.side(width), hasMargin: isWide)
            let layout = isWide ? AnyLayout(HStackLayout(alignment: .top, spacing: Page.gutter)) : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xxl))
            layout {
                VStack(alignment: .leading, spacing: Space.xl) {
                    header
                    if let draft { IdeaDraftView(draft: draft, known: known, open: open).transition(.opacity) }
                }
                .frame(maxWidth: page.column, alignment: .leading)
                margin.frame(maxWidth: isWide ? page.margin : page.column, alignment: .leading)
            }
            .padding(.horizontal, Page.side(width)).padding(.top, Space.xl).padding(.bottom, 64)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: draft?.id)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: status)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: composes)
        .task(id: LookupKey(references: draft?.references.map(\.id) ?? [], counts: model.sidebar.counts)) { await lookUp() }
        .onChange(of: drafts.count) { version = nil }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    CategoryMark(.ideas, size: 20)
                    Text(byline).type(.caption).foregroundStyle(Theme.muted)
                }
                .accessibilityElement(children: .combine)
                IdeaTitle(itemID: detail.id, title: title, isRenaming: $isRenaming).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                if let pitch = draft?.pitch, !pitch.isEmpty { MathText(pitch, style: .lead).foregroundStyle(Theme.text).textSelection(.enabled).padding(.top, Space.xs) }
            }
            IdeaActions(detail: detail, draft: draft, status: status, version: $version, composes: $composes, isRenaming: $isRenaming)
            if composes { IdeaComposer(itemID: detail.id, isShown: $composes).transition(.opacity) }
            IdeaStatusLine(itemID: detail.id, status: status, hasDraft: !drafts.isEmpty)
            if version != nil, let draft {
                Notice("clock.arrow.circlepath", Text("You’re reading the version from \(draft.createdAt.formatted(.dateTime.day().month().hour().minute())).")) {
                    Button("Show Latest") { version = nil }.buttonStyle(.inline)
                }
            }
        }
    }

    private var title: String { detail.user.titleOverride ?? draft?.title ?? detail.item.title }

    private var byline: String {
        let seconds = entries.compactMap(\.duration).reduce(0, +)
        var parts = [detail.item.addedAt.ago.capitalizedFirst]
        if seconds > 0 { parts.append(String(localized: "\(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))) recorded")) }
        if drafts.count > 1 { parts.append(String(localized: "\(drafts.count) versions")) }
        return parts.joined(separator: "  ·  ")
    }

    private var margin: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            IdeaEntries(itemID: detail.id, entries: entries, isTranscribing: status == .working(.transcript),
                        isOpen: Binding { showsWords || isWide || draft == nil } set: { showsWords = $0 })
            NotesField(itemID: detail.id, saved: detail.notes)
        }
    }

    private struct LookupKey: Equatable { var references: [ItemID]; var counts: [MarginaliaCore.Category: Int] }

    private func lookUp() async {
        var found: [ItemID: MarginaliaCore.Category] = [:]
        for reference in draft?.references ?? [] {
            if let item = try? await model.backend.detail(reference.id)?.item { found[reference.id] = item.category }
        }
        if !Task.isCancelled { known = found }
    }

    private func open(_ reference: Reference) {
        if let category = known[reference.id] { model.open(reference.id, in: category) } else if let url = reference.url { openURL(url) }
    }
}

enum IdeaStatus: Equatable {
    case idle, working(Stage), waiting(FailureKind), failed(Stage, String)

    init(_ item: Item) {
        for stage in [Stage.transcript, .draft] {
            guard let state = item.stages[stage] else { continue }
            switch state.status {
            case .running, .pending: self = .working(stage); return
            case .failed where state.failure == .needsKey || state.failure?.retriesAutomatically == true: self = .waiting(state.failure!); return
            case .failed: self = .failed(stage, state.message ?? String(localized: "This idea couldn’t be written up.")); return
            case .done, .skipped: continue
            }
        }
        self = .idle
    }
    var isWorking: Bool { if case .working = self { true } else { false } }
}

struct IdeaDraftView: View {
    let draft: IdeaDraft
    let known: [ItemID: MarginaliaCore.Category]
    let open: (Reference) -> Void

    private var hasPoints: Bool { !(draft.problem + draft.approach + draft.experiments + draft.openQuestions).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl + 4) {
            if hasPoints { OriginLegend().padding(.bottom, -Space.s) }
            PointSection(title: "Problem", points: draft.problem, references: draft.references, open: open)
            PointSection(title: "Approach", points: draft.approach, references: draft.references, open: open)
            PriorWorkSection(work: draft.priorWork, references: draft.references, open: open)
            PointSection(title: "How to Test It", points: draft.experiments, references: draft.references, open: open)
            PointSection(title: "Open Questions", points: draft.openQuestions, references: draft.references, open: open)
            ReferenceSection(references: draft.references, known: known, open: open)
        }
    }
}
