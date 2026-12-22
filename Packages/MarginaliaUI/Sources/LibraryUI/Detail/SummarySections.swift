import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct SummarySections: View {
    let detail: ItemDetail, hasMargin: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let draft = model.partialSummaries[detail.id]
        let summary = draft ?? detail.ai.summary
        let isWriting = draft != nil
        Group {
            if let summary {
                if !summary.tldr.isEmpty {
                    SectionHeading("Summary")
                    MathText(summary.tldr, style: .lead).foregroundStyle(Theme.text).textSelection(.enabled).block(gap: 6)
                }
                if !summary.coreIdea.isEmpty {
                    SectionHeading("Core Idea")
                    MathText(summary.coreIdea).foregroundStyle(Theme.text).textSelection(.enabled).block(gap: 6)
                }
                BulletSection("What’s New", summary.contributions)
                if !summary.results.isEmpty {
                    SectionHeading("Main Results")
                    ForEach(summary.results) { ResultRow(result: $0, hasMargin: hasMargin, isFirst: $0.id == summary.results.first?.id, isWriting: isWriting) }
                }
                BulletSection("Limitations", summary.limitations)
            } else if let abstract = detail.item.abstract, !abstract.isEmpty {
                SectionHeading(detail.item.category == .arxiv ? "Abstract" : "Description")
                MathText(abstract).foregroundStyle(Theme.secondary).textSelection(.enabled).block(gap: 6)
            }
            if !isWriting { UseSection(detail: detail, hasMargin: hasMargin) }
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 6)))
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: Shape(summary))
    }

    /// Section counts only, so animations fire when new sections appear rather than on every streamed token.
    private struct Shape: Equatable {
        var counts: [Int]
        init(_ s: Summary?) {
            counts = s.map { [$0.tldr.isEmpty ? 0 : 1, $0.coreIdea.isEmpty ? 0 : 1, $0.contributions.count, $0.results.count, $0.limitations.count] } ?? []
        }
    }
}

struct SectionHeading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).type(.heading).foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
            .block(gap: 30)
    }
}

private struct BulletSection: View {
    let title: String, items: [String]
    init(_ title: String, _ items: [String]) { self.title = title; self.items = items }
    var body: some View {
        if !items.isEmpty {
            SectionHeading(title)
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                Bullet { MathText(item).foregroundStyle(Theme.text) }.block(gap: index == 0 ? 6 : 10)
            }
        }
    }
}

struct Bullet<Content: View>: View {
    var tint = Theme.muted
    @ViewBuilder var content: Content
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 11) {
            // Offset firstTextBaseline so the dot stays vertically centered on the first line at any font size.
            Circle().fill(tint).frame(width: 4, height: 4).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }.accessibilityHidden(true)
            content.textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ResultRow: View {
    let result: ResultClaim, hasMargin: Bool, isFirst: Bool, isWriting: Bool
    @State private var isHovering = false

    var body: some View {
        Bullet(tint: isHovering ? Theme.signal : Theme.muted) { MathText(result.claim).foregroundStyle(Theme.text) }
            .contentShape(.rect).onHover { isHovering = $0 }
            // Use larger spacing between results when quotes are inline.
            .block(gap: isFirst ? 6 : hasMargin ? 10 : 18)
        if let quote = result.quote, !quote.isEmpty {
            QuoteView(quote: quote, section: result.section, status: isWriting ? .unchecked : result.verified ? .found : .missing, isLit: isHovering)
                .padding(.leading, hasMargin ? 0 : 15)
                .onHover { isHovering = $0 }
                .marginNote(gap: 7, isEvidence: true)
        }
    }
}

private struct QuoteView: View {
    enum Status { case found, missing, unchecked }
    let quote: String, section: String?, status: Status, isLit: Bool

    static func oneLine(_ quote: String) -> String {
        quote.replacing(/\s+/, with: " ").replacing(/·(?: ·)+/, with: "·").trimmingCharacters(in: .init(charactersIn: " \"“”"))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Capsule().fill(isLit ? Theme.signal : Theme.lineStrong).frame(width: 2)
            VStack(alignment: .leading, spacing: 4) {
                MathText("“\(Self.oneLine(quote))”", style: .quote)
                    .foregroundStyle(status == .missing ? Theme.muted : isLit ? Theme.text : Theme.secondary)
                    .textSelection(.enabled)
                switch status {
                case .found: if let section { Text(section).foregroundStyle(Theme.muted).lineLimit(1).help(section) }
                case .missing: Label("Quote not found in the source", systemImage: "exclamationmark.triangle").labelStyle(.compact).foregroundStyle(Theme.warning)
                case .unchecked: EmptyView()
                }
            }
            .type(.caption)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.fade, value: isLit)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(status == .missing ? "Quote not found in the source: \(LaTeXText.spoken(quote))" : "Quote from the source: \(LaTeXText.spoken(quote))")
    }
}

struct UseSection: View {
    let detail: ItemDetail, hasMargin: Bool

    /// Deduplicates related item links across uses so each item appears only beside its first mention.
    nonisolated static func firstMentions(_ lists: [[ItemID]]) -> [[ItemID]] {
        var seen: Set<ItemID> = []
        return lists.map { $0.filter { seen.insert($0).inserted } }
    }

    var body: some View {
        if let relevance = detail.ai.relevance {
            HStack(spacing: Space.m) {
                Text("Use for My Research").type(.heading).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                RelevanceHint(relevance.level).type(.caption)
                Spacer(minLength: 0)
            }
            .block(gap: 30)
            MathText(relevance.headline).foregroundStyle(Theme.text).textSelection(.enabled).block(gap: 6)
            let links = Self.firstMentions(relevance.uses.map(\.relatedItemIDs))
            ForEach(Array(relevance.uses.enumerated()), id: \.element.id) { index, use in
                Bullet { MathText(use.text).foregroundStyle(Theme.text) }.block(gap: 10)
                if !links[index].isEmpty {
                    VStack(alignment: .leading, spacing: 4) { ForEach(links[index], id: \.self) { ItemLink(id: $0) } }
                        .padding(.leading, hasMargin ? 0 : 15)
                        .marginNote(gap: 4)
                }
            }
        }
    }
}

struct LinkedItems: View {
    let ids: [ItemID]
    var body: some View {
        if !ids.isEmpty {
            SectionHeading("Linked Items")
            VStack(alignment: .leading, spacing: 4) { ForEach(ids, id: \.self) { ItemLink(id: $0) } }
                .frame(maxWidth: .infinity, alignment: .leading)
                .block(gap: 6)
        }
    }
}

struct ItemLink: View {
    let id: ItemID
    @Environment(AppModel.self) private var model
    @State private var target: (title: String, category: ItemCategory)?
    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .leading) {
            if let target {
                Button { model.open(id, in: target.category) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: target.category.symbol).foregroundStyle(target.category.accent).imageScale(.small).frame(minWidth: 14)
                        Text(LaTeXText.plain(target.title)).foregroundStyle(isHovering ? Theme.text : Theme.secondary).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .type(.body)
                    .padding(.vertical, 5).padding(.horizontal, 8)
                    .background(isHovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.chip, style: .continuous))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).linkPointer().onHover { isHovering = $0 }
                .padding(.leading, -8)
            } else {
                // Reserve single-line height before async detail load finishes.
                Text(" ").type(.body).padding(.vertical, 5)
            }
        }
        .task(id: id) { if let detail = try? await model.backend.detail(id) { target = (detail.title, detail.item.category) } }
    }
}
