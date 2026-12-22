import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

#if os(macOS)
struct PromptSettings: View {
    let store: PromptStore
    @State private var selection: PromptKind
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var pill

    init(store: PromptStore, selection: PromptKind = .paper) { self.store = store; _selection = State(initialValue: selection) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 2) {
                ForEach(PromptKind.allCases) { kind in row(kind) }
                Spacer()
            }
            .padding(Space.m)
            .frame(width: 216)
            .background { Theme.tray.ignoresSafeArea() }
            .accessibilityElement(children: .contain).accessibilityLabel("Prompts")
            Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea()
            Group {
                if store.prompts != nil { PromptEditor(kind: selection, store: store) }
                else if let problem = store.problem {
                    VStack(spacing: Space.m) {
                        Text(problem).type(.body).foregroundStyle(Theme.secondary)
                        Button("Try Again") { Task { await store.load(model.backend) } }.buttonStyle(.quiet)
                    }
                } else { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { Theme.app.ignoresSafeArea() }
        .onMoveCommand { move in
            let all = PromptKind.allCases, index = all.firstIndex(of: selection)! + (move == .down ? 1 : move == .up ? -1 : 0)
            if all.indices.contains(index) { select(all[index]) }
        }
    }

    private func row(_ kind: PromptKind) -> some View {
        Button { select(kind) } label: {
            HStack(spacing: Space.s) {
                Text(kind.title).type(.body, weight: selection == kind ? .medium : .regular).foregroundStyle(selection == kind ? Theme.text : Theme.secondary).lineLimit(1)
                Spacer(minLength: 0)
                PromptMark(kind: kind, store: store)
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background {
                if selection == kind { RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(Theme.pressed).matchedGeometryEffect(id: "pill", in: pill) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == kind ? .isSelected : [])
    }

    private func select(_ kind: PromptKind) { withAnimation(Motion.respecting(reduceMotion, Motion.settle)) { selection = kind } }
}
#else
struct PromptSettings: View {
    let store: PromptStore
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section {
                ForEach(PromptKind.allCases) { kind in
                    NavigationLink { PromptEditor(kind: kind, store: store) } label: {
                        AdaptiveRow {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(kind.title).type(.body, weight: .medium).foregroundStyle(Theme.text)
                                Text(kind.explanation).type(.caption).foregroundStyle(Theme.muted)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            PromptMark(kind: kind, store: store)
                        }
                        .padding(.vertical, 2)
                    }
                    .disabled(store.prompts == nil)
                }
                .listRowBackground(Theme.card)
            } footer: { Text("These are the instructions sent to the AI with your sources and ideas. Changing them changes how summaries and ideas are written.").foregroundStyle(Theme.muted) }
            if let problem = store.problem { Section { Text(problem).type(.body).foregroundStyle(Theme.danger) }.listRowBackground(Theme.card) }
        }
        .formStyle(.grouped).scrollContentBackground(.hidden).background { Theme.app.ignoresSafeArea() }
        .navigationTitle("Prompts").navigationBarTitleDisplayMode(.inline)
    }
}
#endif

struct PromptMark: View {
    let kind: PromptKind, store: PromptStore
    var body: some View {
        if store.isUnsaved(kind) { Text("Not Saved").type(.caption, weight: .medium).foregroundStyle(Theme.warning).lineLimit(1) }
        else if store.info(kind)?.isCustom == true { Text("Edited").type(.caption, weight: .medium).foregroundStyle(Theme.muted).lineLimit(1) }
    }
}
