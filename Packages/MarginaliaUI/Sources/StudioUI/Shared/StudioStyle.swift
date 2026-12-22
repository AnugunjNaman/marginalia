import DesignSystem
import SwiftUI

extension View {
    func entryType() -> some View {
        #if os(macOS)
        font(.system(size: 19)).tracking(-0.2).lineSpacing(3)
        #else
        font(.system(.title3)).lineSpacing(3)
        #endif
    }

    func fieldSurface(focused: Bool, radius: CGFloat = Radius.control, outlined: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(Theme.field, in: shape)
            .overlay(shape.strokeBorder(focused ? Theme.signal.opacity(0.6) : outlined ? Theme.lineStrong : .clear, lineWidth: focused ? 1.5 : 1).allowsHitTesting(false))
    }

    func swaps(_ reduceMotion: Bool) -> some View {
        transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
    }

    func bareField() -> some View {
        textFieldStyle(.plain).foregroundStyle(Theme.text).tint(Theme.signal)
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1).accessibilityHidden(true) }
}

struct SectionHeading<Trailing: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var trailing: Trailing
    var body: some View {
        let name = Text(title).type(.heading).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) { name.lineLimit(1); Spacer(minLength: 0); trailing }
            VStack(alignment: .leading, spacing: Space.xs) { name; HStack(spacing: Space.s) { trailing } }
        }
    }
}

extension SectionHeading {
    init(_ title: LocalizedStringKey, @ViewBuilder trailing: () -> Trailing) { self.init(title: title, trailing: trailing) }
}
extension SectionHeading where Trailing == EmptyView {
    init(_ title: LocalizedStringKey) { self.init(title: title) { EmptyView() } }
}

struct InlineButtonStyle: ButtonStyle {
    var filled = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .medium).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(enabled ? Theme.text : Theme.muted)
            .padding(.horizontal, 8)
            .frame(minHeight: Metrics.inline)
            .background(configuration.isPressed ? Theme.pressed : hovering != filled ? Theme.hover : filled ? Theme.pressed : .clear, in: .rect(cornerRadius: Radius.chip, style: .continuous))
            .contentShape(.rect.inset(by: Metrics.inlineReach))
            .onHover { hovering = $0 }
    }
}
extension ButtonStyle where Self == InlineButtonStyle {
    static var inline: InlineButtonStyle { .init() }
    static var inlineFilled: InlineButtonStyle { .init(filled: true) }
}

extension Metrics {
    #if os(macOS)
    static let inline: CGFloat = 24
    static let inlineReach: CGFloat = 0
    static let page: CGFloat = 20
    #else
    static let inline: CGFloat = 32
    // Expands the 32 pt visual frame to a 44 pt tap target.
    static let inlineReach: CGFloat = -6
    static let page: CGFloat = 20
    #endif
}

struct Notice<Action: View>: View {
    enum Tone { case plain, problem }
    let symbol: String
    let text: Text
    let tone: Tone
    let action: Action
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ symbol: String, _ text: Text, tone: Tone = .plain, @ViewBuilder action: () -> Action) {
        self.symbol = symbol; self.text = text; self.tone = tone; self.action = action()
    }

    var body: some View {
        AdaptiveRow(spacing: Space.m) {
            Label {
                text.type(.body).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: symbol).foregroundStyle(tone == .problem ? Theme.danger : Theme.secondary).font(.system(size: Metrics.icon, weight: .medium))
            }
            .labelIconToTitleSpacing(10)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            action
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: Metrics.control + 12, alignment: .leading)
        .background(Theme.hover, in: .rect(cornerRadius: Radius.row, style: .continuous))
    }
}

extension Notice where Action == EmptyView {
    init(_ symbol: String, _ text: Text) { self.init(symbol, text) { EmptyView() } }
}

struct WorkButton: View {
    enum Phase: Equatable { case idle, working, done }
    let title: LocalizedStringKey
    var working: LocalizedStringKey
    var done: LocalizedStringKey = "Done"
    var phase: Phase
    var symbol: String?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    private var large: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        Button(action: action) {
            ZStack {
                switch phase {
                case .idle: label(title) { if let symbol { Image(systemName: symbol) } }.swaps(reduceMotion)
                case .working: label(working) { ProgressView().controlSize(.small) }.swaps(reduceMotion)
                case .done: label(done) { Image(systemName: "checkmark").foregroundStyle(Theme.success) }.swaps(reduceMotion)
                }
            }
            .animation(Motion.respecting(reduceMotion, Motion.soft), value: phase)
        }
        .disabled(phase == .working)
    }
    private func label(_ text: LocalizedStringKey, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 6) { icon(); Text(text).lineLimit(large ? 2 : 1) }.fixedSize(horizontal: !large, vertical: true)
    }
}
