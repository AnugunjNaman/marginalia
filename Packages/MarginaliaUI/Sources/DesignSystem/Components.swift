import MarginaliaCore
import SwiftUI

public struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .semibold)
            .foregroundStyle(Theme.inverse)
            .padding(.horizontal, 14).frame(minHeight: Metrics.control)
            .background(Theme.text.opacity(enabled ? 1 : 0.35), in: .rect(cornerRadius: Radius.control, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
    }
}

public struct QuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .medium)
            .foregroundStyle(enabled ? Theme.text : Theme.muted)
            .padding(.horizontal, 12).frame(minHeight: Metrics.control)
            .background(configuration.isPressed ? Theme.pressed : hovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Theme.lineStrong))
            .contentShape(.rect)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

public struct IconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: Metrics.icon, weight: .medium))
            .foregroundStyle(hovering ? Theme.text : Theme.secondary)
            .frame(width: Metrics.control, height: Metrics.control)
            .background(configuration.isPressed ? Theme.pressed : hovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.control, style: .continuous))
            .contentShape(.rect)
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle { public static var primary: PrimaryButtonStyle { .init() } }
extension ButtonStyle where Self == QuietButtonStyle { public static var quiet: QuietButtonStyle { .init() } }
extension ButtonStyle where Self == IconButtonStyle { public static var icon: IconButtonStyle { .init() } }

public enum Metrics {
    #if os(macOS)
    public static let control: CGFloat = 30
    public static let icon: CGFloat = 14
    #else
    public static let control: CGFloat = 44
    public static let icon: CGFloat = 18
    #endif
}

public struct CategoryMark: View {
    let category: MarginaliaCore.Category, size: CGFloat
    public init(_ category: MarginaliaCore.Category, size: CGFloat = 22) { self.category = category; self.size = size }
    public var body: some View {
        Image(systemName: category.symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(category.accent)
            .frame(width: size, height: size)
            .background(category.accent.opacity(0.13), in: .rect(cornerRadius: size * 0.29, style: .continuous))
            .accessibilityHidden(true)
    }
}

public struct Chip: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text)
            .type(.caption, weight: .medium)
            .foregroundStyle(Theme.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Theme.hover, in: .rect(cornerRadius: Radius.chip, style: .continuous))
    }
}

extension View {
    public func shimmer(_ active: Bool = true) -> some View { modifier(Shimmer(active: active)) }
}

private struct Shimmer: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @Environment(\.appearsActive) private var isInFront
    #else
    private let isInFront = true
    #endif
    func body(content: Content) -> some View {
        if active && !reduceMotion && isInFront {
            content.opacity(0.55).overlay {
                // Animate only the mask so the underlying text renders once.
                content.mask {
                    GeometryReader { area in
                        let width = area.size.width, band = max(60, width * 0.6)
                        // 20 fps is enough for a slow sweep and reduces work on 120 Hz displays.
                        TimelineView(.animation(minimumInterval: 1 / 20)) { timeline in
                            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                            LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: band).offset(x: phase * (width + band * 1.6) - band * 1.3)
                        }
                    }
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        } else {
            content
        }
    }
}
