import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct SearchPalette: View {
    @Environment(AppModel.self) private var model
    @State private var recent: [ItemRow] = []
    @State private var highlighted: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        @Bindable var model = model
        let entries = SearchEntry.list(model, recent: recent), query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "magnifyingglass").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.muted)
                TextField("Search", text: $model.query, prompt: Text("Search your library, or paste a link").foregroundStyle(Theme.muted))
                    .textFieldStyle(.plain).font(.system(size: Self.fieldSize)).foregroundStyle(Theme.text).tint(Theme.signal)
                    .focused($isFocused)
                    .onKeyPress(keys: [.downArrow, .upArrow]) { move(entries, by: $0.key == .downArrow ? 1 : -1); return .handled }
                    .onSubmit { if let entry = entries.first(where: { $0.id == highlighted }) { model.choose(entry) } }
            }
            .padding(.horizontal, 18).frame(height: 54)
            if !entries.isEmpty || !query.isEmpty { Rectangle().fill(Theme.line).frame(height: 1) }
            if entries.isEmpty {
                if !query.isEmpty, !model.isSearching { SearchMessage(query: query) }
            } else { list(entries, query: query) }
        }
        .frame(maxWidth: 580)
        .task { isFocused = true; recent = Array(((try? await model.backend.rows(.all)) ?? []).prefix(7)) }
        .onChange(of: entries.map(\.id), initial: true) { _, ids in if highlighted.map(ids.contains) != true { highlighted = ids.first } }
        #if os(macOS)
        .onExitCommand { model.showsSearch = false }
        #else
        .onKeyPress(.escape) { model.showsSearch = false; return .handled }
        #endif
    }

    private func list(_ entries: [SearchEntry], query: String) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if query.isEmpty { Text("Recently Added").type(.caption, weight: .semibold).foregroundStyle(Theme.muted).padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 4) }
                    ForEach(entries) { entry in
                        SearchRow(entry: entry, query: query)
                            .pillTarget(entry.id).id(entry.id)
                            .onTapGesture { model.choose(entry) }
                            // Only update highlight on pointer movement so arriving rows don't steal focus under a stationary cursor.
                            .onContinuousHover(coordinateSpace: .global) { if case .active(let place) = $0 { if let lastPointer, lastPointer != place { highlighted = entry.id }; lastPointer = place } }
                            .accessibilityAddTraits(entry.id == highlighted ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .stretchPill(highlighted, radius: Radius.inner(Radius.card, padding: 8), fill: Theme.pressed)
                .padding(8)
            }
            .frame(maxHeight: 420).fixedSize(horizontal: false, vertical: true)
            .onChange(of: highlighted) { if let highlighted { scroll.scrollTo(highlighted) } }
        }
    }
    @State private var lastPointer: CGPoint?

    private static var fieldSize: CGFloat {
        #if os(macOS)
        18
        #else
        20
        #endif
    }

    private func move(_ entries: [SearchEntry], by step: Int) {
        guard !entries.isEmpty else { return }
        let index = entries.firstIndex { $0.id == highlighted } ?? (step > 0 ? -1 : 0)
        highlighted = entries[(index + step + entries.count) % entries.count].id
    }
}
