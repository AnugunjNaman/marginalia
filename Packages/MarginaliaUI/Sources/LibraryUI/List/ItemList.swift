import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct ItemList: View {
    @Environment(AppModel.self) private var model
    @State private var sections: [RowSection] = []
    @State private var day = Date.now

    var body: some View {
        ZStack {
            if model.rowsFilter != model.filter { if !model.hasLoaded { RowSkeleton() } }
            else if model.rows.isEmpty, !isResearch { EmptyList(filter: model.filter) }
            else { RowsContainer(sections: sections, filter: model.filter) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.app)
        .modifier(CitationPicking())
        .onChange(of: model.rows, initial: true) { sections = RowSection.group(model.rows) }
        .onChange(of: day) { sections = RowSection.group(model.rows) }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in day = .now }
    }

    /// Research always shows the pinned BriefRow at the top.
    private var isResearch: Bool { model.filter == .category(.research) }
}

#if os(macOS)
/// LazyVStack instead of List for custom selection styling and immediate keyboard focus.
private struct RowsContainer: View {
    let sections: [RowSection], filter: LibraryFilter
    @Environment(AppModel.self) private var model
    @FocusState private var isFocused: Bool

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filter == .category(.research) { BriefRow().padding(.top, Space.s).padding(.bottom, Space.xs) }
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.rows) { row in SelectableRow(row: row, showsMark: filter.isMixed) }
                        } header: { SectionTitle(section.period.title) }
                    }
                    if sections.isEmpty { ResearchHint() }
                }
                .padding(.horizontal, Space.s).padding(.bottom, Space.l)
            }
            .id(filter)
            .focusable().focusEffectDisabled().focused($isFocused)
            .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                // Don't move list selection while a modal panel is open.
                if model.showsSearch || model.showsAdd || model.showsRecorder { return .handled }
                model.moveSelection(by: press.key == .downArrow ? 1 : -1)
                return .handled
            }
            .onKeyPress(.space) {
                guard model.picked != nil, let id = model.selection else { return .ignored }
                model.pick(id)
                return .handled
            }
            .onChange(of: model.selection) { _, id in
                guard let id else { return }
                scroll.scrollTo(id)
                // Re-scroll after lazy rows materialize with actual heights.
                Task { scroll.scrollTo(id) }
            }
            .task(id: filter) {
                isFocused = true
                if let id = model.selection { scroll.scrollTo(id, anchor: .center) }
            }
        }
        .accessibilityLabel("Items")
    }
}

/// Reads selection per row so changing selection doesn't invalidate the whole list.
private struct SelectableRow: View {
    let row: ItemRow, showsMark: Bool
    @Environment(AppModel.self) private var model
    @State private var isHovering = false

    var body: some View {
        let isSelected = model.selection == row.id, picked = model.picked, isPicked = picked?.contains(row.id) == true
        PickableRow(row: row, showsMark: showsMark, picked: picked)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(isSelected ? Theme.pressed : isHovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.row, style: .continuous))
            .contentShape(.rect)
            .onTapGesture(perform: click)
            .onHover { isHovering = $0 }
            .contextMenu { ItemMenu(row) }
            .accessibilityAddTraits((picked == nil ? isSelected : isPicked) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { if picked == nil { model.selection = row.id } else { model.pick(row.id) } }
            .id(row.id)
    }

    private func click() {
        let keys = NSEvent.modifierFlags
        if model.picked != nil || (row.canBeCited && !keys.isDisjoint(with: [.command, .shift])) { model.pick(row.id, throughRun: keys.contains(.shift)) }
        else { model.selection = row.id }
    }
}
#else
private struct RowsContainer: View {
    let sections: [RowSection], filter: LibraryFilter
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if filter == .category(.research) {
                BriefRow().modifier(PlainRow())
                if sections.isEmpty { ResearchHint().modifier(PlainRow()) }
            }
            ForEach(sections) { section in
                Section {
                    ForEach(section.rows) { row in SelectableRow(row: row, showsMark: filter.isMixed) }
                } header: { SectionTitle(section.period.title) }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .listSectionSpacing(0)
        .contentMargins(.top, 0, for: .scrollContent)
        .contentMargins(.bottom, Space.l, for: .scrollContent)
        .id(filter)
    }
}

