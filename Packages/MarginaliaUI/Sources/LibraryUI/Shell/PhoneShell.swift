#if os(iOS)
import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct PhoneShell: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsBrief = false
    @State private var recent: [ItemRow] = []

    private enum Route: Hashable { case item(ItemID), brief }

    var body: some View {
        NavigationStack(path: path) {
            ZStack {
                ItemList().opacity(model.showsSearch ? 0 : 1).accessibilityHidden(model.showsSearch)
                if model.showsSearch { PhoneSearch(recent: recent).transition(.opacity) }
            }
            .animation(Motion.respecting(reduceMotion, Motion.fade), value: model.showsSearch)
            .background(Theme.app.ignoresSafeArea())
            .safeAreaBar(edge: .top, spacing: 0) { if !model.showsSearch { CategorySwitcher().transition(.opacity) } }
            .safeAreaBar(edge: .bottom, spacing: 0) { if model.picked == nil { BottomBar() } }
            .navigationTitle(model.showsSearch ? "Search" : Words.title(model.filter))
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                if !model.showsSearch {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        PickButton()
                        if !model.sidebar.projects.isEmpty || !model.sidebar.tags.isEmpty { FilterMenu() }
                        Button("Settings", systemImage: "gearshape") { model.showsSettings = true }
                    }
                }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .item(let id): PushedItem(id: id)
                case .brief: PushedBrief()
                }
            }
        }
        .environment(\.showsBrief, $showsBrief)
        .onAppear { model.opensNewItems = false }
        .onChange(of: model.showsSearch) { if model.showsSearch { Task { recent = Array(((try? await model.backend.rows(.all)) ?? []).prefix(8)) } } }
        .sensoryFeedback(.selection, trigger: model.filter)
        .sensoryFeedback(.success, trigger: model.toast) { _, toast in toast?.tone == .success }
        .sensoryFeedback(.error, trigger: model.toast) { _, toast in toast?.tone == .problem }
    }

    private var path: Binding<[Route]> {
        Binding { (showsBrief ? [.brief] : []) + (model.selection.map { [.item($0)] } ?? []) } set: { new in
            if !new.contains(where: { if case .item = $0 { true } else { false } }) { model.selection = nil }
            if !new.contains(.brief) { showsBrief = false }
        }
    }
}

/// Retains the detail snapshot during pop transitions after `model.detail` clears.
private struct PushedItem: View {
    let id: ItemID
    @Environment(AppModel.self) private var model
    @Environment(\.slots) private var slots
    @State private var kept: ItemDetail?

    var body: some View {
        let detail = model.detail?.id == id ? model.detail : kept?.id == id ? kept : nil
        ZStack {
            Theme.card.ignoresSafeArea()
            if let detail {
                // Explicit .id resets child state (e.g. NotesDraft) when navigating directly between linked items.
                Group { if detail.item.category == .ideas, let slots { slots.ideaDetail(detail) } else { ItemPage(detail: detail) } }.id(detail.id)
            } else { ReaderWait(text: "Opening", problem: nil) {} }
        }
        .toolbarTitleDisplayMode(.inline)
        .onChange(of: model.detail, initial: true) { if let new = model.detail, new.id == id { kept = new } }
    }
}

private struct PushedBrief: View {
    @Environment(\.slots) private var slots
    var body: some View {
        ZStack { Theme.card.ignoresSafeArea(); if let slots { slots.researchHome() } }.toolbarTitleDisplayMode(.inline)
    }
}

struct CategorySwitcher: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(ItemCategory.allCases) { category in
                        let filter = LibraryFilter.category(category), isSelected = model.filter == filter
                        Button { model.filter = filter } label: {
                            Text(category.title).type(.body, weight: isSelected ? .semibold : .medium)
                                .foregroundStyle(isSelected ? Theme.text : Theme.secondary).fixedSize()
                                .padding(.horizontal, 12).frame(minHeight: 36)
                                .pillTarget(filter)
                                .contentShape(.rect.inset(by: -4))
                        }
                        .buttonStyle(.plain).id(category)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityValue(Words.count(model.sidebar.counts[category] ?? 0, in: category))
                    }
                }
                .stretchPill(model.filter, radius: 18)
                .padding(.horizontal, 16).padding(.vertical, 4)
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onChange(of: model.filter, initial: true) { if case .category(let c) = model.filter { withAnimation(Motion.soft) { scroll.scrollTo(c) } } }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Categories")
    }
}

private struct FilterMenu: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Menu("Projects and Tags", systemImage: "line.3.horizontal.decrease") {
            Section("Projects") { ForEach(model.sidebar.projects, id: \.name) { p in Button(p.name, systemImage: "folder") { model.filter = .project(p.name) } } }
            Section("Tags") { ForEach(model.sidebar.tags.prefix(20), id: \.name) { t in Button(t.name, systemImage: "number") { model.filter = .tag(t.name) } } }
        }
    }
}

private struct BottomBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    private let height: CGFloat = 52

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary).accessibilityHidden(true)
                TextField("Search", text: $model.query, prompt: Text("Search").foregroundStyle(Theme.secondary))
                    .focused($isFocused).submitLabel(.search).autocorrectionDisabled().tint(Theme.signal)
            }
            .type(.reading).foregroundStyle(Theme.text)
            .padding(.horizontal, 18).frame(minHeight: height)
            .contentShape(.capsule).onTapGesture { isFocused = true }
            .glassEffect(.regular.interactive(), in: .capsule)
            Button {
                if model.showsSearch { model.showsSearch = false } else { model.showsAdd = true }
            } label: {
                Label(model.showsSearch ? "Close Search" : "Add", systemImage: "plus")
                    .rotationEffect(.degrees(model.showsSearch ? 45 : 0))
            }
            .buttonStyle(PlusButtonStyle(size: height))
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 8)
        .animation(Motion.respecting(reduceMotion, Motion.settle), value: model.showsSearch)
        .sensoryFeedback(.impact(weight: .light), trigger: model.showsAdd) { _, shows in shows }
        .onChange(of: isFocused) { if isFocused { model.showsSearch = true } }
        .onChange(of: model.showsSearch) { if model.showsSearch { isFocused = true } else { isFocused = false; model.query = "" } }
    }
}

private struct PhoneSearch: View {
    let recent: [ItemRow]
    @Environment(AppModel.self) private var model

    var body: some View {
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines), entries = SearchEntry.list(model, recent: recent)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if query.isEmpty { Text("Recently Added").type(.caption, weight: .semibold).foregroundStyle(Theme.muted).padding(.horizontal, 10).padding(.vertical, 6) }
                ForEach(entries) { entry in
                    Button { model.choose(entry) } label: { SearchRow(entry: entry, query: query).frame(minHeight: 56) }.buttonStyle(.plain)
                }
                if entries.isEmpty, !query.isEmpty, !model.isSearching { SearchMessage(query: query) }
            }
            .padding(.horizontal, 6)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.app)
    }
}
#endif
