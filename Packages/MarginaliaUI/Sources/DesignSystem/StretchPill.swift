import SwiftUI

private struct PillTargets: PreferenceKey {
    static var defaultValue: [AnyHashable: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [AnyHashable: Anchor<CGRect>], nextValue: () -> [AnyHashable: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    public func pillTarget(_ id: some Hashable) -> some View {
        anchorPreference(key: PillTargets.self, value: .bounds) { [AnyHashable(id): $0] }
    }

    /// Draws a selection highlight that stretches across `pillTarget` views when selection changes.
    public func stretchPill<ID: Hashable>(_ selection: ID?, radius: CGFloat = Radius.control, fill: Color = Theme.pressed) -> some View {
        let id = selection.map { AnyHashable($0) }
        return backgroundPreferenceValue(PillTargets.self) { targets in
            GeometryReader { proxy in
                StretchPill(id: id, rect: id.flatMap { targets[$0] }.map { proxy[$0] },
                            size: proxy.size, radius: radius, fill: fill)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
        .transformPreference(PillTargets.self) { $0 = [:] }
    }
}

private struct StretchPill: View {
    let id: AnyHashable?, rect: CGRect?, size: CGSize, radius: CGFloat, fill: Color
    @State private var shown: CGRect?
    @State private var movesForward = true
    @State private var animates = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Place: Equatable { var id: AnyHashable?, rect: CGRect? }

    var body: some View {
        ZStack {
            if let shown {
                RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill)
                    .padding(.init(top: shown.minY, leading: shown.minX, bottom: 0, trailing: 0))
                    .animation(spring(leads: !movesForward), value: Start(shown))
                    .padding(.init(top: 0, leading: 0, bottom: size.height - shown.maxY, trailing: size.width - shown.maxX))
                    .animation(spring(leads: movesForward), value: End(shown))
                    .id(reduceMotion ? id : nil)
                    .transition(.opacity)
            }
        }
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: shown == nil)
        .animation(reduceMotion ? .easeOut(duration: 0.12) : nil, value: id)
        .onChange(of: Place(id: id, rect: rect), initial: true) { old, new in
            // Only animate when selection changes, not on layout or resize updates.
            animates = old.id != new.id && shown != nil && !reduceMotion
            if let from = shown, let to = new.rect { movesForward = (to.midY, to.midX) > (from.midY, from.midX) }
            shown = new.rect
        }
    }

    private func spring(leads: Bool) -> Animation? { animates ? (leads ? Motion.lead : Motion.trail) : nil }

    private struct Start: Equatable { var x, y: CGFloat; init(_ r: CGRect) { x = r.minX; y = r.minY } }
    private struct End: Equatable { var x, y: CGFloat; init(_ r: CGRect) { x = r.maxX; y = r.maxY } }
}