private struct PlainRow: ViewModifier {
    func body(content: Content) -> some View {
        content.listRowInsets(.init(top: 1, leading: 4, bottom: 1, trailing: 4)).listRowBackground(Color.clear).listRowSeparator(.hidden)
    }
}

private struct SelectableRow: View {
    let row: ItemRow, showsMark: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.showsBrief) private var showsBrief

    var body: some View {
        // Keep row highlighted in split view; on iPhone (`showsBrief != nil`) navigation pushes over the list.
        let picked = model.picked, isSelected = picked == nil ? showsBrief == nil && model.selection == row.id : picked?.contains(row.id) == true
        Button { if picked == nil { model.selection = row.id } else { model.pick(row.id) } } label: {
            PickableRow(row: row, showsMark: showsMark, picked: picked)
        }
        .disabled(picked != nil && !row.canBeCited)
        .buttonStyle(RowButtonStyle(isSelected: isSelected))
        .modifier(PlainRow())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if row.linkedFolderID == nil {
                Button("Delete", systemImage: "trash") { ItemActions(model: model).askToDelete(row.id, title: row.title) }.tint(Theme.danger)
            }
        }
        .swipeActions(edge: .leading) {
            if row.category != .ideas, row.category != .research {
                Button("Cite", systemImage: "quote.closing") { ItemActions(model: model).copyCitation(row.id) }.tint(Theme.secondary)
            }
        }
        .contextMenu { ItemMenu(row) }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct RowButtonStyle: ButtonStyle {
    let isSelected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(isSelected || configuration.isPressed ? Theme.pressed : .clear, in: .rect(cornerRadius: Radius.row, style: .continuous))
            .contentShape(.rect)
    }
}
#endif

private struct PickableRow: View {
    let row: ItemRow, showsMark: Bool, picked: Set<ItemID>?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let picked {
                PickMark(isPicked: picked.contains(row.id), isAvailable: row.canBeCited)
                    .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
            }
            ItemRowView(row: row, showsMark: showsMark) { ItemActions(model: model).retry(row.id) }.equatable()
                .opacity(picked == nil || row.canBeCited ? 1 : 0.45)
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: picked != nil)
    }
}

extension LibraryFilter {
    var isMixed: Bool { if case .category = self { false } else { true } }
}

private struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).type(.caption, weight: .semibold).foregroundStyle(Theme.muted)
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 1)
            .accessibilityAddTraits(.isHeader)
            #if os(iOS)
            .listRowInsets(.init(top: 0, leading: 4, bottom: 0, trailing: 4))
            #endif
    }
}

private struct BriefRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.showsBrief) private var showsBrief
    @State private var isHovering = false

    var body: some View {
        let isSelected = showsBrief == nil && model.selection == nil
        Button { if let showsBrief { showsBrief.wrappedValue = true } else { model.selection = nil } } label: {
            HStack(spacing: 10) {
                CategoryMark(.research, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Research Brief").type(.rowTitle).foregroundStyle(Theme.text)
                    Text("What you work on, in one page").type(.caption).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                if showsBrief != nil { Image(systemName: "chevron.forward").type(.caption, weight: .semibold).foregroundStyle(Theme.muted) }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(isSelected ? Theme.pressed : isHovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.row, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct ResearchHint: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        EmptyList(filter: .category(.research)).padding(.top, Space.xl)
    }
}

extension EnvironmentValues {
    /// Non-nil on iPhone where the Research Brief is pushed; nil in split view where it fills the detail pane.
    @Entry var showsBrief: Binding<Bool>?
}
