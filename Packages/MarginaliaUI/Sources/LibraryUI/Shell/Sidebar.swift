import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @State private var showsAllTags = false
    private let tagLimit = 10

    var body: some View {
        let info = model.sidebar
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(ItemCategory.allCases) { category in
                    SidebarRow(filter: .category(category), title: category.title, count: info.counts[category] ?? 0, mark: category)
                }
                if !info.projects.isEmpty {
                    SidebarHeading("Projects")
                    ForEach(info.projects, id: \.name) { project in
                        SidebarRow(filter: .project(project.name), title: project.name, count: project.count)
                    }
                }
                if !info.tags.isEmpty {
                    SidebarHeading("Tags")
                    ForEach(showsAllTags ? info.tags[...] : info.tags.prefix(tagLimit), id: \.name) { tag in
                        SidebarRow(filter: .tag(tag.name), title: tag.name, count: tag.count)
                    }
                    if info.tags.count > tagLimit {
                        Button(showsAllTags ? "Show Fewer" : "Show All \(info.tags.count)") { withAnimation(Motion.soft) { showsAllTags.toggle() } }
                            .buttonStyle(.plain).type(.caption, weight: .medium).foregroundStyle(Theme.muted)
                            .padding(.leading, 9).frame(minHeight: Metrics.control - 4).contentShape(.rect)
                    }
                }
            }
            .stretchPill(model.filter, radius: Radius.control)
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    static var mark: CGFloat {
        #if os(macOS)
        20
        #else
        26
        #endif
    }
}

private struct SidebarRow: View {
    let filter: LibraryFilter, title: String, count: Int
    var mark: ItemCategory?
    @Environment(AppModel.self) private var model
    @State private var isHovering = false

    var body: some View {
        let isSelected = model.filter == filter
        Button { model.filter = filter } label: {
            HStack(spacing: 0) {
                if let mark { CategoryMark(mark, size: Sidebar.mark).padding(.trailing, 9) }
                Text(title).type(.body, weight: isSelected ? .semibold : mark == nil ? .regular : .medium).foregroundStyle(Theme.text).lineLimit(1).help(title)
                Spacer(minLength: 6)
                if count > 0 {
                    Text(count, format: .number).type(.caption, weight: .medium).monospacedDigit()
                        .foregroundStyle(Theme.muted).contentTransition(.numericText(value: Double(count)))
                        .animation(Motion.settle, value: count)
                }
            }
            .padding(.leading, mark == nil ? 9 : 8).padding(.trailing, 10)
            .frame(minHeight: mark == nil ? Metrics.control - 2 : Metrics.control)
            .background(isHovering && !isSelected ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.control, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pillTarget(filter)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SidebarHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).type(.caption, weight: .semibold).foregroundStyle(Theme.muted)
            .padding(.leading, 9).padding(.top, 20).padding(.bottom, 5).accessibilityAddTraits(.isHeader)
    }
}
