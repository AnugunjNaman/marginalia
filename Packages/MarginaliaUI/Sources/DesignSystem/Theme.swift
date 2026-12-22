import MarginaliaCore
import SwiftUI

public enum Theme {
    public static let app = Color(light: 0xF7F7F5, dark: 0x09090B)
    public static let tray = Color(light: 0xEEEEEA, dark: 0x0F0F12)
    public static let card = Color(light: 0xFFFFFF, dark: 0x141417)
    public static let raised = Color(light: 0xFFFFFF, dark: 0x1C1C20)
    public static let field = Color(light: 0xF1F1EE, dark: 0x101014)

    public static let hover = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.04, darkAlpha: 0.06)
    public static let pressed = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.10)
    public static let line = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.07, darkAlpha: 0.08)
    public static let lineStrong = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.13, darkAlpha: 0.15)

    public static let text = Color(light: 0x141416, dark: 0xF4F4F5)
    public static let secondary = Color(light: 0x5C5C58, dark: 0xA1A5B0)
    /// Minimum 4.5:1 contrast on `app` and `card` in both schemes.
    public static let muted = Color(light: 0x686864, dark: 0x858A97)
    public static let inverse = Color(light: 0xFFFFFF, dark: 0x0F0F12)

    public static let signal = Color(light: 0x2A54F0, dark: 0x5B8CFF)
    public static let success = Color(light: 0x137336, dark: 0x4ADE80)
    public static let warning = Color(light: 0xA64B08, dark: 0xFBBF24)
    public static let danger = Color(light: 0xCB2121, dark: 0xF87171)
}

extension MarginaliaCore.Category {
    public var accent: Color {
        switch self {
        case .arxiv: Color(light: 0xB31B1B, dark: 0xF0716B)
        case .blogs: Color(light: 0x047857, dark: 0x34D399)
        case .tweets: Color(light: 0x0369A1, dark: 0x38BDF8)
        case .ideas: Color(light: 0xA64B08, dark: 0xFBBF24)
        case .research: Color(light: 0x4F46E5, dark: 0x9A94FF)
        }
    }
    public var symbol: String {
        switch self {
        case .arxiv: "doc.text"
        case .blogs: "text.alignleft"
        case .tweets: "quote.bubble"
        case .ideas: "lightbulb"
        case .research: "books.vertical"
        }
    }
}

/// Concentric corner radii: inner = max(4, outer - padding).
public enum Radius {
    public static let sheet: CGFloat = 24
    public static let card: CGFloat = 18
    public static let tile: CGFloat = 14
    public static let row: CGFloat = 12
    public static let control: CGFloat = 9
    public static let chip: CGFloat = 6
    public static func inner(_ outer: CGFloat, padding: CGFloat) -> CGFloat { max(4, outer - padding) }
}

public enum Space {
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 24
    public static let xxl: CGFloat = 36
    public static let measure: CGFloat = 660
}

public enum Page {
    /// Minimum content width that shows a side margin.
    public static let breakpoint: CGFloat = 740
    public static let gutter: CGFloat = 36
    public static func side(_ width: CGFloat) -> CGFloat { width >= 860 ? 48 : width >= breakpoint ? 36 : width >= 480 ? 32 : 20 }

    public struct Columns: Equatable, Sendable { public let x, column, margin: CGFloat }
    public static func columns(in width: CGFloat, hasMargin: Bool) -> Columns {
        let margin = hasMargin ? min(300, max(204, (width * 0.31).rounded())) : 0
        let column = max(0, min(Space.measure, width - margin - (hasMargin ? gutter : 0))).rounded(.down)
        return Columns(x: max(0, (width - column - (hasMargin ? margin + gutter : 0)) / 2).rounded(.down), column: column, margin: margin)
    }
}

public enum Motion {
    public static let follow = Animation.interpolatingSpring(mass: 1, stiffness: 900, damping: 50)
    public static let settle = Animation.interpolatingSpring(mass: 1, stiffness: 280, damping: 22)
    public static let soft = Animation.interpolatingSpring(mass: 1, stiffness: 260, damping: 28)
    public static let lead = Animation.interpolatingSpring(mass: 1, stiffness: 620, damping: 40)
    public static let trail = Animation.interpolatingSpring(mass: 1, stiffness: 190, damping: 24)
    public static let pop = Animation.interpolatingSpring(mass: 1, stiffness: 520, damping: 20)
    public static let fade = Animation.interpolatingSpring(mass: 1, stiffness: 420, damping: 40)

    public static func respecting(_ reduceMotion: Bool, _ animation: Animation) -> Animation {
        reduceMotion ? .easeOut(duration: 0.12) : animation
    }
}

/// Scales with Dynamic Type on iOS; fixed point sizes on macOS.
public enum TypeStyle: Sendable {
    case title
    case lead
    case heading
    case reading
    case rowTitle
    case body
    case caption
    case quote

    var spec: (mac: CGFloat, phone: Font.TextStyle, weight: Font.Weight, design: Font.Design, tracking: CGFloat, leading: CGFloat) {
        switch self {
        case .title: (24, .title, .bold, .default, -0.5, 2)
        case .lead: (18, .title3, .regular, .default, -0.25, 5)
        case .heading: (15, .headline, .semibold, .default, -0.2, 1)
        case .reading: (15, .body, .regular, .default, 0, 5)
        case .rowTitle: (13.5, .subheadline, .semibold, .default, -0.1, 1)
        case .body: (13, .subheadline, .regular, .default, 0, 2)
        case .caption: (11.5, .caption, .regular, .default, 0, 1)
        case .quote: (13, .footnote, .regular, .serif, 0, 3)
        }
    }

    var isBold: Bool { spec.weight == .bold }

    func pointSize(_ typeSize: DynamicTypeSize) -> CGFloat {
        #if os(macOS)
        spec.mac
        #else
        UIFont.preferredFont(forTextStyle: spec.phone.uiKit, compatibleWith: .init(preferredContentSizeCategory: .init(typeSize))).pointSize
        #endif
    }
}

#if os(iOS)
extension Font.TextStyle {
    fileprivate var uiKit: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
}
#endif

extension View {
    public func type(_ style: TypeStyle, weight: Font.Weight? = nil) -> some View {
        let spec = style.spec
        #if os(macOS)
        let font = Font.system(size: spec.mac, weight: weight ?? spec.weight, design: spec.design)
        #else
        let font = Font.system(spec.phone, design: spec.design, weight: weight ?? spec.weight)
        #endif
        return self.font(font).tracking(spec.tracking).lineSpacing(spec.leading)
    }

    public func surface(_ fill: Color = Theme.card, radius: CGFloat = Radius.card, shadow: Bool = false) -> some View {
        modifier(Surface(fill: fill, radius: radius, shadow: shadow))
    }
}

private struct Surface: ViewModifier {
    let fill: Color, radius: CGFloat, shadow: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(Theme.line, lineWidth: 1).allowsHitTesting(false))
            .shadow(color: .black.opacity(shadow && scheme == .light ? 0.07 : 0), radius: 12, y: 6)
    }
}

extension Color {
    public init(light: UInt32, dark: UInt32, lightAlpha: Double = 1, darkAlpha: Double = 1) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        })
        #else
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark, alpha: darkAlpha) : UIColor(hex: light, alpha: lightAlpha) })
        #endif
    }
}

#if os(macOS)
extension NSColor {
    fileprivate convenience init(hex: UInt32, alpha: Double) {
        self.init(srgbRed: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, alpha: alpha)
    }
}
#else
extension UIColor {
    fileprivate convenience init(hex: UInt32, alpha: Double) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255, alpha: alpha)
    }
}
#endif
