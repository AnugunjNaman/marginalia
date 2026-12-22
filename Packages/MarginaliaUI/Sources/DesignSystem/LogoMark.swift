import SwiftUI

public struct LogoMark: View {
    private let size: CGFloat, animated: Bool
    @State private var progress: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat) { self.init(size: size, animated: false) }

    public init(size: CGFloat, animated: Bool) {
        self.size = size
        self.animated = animated
        _progress = State(initialValue: animated ? 0 : 1)
    }

    public var body: some View {
        LogoDrawing(size: size, progress: reduceMotion ? 1 : progress)
            .opacity(reduceMotion && progress == 0 ? 0 : 1)
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel("Marginalia")
            .accessibilityAddTraits(.isImage)
            .onAppear {
                guard animated else { return }
                withAnimation(Motion.respecting(reduceMotion, Motion.trail.speed(0.42).delay(0.15))) { progress = 1 }
            }
    }
}

public struct LogoLockup: View {
    private let height: CGFloat, animated: Bool

    public init(height: CGFloat = 44, animated: Bool = false) {
        self.height = height
        self.animated = animated
    }

    public var body: some View {
        HStack(spacing: height * 0.26) {
            LogoMark(size: height, animated: animated)
            Text(verbatim: "Marginalia")
                .font(.system(size: height * 0.58, weight: .semibold))
                .tracking(height * -0.015)
                .foregroundStyle(Theme.text)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Marginalia")
    }
}

extension Theme {
    fileprivate static let logoMargin = Color(light: 0xC4231F, dark: 0xB4251F)
    fileprivate static let logoHand = Color(light: 0xFFFFFF, dark: 0xF4F4F5)
    fileprivate static let logoWords = Color(light: 0xC4C3BD, dark: 0x5C5C64)
    fileprivate static let logoSheets = [Color(light: 0xF3E6E2, dark: 0x3F3F45), Color(light: 0xE0C2BC, dark: 0x303036), Color(light: 0xC2918A, dark: 0x232327)]
}

private struct LogoDrawing: View, Animatable {
    let size: CGFloat
    nonisolated var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let logo = size < 24 ? LogoGeometry.small : .regular
        Canvas { context, canvas in
            let scale = canvas.width / LogoGeometry.canvas, whole = CGRect(origin: .zero, size: canvas)
            let shape = RoundedRectangle(cornerRadius: canvas.width * 0.225, style: .continuous).path(in: whole)
            func units(_ path: CGPath) -> Path { Path(path).applying(CGAffineTransform(scaleX: scale, y: scale)) }
            func band(_ from: CGFloat, _ to: CGFloat) -> Path { Path(CGRect(x: from * scale, y: 0, width: (to - from) * scale, height: canvas.height)) }

            context.drawLayer { page in
                page.clip(to: shape)
                // Overlap layers under the page edge to prevent antialiasing bleed at corners.
                let under = logo.pageEdge - 40
                page.fill(band(under, LogoGeometry.canvas), with: .color(Theme.logoMargin))
                for i in logo.sheetSteps.indices.reversed() {
                    page.fill(band(under, logo.pageEdge + logo.sheetSteps[0...i].reduce(0, +)), with: .color(Theme.logoSheets[i]))
                }
                page.fill(band(0, logo.pageEdge), with: .color(Theme.raised))
                page.fill(units(logo.text), with: .color(Theme.logoWords))

                let pens = logo.pens, written = min(1, max(0, progress))
                var line = Path()
                line.addPath(units(LogoGeometry.outline(pens[0], amount: written / 0.72)))
                line.addPath(units(LogoGeometry.outline(pens[1], amount: (written - 0.72) / 0.28)))
                // Clip hand and ink halves from the same path so there's no seam at the page edge.
                page.drawLayer { hand in
                    hand.clip(to: band(under, LogoGeometry.canvas))
                    hand.fill(line, with: .color(Theme.logoHand))
                }
                page.drawLayer { ink in
                    ink.clip(to: band(0, logo.pageEdge))
                    ink.fill(line, with: .color(Theme.text))
                }
            }
            context.stroke(shape.strokedInside(canvas.width), with: .color(Theme.line), lineWidth: 1)
        }
    }
}

extension Path {
    /// Insets the path by 0.5pt so a 1pt stroke stays inside the bounds.
    fileprivate func strokedInside(_ width: CGFloat) -> Path {
        let scale = (width - 1) / width
        return applying(CGAffineTransform(translationX: 0.5, y: 0.5).scaledBy(x: scale, y: scale))
    }
}
