import DesignSystem
import SwiftUI

struct FlowRow<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s) { content }
            VStack(alignment: .leading, spacing: Space.s) { content }
        }
    }
}

struct AdaptiveRow<Content: View>: View {
    var alignment = VerticalAlignment.center
    var spacing = Space.s
    @ViewBuilder var content: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing)) : AnyLayout(HStackLayout(alignment: alignment, spacing: spacing))
        layout { content }
    }
}

struct CollapsibleText<Content: View>: View {
    let isExpanded: Bool
    let collapsedHeight: CGFloat
    @Binding var overflows: Bool
    @ViewBuilder var content: Content

    var body: some View {
        let isCut = overflows && !isExpanded
        content
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { overflows = $0 > collapsedHeight + 24 }
            .frame(height: isCut ? collapsedHeight : nil, alignment: .top)
            .clipped()
            .mask { LinearGradient(stops: [.init(color: .black, location: 0.5), .init(color: isCut ? .clear : .black, location: 1)], startPoint: .top, endPoint: .bottom) }
    }
}
