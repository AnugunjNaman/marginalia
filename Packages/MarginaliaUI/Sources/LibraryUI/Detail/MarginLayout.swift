import DesignSystem
import SwiftUI

/// Two-column layout with a reading column and a side margin for notes and evidence.
/// Notes align to the preceding block's first baseline; evidence blocks wait for the prior quote
/// to clear so each claim and quote stay aligned. Collapses inline when `hasMargin` is false.
struct MarginLayout: Layout {
    var hasMargin: Bool

    enum Role { case block, note, evidence }
    struct RoleKey: LayoutValueKey { static let defaultValue = Role.block }
    struct GapKey: LayoutValueKey { static let defaultValue: CGFloat = 0 }

    struct Arrangement { var width: CGFloat = -1; var frames: [CGRect] = []; var size = CGSize.zero }
    func makeCache(subviews: Subviews) -> Arrangement { Arrangement() }
    func updateCache(_ cache: inout Arrangement, subviews: Subviews) { cache = Arrangement() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Arrangement) -> CGSize {
        let width = proposal.width ?? Page.breakpoint
        if cache.width != width { cache = arrange(subviews, width: width) }
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Arrangement) {
        if cache.width != bounds.width { cache = arrange(subviews, width: bounds.width) }
        for (view, frame) in zip(subviews, cache.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(width: frame.width, height: frame.height))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> Arrangement {
        let page = Page.columns(in: width, hasMargin: hasMargin), x = page.x, column = page.column, margin = page.margin
        var frames: [CGRect] = [], y: CGFloat = 0, noteBottom: CGFloat = 0, baseline: CGFloat = 0

        var lastNote = Role.block
        for (index, view) in subviews.enumerated() {
            let role = view[RoleKey.self], isNote = hasMargin && role != .block
            let proposal = ProposedViewSize(width: isNote ? margin : column, height: nil)
            let size = view.dimensions(in: proposal)
            if isNote {
                let top = max(baseline - size[.firstTextBaseline], noteBottom)
                frames.append(CGRect(x: x + column + Page.gutter, y: top, width: margin, height: size.height))
                noteBottom = top + size.height + 18
                lastNote = role
            } else {
                if size.height > 0 { y += frames.isEmpty ? 0 : view[GapKey.self] }
                if hasMargin, lastNote == .evidence, index + 1 < subviews.count, subviews[index + 1][RoleKey.self] == .evidence { y = max(y, noteBottom) }
                frames.append(CGRect(x: x, y: y, width: column, height: size.height))
                baseline = y + size[.firstTextBaseline]
                y += size.height
            }
        }
        return Arrangement(width: width, frames: frames, size: CGSize(width: width, height: max(y, noteBottom)))
    }
}

extension View {
    func block(gap: CGFloat = Space.s) -> some View { layoutValue(key: MarginLayout.GapKey.self, value: gap) }
    func marginNote(gap: CGFloat = Space.s, isEvidence: Bool = false) -> some View {
        layoutValue(key: MarginLayout.RoleKey.self, value: isEvidence ? .evidence : .note).layoutValue(key: MarginLayout.GapKey.self, value: gap)
    }
}
