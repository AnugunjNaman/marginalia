import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI
import UniformTypeIdentifiers

public struct ResearchHomeView: View {
    public enum Style: Sendable { case page, header }
    let style: Style
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var brief = BriefStore()
    @State private var isExpanded = false
    @State private var overflows = false
    @State private var isEditing = false
    @State private var updating = WorkButton.Phase.idle
    @State private var choosesFiles = false

    public init(style: Style = .page) { self.style = style }

    public var body: some View {
        if style == .header { sections } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    HStack(spacing: Space.m) {
                        CategoryMark(.research, size: 28)
                        Text(MarginaliaCore.Category.research.title).type(.title).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                    }
                    sections
                }
                .frame(maxWidth: Space.measure)
                .padding(.horizontal, Metrics.page).padding(.top, Space.xl).padding(.bottom, 64)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: style == .page ? Space.xxl : Space.l) {
            if style == .page { briefSection(collapsedHeight: 280, type: .reading) }
            else { briefSection(collapsedHeight: 92, type: .body).padding(Space.l).surface() }
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeading("Papers and Notes") {
                    Button { choosesFiles = true } label: { Label("Add Files", systemImage: "plus").labelIconToTitleSpacing(4) }.buttonStyle(.inlineFilled)
                        .help("PDF, Markdown, LaTeX, BibTeX or plain text")
                }
                #if os(macOS)
                LinkedFolders()
                #endif
            }
            .padding(.horizontal, style == .page ? 0 : Space.l)
        }
        .animation(motion, value: brief.outdated)
        .animation(motion, value: brief.text)
        .animation(motion, value: brief.beforeRewrite)
        .task(id: model.revision) { await brief.load(model.backend) }
        .sheet(isPresented: $isEditing) { BriefEditor(brief: brief) }
        .onDisappear { brief.saver.flush() }
        .fileImporter(isPresented: $choosesFiles, allowedContentTypes: UTType.researchFiles, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await withAccess(to: urls) { _ = await model.add(.files(urls)) } }
            case .failure(let error): model.report(error)
            }
        }
    }

    private var motion: Animation { Motion.respecting(reduceMotion, Motion.soft) }

    private func briefSection(collapsedHeight: CGFloat, type: TypeStyle) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionHeading("Research Brief") {
                SaveStatus(state: brief.saver.state)
                if !brief.isEmpty, brief.text != nil { Button("Edit") { isEditing = true }.buttonStyle(.inline).padding(.trailing, -8).disabled(brief.isRewriting) }
            }
            if brief.usesPrivateFolder {
                Notice("lock", Text("This brief was written from a folder that is private now, so it isn’t sent to the AI. Edit or rewrite it to use it again.")).transition(.opacity)
            }
            if let text = brief.text {
                if brief.isEmpty && !brief.isRewriting { emptyBrief } else { writtenBrief(text, collapsedHeight: collapsedHeight, type: type) }
            } else if brief.problem == nil { Text("Opening your brief").type(.body).foregroundStyle(Theme.muted).shimmer() }
            if let problem = brief.problem {
                Notice("exclamationmark.circle", Text(problem), tone: .problem) {
                    if brief.text == nil { Button("Try Again") { Task { await brief.load(model.backend) } }.buttonStyle(.quiet) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyBrief: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Say what you work on, and everything you add is checked for how it could help.").type(.body).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            FlowRow {
                Button("Write It") { isEditing = true }.buttonStyle(.primary)
                Button("Write It from My Papers") { brief.rewrite(model.backend) }.buttonStyle(.quiet)
            }
        }
    }

    @ViewBuilder private func writtenBrief(_ text: String, collapsedHeight: CGFloat, type: TypeStyle) -> some View {
        CollapsibleText(isExpanded: isExpanded, collapsedHeight: collapsedHeight, overflows: $overflows) { MarkdownView(text, style: type) }.shimmer(brief.isRewriting)
        HStack(spacing: Space.xs) {
            WorkButton(title: "Rewrite from My Papers", working: "Reading Your Papers", phase: brief.isRewriting ? .working : .idle) { brief.rewrite(model.backend) }
                .buttonStyle(.quiet)
            if brief.beforeRewrite != nil { Button("Undo") { brief.undoRewrite(model.backend) }.buttonStyle(.inline).transition(.opacity) }
            Spacer(minLength: 0)
            if overflows { 
                Button { withAnimation(motion) { isExpanded.toggle() } } label: {
                    Image(systemName: "chevron.down").rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .buttonStyle(.icon).padding(.trailing, (Metrics.icon - Metrics.control) / 2)
                .accessibilityLabel(isExpanded ? "Show Less" : "Show the Whole Brief").help(isExpanded ? "Show Less" : "Show All")
            }
        }
        .lineLimit(1).padding(.top, Space.xs)
        if brief.outdated > 0 || updating != .idle {
            Hairline()
            outdatedNote.transition(.opacity)
        }
    }

    private var outdatedNote: some View {
        AdaptiveRow {
            Text(updating == .done ? "Everything matches your brief now." : "\(brief.outdated) items were checked against an older version of your brief.")
                .type(.body).foregroundStyle(Theme.secondary).contentTransition(.opacity).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            WorkButton(title: "Update", working: "Updating", phase: updating, action: update).buttonStyle(.inline).padding(.trailing, -8)
        }
    }

    private func update() {
        updating = .working
        Task {
            do {
                try await model.backend.refreshOutdatedRelevance()
                updating = .done
                try? await Task.sleep(for: .seconds(2))
                await brief.count(model.backend)
            } catch { model.report(error) }
            updating = .idle
        }
    }
}
