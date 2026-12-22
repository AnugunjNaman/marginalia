import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct ItemRowView: View, Equatable {
    let row: ItemRow
    var showsMark = false
    var retry: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var scaledHeight: CGFloat = 120

    nonisolated static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.showsMark == b.showsMark }

    private var problem: String? { if case .failed(_, let message) = row.activity { message } else { nil } }
    private var isBare: Bool { row.activity == .idle && row.snippet.isEmpty }
    private var isWorking: Bool { if case .working = row.activity { true } else { false } }
    private var isNew: Bool { if case .working(.metadata) = row.activity { true } else { false } }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if showsMark { CategoryMark(row.category, size: 22).padding(.top, 1) }
            VStack(alignment: .leading, spacing: 3) {
                Text(LaTeXText.plain(row.title).keepingCompounds)
                    .type(.rowTitle).foregroundStyle(Theme.text)
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                    .shimmer(isNew)
                    .contentTransition(.opacity)
                    .layoutPriority(1)
                if problem == nil || !row.byline.isEmpty { byline }
                if !isBare {
                    snippet
                        .type(.body).foregroundStyle(Theme.secondary)
                        .lineLimit(3)
                        .contentTransition(.opacity)
                }
                footer
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(.easeOut(duration: 0.18), value: row)
        #if os(macOS)
        .modifier(RowHeight(full: 110, holds: isWorking))
        #else
        .frame(minHeight: isWorking && !typeSize.isAccessibilitySize ? scaledHeight : nil, alignment: .top)
        #endif
        .accessibilityElement(children: .combine)
    }

    private var snippet: Text {
        guard let problem else { return Text(LaTeXText.plain(row.snippet)) }
        return Text("\(Text(Image(systemName: "exclamationmark.triangle")).font(.caption).foregroundStyle(Theme.warning).accessibilityLabel("Problem")) \(problem)")
    }

    private var byline: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Space.s))
        return layout {
            // Non-empty space preserves line height before author metadata loads.
            let date = Words.date(row)
            Text(!row.byline.isEmpty ? row.byline : date.isEmpty ? " " : date).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).truncationMode(.middle)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            if !row.byline.isEmpty { Text(date).monospacedDigit().lineLimit(1).layoutPriority(1) }
        }
        .type(.caption).foregroundStyle(Theme.muted)
    }

    @ViewBuilder private var footer: some View {
        switch row.activity {
        case .idle: if !row.tags.isEmpty || row.relevance.map({ $0 != .little }) == true { RowTags(relevance: row.relevance, tags: row.tags).padding(.top, 2) }
        case .working(let stage):
            Text(Words.working(stage, row.category)).type(.caption, weight: .medium).foregroundStyle(Theme.secondary).shimmer().padding(.top, 2)
        case .waiting(let kind):
            Label(Words.waiting(kind), systemImage: kind == .needsKey ? "key" : kind == .offline ? "wifi.slash" : "clock")
                .labelStyle(.compact).type(.caption, weight: .medium).foregroundStyle(Theme.muted).padding(.top, 2)
        case .failed:
            Button(action: retry) {
                Text("Try Again").type(.caption, weight: .medium).foregroundStyle(Theme.text).fixedSize()
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Theme.hover, in: .rect(cornerRadius: Radius.chip, style: .continuous))
                    .contentShape(.rect.inset(by: -10))
            }
            .buttonStyle(.plain).padding(.top, 3)
        }
    }
}

private struct RowTags: View {
    let relevance: Relevance.Level?, tags: [String]
    var body: some View {
        ViewThatFits(in: .horizontal) { line(3); line(2); line(1) }.type(.caption)
    }
    private func line(_ count: Int) -> some View {
        HStack(spacing: Space.s) {
            if let relevance, relevance != .little { RelevanceHint(relevance) }
            if !tags.isEmpty { Text(tags.prefix(count).joined(separator: "  ·  ")).foregroundStyle(Theme.muted).lineLimit(1) }
        }
    }
}

#if os(macOS)
/// Caps row height at `full`, or locks it to `full` while streaming to avoid layout shifts.
private struct RowHeight: ViewModifier {
    let full: CGFloat, holds: Bool
    func body(content: Content) -> some View { Cap(full: full, holds: holds) { content } }

    private struct Cap: Layout {
        let full: CGFloat, holds: Bool
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
            // Propose `full` height so multiline snippets truncate by whole lines.
            let size = subviews[0].sizeThatFits(.init(width: proposal.width, height: full))
            return CGSize(width: proposal.width ?? size.width, height: holds ? full : min(size.height, full))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
            subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }
}
#endif

struct RelevanceHint: View {
    let level: Relevance.Level
    init(_ level: Relevance.Level) { self.level = level }
    var body: some View {
        HStack(spacing: 5) {
            Circle().strokeBorder(level == .little ? Theme.lineStrong : ItemCategory.research.accent, lineWidth: 1.5)
                .background(Circle().fill(level == .strong ? ItemCategory.research.accent : .clear))
                .frame(width: 7, height: 7).accessibilityHidden(true)
            Text(Words.level(level)).fontWeight(.medium).foregroundStyle(Theme.secondary)
        }
        .fixedSize()
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.imageScale(.small); configuration.title }
    }
}
extension LabelStyle where Self == CompactLabelStyle { static var compact: CompactLabelStyle { .init() } }

struct RowSkeleton: View {
    @State private var isVisible = false
    var body: some View {
        VStack(alignment: .leading, spacing: 34) {
            ForEach(0..<5, id: \.self) { i in
                VStack(alignment: .leading, spacing: 9) {
                    bar(i.isMultiple(of: 2) ? 0.78 : 0.62, 12)
                    bar(0.4, 9)
                    bar(0.95, 9)
                    bar(0.7, 9)
                }
                .opacity(1 - Double(i) * 0.2)
            }
        }
        .padding(.horizontal, 20).padding(.top, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(isVisible ? 1 : 0)
        .task { try? await Task.sleep(for: .milliseconds(280)); withAnimation(Motion.fade) { isVisible = true } }
        .accessibilityElement().accessibilityLabel("Loading your library")
    }
    private func bar(_ width: CGFloat, _ height: CGFloat) -> some View {
        Capsule().fill(Theme.hover).frame(height: height).containerRelativeFrame(.horizontal, alignment: .leading) { w, _ in max(0, w - 40) * width }
    }
}
