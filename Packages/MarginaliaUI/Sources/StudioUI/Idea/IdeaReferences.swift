import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct ReferenceSection: View {
    let references: [Reference]
    let known: [ItemID: MarginaliaCore.Category]
    let open: (Reference) -> Void
    @Environment(AppModel.self) private var model
    @State private var adding: Set<ItemID> = []

    var body: some View {
        if !references.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeading("References")
                ForEach(references) { reference in
                    row(reference)
                    if reference.id != references.last?.id { Hairline() }
                }
            }
        }
    }

    private func row(_ reference: Reference) -> some View {
        AdaptiveRow(spacing: Space.m) {
            Button { open(reference) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(reference.title).type(.rowTitle).foregroundStyle(Theme.text)
                    Text(reference.byline).type(.caption).foregroundStyle(Theme.muted)
                }
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(known[reference.id] == nil ? "Opens the paper in your browser" : "Opens it in your library")
            if known[reference.id] != nil {
                Label("In Library", systemImage: "checkmark").type(.caption, weight: .medium).foregroundStyle(Theme.muted).labelIconToTitleSpacing(4).lineLimit(1).fixedSize()
            } else {
                WorkButton(title: "Add to Library", working: "Adding", phase: adding.contains(reference.id) ? .working : .idle) { add(reference) }
                    .buttonStyle(.quiet)
            }
        }
        .padding(.vertical, Space.xs)
    }

    private func add(_ reference: Reference) {
        adding.insert(reference.id)
        Task {
            do { _ = try await model.backend.addReferenceToLibrary(reference) } catch { model.report(error) }
            adding.remove(reference.id)
        }
    }
}
