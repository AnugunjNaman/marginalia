import DesignSystem
import MarginaliaCore
import SwiftUI

// Solid bar for user points, dotted line for AI points (distinguishable without color).
struct OriginMark: View {
    let origin: IdeaDraft.Point.Origin
    static let width: CGFloat = 3
    var body: some View {
        Canvas { context, size in
            guard origin == .ai else {
                context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: Self.width / 2), with: .color(MarginaliaCore.Category.ideas.accent))
                return
            }
            // Space dots evenly so the first and last align with the top and bottom edges.
            let gaps = max(2, ((size.height - Self.width) / 5.5).rounded()), step = (size.height - Self.width) / gaps
            for dot in 0...Int(gaps) {
                context.fill(Path(ellipseIn: CGRect(x: 0.25, y: CGFloat(dot) * step + 0.25, width: Self.width - 0.5, height: Self.width - 0.5)), with: .color(Theme.muted))
            }
        }
        .frame(width: Self.width).padding(.vertical, 2)
        .accessibilityHidden(true)
    }
}

struct OriginLegend: View {
    var body: some View {
        AdaptiveRow(spacing: Space.l) {
            entry(.yours, "From What You Said")
            entry(.ai, "Added by AI")
        }
        .accessibilityHidden(true)
    }
    private func entry(_ origin: IdeaDraft.Point.Origin, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 7) { OriginMark(origin: origin).frame(height: 17); Text(text).type(.caption).foregroundStyle(Theme.muted).lineLimit(1) }
    }
}

struct PointSection: View {
    let title: LocalizedStringKey
    let points: [IdeaDraft.Point]
    let references: [Reference]
    let open: (Reference) -> Void

    var body: some View {
        if !points.isEmpty {
            VStack(alignment: .leading, spacing: Space.m) {
                SectionHeading(title)
                ForEach(Array(IdeaDraft.runs(points).enumerated()), id: \.offset) { _, run in
                    HStack(alignment: .top, spacing: Space.m) {
                        OriginMark(origin: run[0].origin)
                        VStack(alignment: .leading, spacing: Space.m) { ForEach(run) { point($0) } }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func point(_ point: IdeaDraft.Point) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            MathText(point.text).foregroundStyle(point.origin == .yours ? Theme.text : Theme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(point.origin == .yours ? "You said: \(point.text)" : "Added by AI: \(point.text)")
            let cited = references.filter { point.referenceIDs.contains($0.id) }
            if !cited.isEmpty { FlowLayout(spacing: Space.s, lineSpacing: Space.xs) { ForEach(cited) { CitationButton(reference: $0, open: open) } } }
        }
    }
}

struct CitationButton: View {
    let reference: Reference
    let open: (Reference) -> Void
    @State private var hovering = false
    var body: some View {
        Button { open(reference) } label: {
            Text(reference.shortCitation).type(.caption, weight: .medium).foregroundStyle(hovering ? Theme.text : Theme.muted).underline(hovering)
                .lineLimit(1).contentShape(.rect.inset(by: Metrics.inlineReach * 2))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(reference.title)
        .accessibilityLabel("Cites \(reference.title)")
    }
}

struct PriorWorkSection: View {
    let work: [IdeaDraft.PriorWork]
    let references: [Reference]
    let open: (Reference) -> Void
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if !work.isEmpty {
            VStack(alignment: .leading, spacing: Space.m) {
                SectionHeading("Closest Prior Work")
                ForEach(Array(work.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Hairline() }
                    entry(item)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        }
    }

    private func entry(_ item: IdeaDraft.PriorWork) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let reference = references.first(where: { $0.id == item.referenceID }) {
                Button { open(reference) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reference.title.keepingCompounds).type(.rowTitle).foregroundStyle(Theme.text)
                        Text(reference.byline).type(.caption).foregroundStyle(Theme.muted)
                    }
                    .multilineTextAlignment(.leading).contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            let sideBySide = width > 460 && !typeSize.isAccessibilitySize
            let layout = sideBySide ? AnyLayout(HStackLayout(alignment: .top, spacing: Space.xl)) : AnyLayout(VStackLayout(alignment: .leading, spacing: Space.m))
            layout {
                half("What It Does", item.relation, Theme.secondary)
                half("How Yours Differs", item.difference, Theme.text)
            }
        }
    }

    private func half(_ label: LocalizedStringKey, _ text: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).type(.caption, weight: .medium).foregroundStyle(Theme.muted)
            MathText(text).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
