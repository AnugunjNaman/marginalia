import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct SplitShell: View {
    @Environment(AppModel.self) private var model
    /// Persisted so narrow windows reopen without expanding to fit a sidebar.
    @AppStorage("showsSidebar") private var showsSidebar = true
    /// True only when auto-hidden for narrow width, distinguishing from manual collapse.
    @AppStorage("sidebarSteppedAside") private var steppedAside = false
    @State private var columns: NavigationSplitViewVisibility
    @State private var isRoomy = true
    @State private var lastOpen: [LibraryFilter: ItemID] = [:]

    init() {
        let isHidden = UserDefaults.standard.object(forKey: "showsSidebar") as? Bool == false
        _columns = State(initialValue: isHidden ? .doubleColumn : .all)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar().navigationSplitViewColumnWidth(min: 200, ideal: 232, max: 300)
        } content: {
            ItemList()
                .navigationTitle(Words.title(model.filter))
                #if os(macOS)
                .navigationSubtitle(count)
                // Standard macOS window title reserves too much width for the compact column.
                .toolbar(removing: hidesSidebar ? .title : nil)
                .toolbar { if hidesSidebar { ToolbarItem(placement: .navigation) { CompactTitle(title: Words.title(model.filter), count: count) }.sharedBackgroundVisibility(.hidden) } }
                #endif
                .toolbar { ListToolbar() }
                // Extra width clears window controls when sidebar is hidden; must follow toolbar modifiers.
                .navigationSplitViewColumnWidth(min: hidesSidebar ? 330 : 280, ideal: hidesSidebar ? 330 : 304, max: 460)
        } detail: {
            DetailPane().navigationSplitViewColumnWidth(min: 380, ideal: 720)
        }
        #if os(macOS)
        .frame(minWidth: 700, minHeight: 440)
        #endif
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 880 }) { roomy in
            guard roomy != isRoomy || (roomy && steppedAside) else { return }
            isRoomy = roomy
            // Defer columnVisibility update; NavigationSplitView ignores mutations during its own layout pass.
            Task {
                if !roomy, columns != .doubleColumn { steppedAside = true; columns = .doubleColumn }
                else if roomy, steppedAside { steppedAside = false; columns = .all }
            }
        }
        .onChange(of: model.selection) { _, id in if let id { lastOpen[model.filter] = id } }
        .onChange(of: model.rowsFilter, initial: true) { openSomething() }
        .onChange(of: columns) { showsSidebar = columns != .doubleColumn }
        .onAppear { model.opensNewItems = true }
    }

    private var hidesSidebar: Bool { columns == .doubleColumn }
    private var count: String {
        guard model.rowsFilter == model.filter else { return " " }
        return Words.count(model.rows.count, in: model.filter.isMixed ? nil : filterCategory)
    }
    private var filterCategory: ItemCategory? { if case .category(let c) = model.filter { c } else { nil } }

    private func openSomething() {
        guard model.selection == nil, let filter = model.rowsFilter, filter == model.filter, filter != .category(.research) else { return }
        let last = lastOpen[filter]
        model.selection = model.rows.contains { $0.id == last } ? last : model.rows.first?.id
    }
}

#if os(macOS)
private struct CompactTitle: View {
    let title: String, count: String
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).type(.rowTitle).foregroundStyle(Theme.text)
            Text(count).type(.caption).foregroundStyle(Theme.muted)
        }
        .lineLimit(1).padding(.leading, 2)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}
#endif

private struct ListToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model
    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            PickButton()
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Search", systemImage: "magnifyingglass") { model.showsSearch = true }.help("Search (⌘K)")
        }
        ToolbarSpacer(.fixed, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            Button { model.showsAdd = true } label: { Label("Add", systemImage: "plus") }
                .buttonStyle(PlusButtonStyle()).help("Add a Link, Idea or File (⌘N)")
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

struct PlusButtonStyle: ButtonStyle {
    var size: CGFloat = PlusButtonStyle.standard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.labelStyle(.iconOnly)
            .font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(Theme.inverse)
            .frame(width: size, height: size)
            .background(Theme.text, in: .circle).contentShape(.circle)
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
    }
    static var standard: CGFloat {
        #if os(macOS)
        30
        #else
        38
        #endif
    }
}
