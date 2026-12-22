import SwiftUI

public struct FlowLayout: Layout {
    var spacing: CGFloat, lineSpacing: CGFloat, keepsLastInCompany: Bool
    /// Moves the penultimate item onto the last line so the final item isn't orphaned.
    public init(spacing: CGFloat = 6, lineSpacing: CGFloat = 6, keepsLastInCompany: Bool = false) {
        self.spacing = spacing; self.lineSpacing = lineSpacing; self.keepsLastInCompany = keepsLastInCompany
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }
    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let frames = arrange(subviews, width: bounds.width).frames
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0, lineStart = 0
        func closeLine() {
            for i in lineStart..<frames.count { frames[i].origin.y += (line - frames[i].height) / 2 }
            lineStart = frames.count
        }
        let sizes = subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            // Clamp oversized subviews to the available width so they can wrap.
            return size.width <= width ? size : CGSize(width: width, height: view.sizeThatFits(.init(width: width, height: nil)).height)
        }
        for (index, size) in sizes.enumerated() {
            let bringsLast = keepsLastInCompany && index > 0 && index == sizes.count - 2 && x + size.width + spacing + sizes[index + 1].width > width
            if x > 0, x + size.width > width || bringsLast { closeLine(); x = 0; y += line + lineSpacing; line = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing; line = max(line, size.height); widest = max(widest, x - spacing)
        }
        closeLine()
        return (frames, CGSize(width: widest, height: y + line))
    }
}
