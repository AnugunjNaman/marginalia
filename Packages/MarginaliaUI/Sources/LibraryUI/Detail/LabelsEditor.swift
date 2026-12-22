import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct LabelsEditor: View {
    let detail: ItemDetail
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let projects = detail.user.projects, tags = detail.tags
        FlowLayout(spacing: 5, lineSpacing: 5, keepsLastInCompany: true) {
            ForEach(projects, id: \.self) { name in
                LabelChip(name: name, symbol: "folder") { model.filter = .project(name) } remove: { set(projects.filter { $0 != name }, .project) }
            }
            ForEach(tags, id: \.self) { name in
                LabelChip(name: name) { model.filter = .tag(name) } remove: { set(tags.filter { $0 != name }, .tag) }
            }
            AddLabel(projects: projects, tags: tags, change: set)
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: projects + tags)
    }

    enum Kind { case project, tag }

    private func set(_ names: [String], _ kind: Kind) {
        let id = detail.id
        model.perform { backend in
            switch kind {
            case .project: try await backend.setProjects(id, names)
            case .tag: try await backend.setTags(id, names)
            }
        }
    }
}

private struct LabelChip: View {
    let name: String
    var symbol: String?
    let show: () -> Void, remove: () -> Void
    @State private var isHovering = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: show) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).imageScale(.small) }
                Text(name).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).multilineTextAlignment(.leading)
            }
            .labelChip(fill: isHovering ? Theme.pressed : Theme.hover)
        }
        .buttonStyle(.plain).onHover { isHovering = $0 }
        .contextMenu {
            Button("Show All", systemImage: "line.3.horizontal.decrease", action: show)
            Button("Remove", systemImage: "minus.circle", role: .destructive, action: remove)
        }
        .accessibilityAction(named: "Remove", remove)
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }
}

extension View {
    fileprivate func labelChip(fill: Color) -> some View {
        type(.caption, weight: .medium).foregroundStyle(Theme.secondary)
            .padding(.horizontal, 8).frame(minHeight: LabelMetrics.height)
            .background(fill, in: .rect(cornerRadius: Radius.chip, style: .continuous))
            .contentShape(.rect.inset(by: LabelMetrics.reach))
    }
}

private enum LabelMetrics {
    #if os(macOS)
    static let height: CGFloat = 22, reach: CGFloat = 0
    #else
    static let height: CGFloat = 30, reach: CGFloat = -7
    #endif
}

private struct AddLabel: View {
    let projects: [String], tags: [String], change: ([String], LabelsEditor.Kind) -> Void
    @State private var isOpen = false
    @State private var isHovering = false

    var body: some View {
        Button { isOpen = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus").imageScale(.small)
                if projects.isEmpty, tags.isEmpty { Text("Add Tag or Project") }
            }
            .frame(minWidth: 8)
            .labelChip(fill: isHovering || isOpen ? Theme.pressed : Theme.hover)
        }
        .buttonStyle(.plain).onHover { isHovering = $0 }
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            LabelPicker(projects: projects, tags: tags, change: change).presentationCompactAdaptation(.popover)
        }
        .help("Add or Remove Tags and Projects")
        .accessibilityLabel("Add or Remove Tags and Projects")
    }
}

private struct LabelPicker: View {
    let change: ([String], LabelsEditor.Kind) -> Void
    @State private var projects: [String]
    @State private var tags: [String]
    @State private var text = ""
    @FocusState private var isFocused: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(projects: [String], tags: [String], change: @escaping ([String], LabelsEditor.Kind) -> Void) {
        self.change = change; _projects = State(initialValue: projects); _tags = State(initialValue: tags)
    }

    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func current(_ kind: LabelsEditor.Kind) -> [String] { kind == .tag ? tags : projects }
    private func matches(_ kind: LabelsEditor.Kind) -> [String] {
        let known = kind == .tag ? model.sidebar.tags.map(\.name) : model.sidebar.projects.map(\.name), current = current(kind)
        let all = current + known.filter { !current.contains($0) }
        return typed.isEmpty ? all : all.filter { $0.localizedCaseInsensitiveContains(typed) }
    }
    private func isNew(_ kind: LabelsEditor.Kind) -> Bool { !typed.isEmpty && !matches(kind).contains { $0.localizedCaseInsensitiveCompare(typed) == .orderedSame } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Find or add a tag or project", text: $text)
                .textFieldStyle(.plain).type(.body).foregroundStyle(Theme.text).tint(Theme.signal)
                .padding(.horizontal, 10).frame(minHeight: Metrics.control)
                .background(Theme.field, in: .rect(cornerRadius: Radius.control, style: .continuous))
                .focused($isFocused)
                .onSubmit(submit)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) { section("Tags", .tag); section("Projects", .project) }
            }
            .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8).frame(width: 260)
        .onAppear { isFocused = true }
    }

    @ViewBuilder private func section(_ title: String, _ kind: LabelsEditor.Kind) -> some View {
        let matches = matches(kind), current = current(kind)
        if !matches.isEmpty || isNew(kind) {
            Text(title).type(.caption, weight: .semibold).foregroundStyle(Theme.muted).padding(.leading, 8).padding(.top, 8).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
            ForEach(matches.prefix(30), id: \.self) { name in
                PickerRow(title: name, symbol: current.contains(name) ? "checkmark" : nil) { toggle(name, kind) }
                    .accessibilityAddTraits(current.contains(name) ? .isSelected : [])
            }
            if isNew(kind) { PickerRow(title: kind == .tag ? "New Tag “\(typed)”" : "New Project “\(typed)”", symbol: "plus") { toggle(typed, kind) } }
        }
    }

    private func submit() {
        if typed.isEmpty { dismiss() }
        else if let tag = matches(.tag).first { toggle(tag, .tag) }
        else if let project = matches(.project).first { toggle(project, .project) }
        else { toggle(typed, .tag) }
    }

    private func toggle(_ name: String, _ kind: LabelsEditor.Kind) {
        var names = current(kind)
        if let index = names.firstIndex(of: name) { names.remove(at: index) } else { names.append(name) }
        if kind == .tag { tags = names } else { projects = names }
        text = ""
        change(names, kind)
    }
}

private struct PickerRow: View {
    let title: String, symbol: String?, action: () -> Void
    @State private var isHovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol ?? "checkmark").imageScale(.small).fontWeight(.semibold).opacity(symbol == nil ? 0 : 1).frame(width: 14)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .type(.body).foregroundStyle(Theme.text)
            .padding(.horizontal, 8).frame(minHeight: Metrics.control - 2)
            .background(isHovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.chip, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { isHovering = $0 }
    }
}
