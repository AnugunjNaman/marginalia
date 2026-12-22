import AppState
import DesignSystem
import SwiftUI

struct BriefEditor: View {
    let brief: BriefStore
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline) {
                Text("Research Brief").type(.title).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                Spacer()
                SaveStatus(state: brief.saver.state)
            }
            Text("What you work on, the questions you have now and the methods you use. New links and ideas are checked against this page. Markdown works.")
                .type(.body).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: Binding { brief.text ?? "" } set: { brief.edit($0, model.backend) })
                .type(.reading).foregroundStyle(Theme.text).tint(Theme.signal)
                .scrollContentBackground(.hidden).focused($focused)
                .padding(.horizontal, 8).padding(.vertical, 10)
                .fieldSurface(focused: focused, radius: Radius.tile)
                .disabled(brief.isRewriting).shimmer(brief.isRewriting)
                .frame(minHeight: 200)
            if let problem = brief.problem { Text(problem).type(.body).foregroundStyle(Theme.danger) }
            HStack(spacing: Space.s) {
                WorkButton(title: "Rewrite from My Papers", working: "Reading Your Papers", phase: brief.isRewriting ? .working : .idle) { brief.rewrite(model.backend) }.buttonStyle(.quiet)
                if brief.beforeRewrite != nil { Button("Undo") { brief.undoRewrite(model.backend) }.buttonStyle(.inline) }
                Spacer(minLength: 0)
                Button("Done") { dismiss() }.buttonStyle(.primary).keyboardShortcut(.cancelAction)
            }
        }
        .padding(Metrics.page + 4)
        #if os(macOS)
        .frame(width: 600, height: 560)
        #else
        .presentationDragIndicator(.visible)
        #endif
        .presentationBackground(Theme.raised)
        .onAppear { focused = true }
        .onDisappear { brief.saver.flush() }
    }
}
