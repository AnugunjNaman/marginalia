import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct DestinationMark: View {
    let plan: AddPlan
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    static let size: CGFloat = 32
    #else
    static let size: CGFloat = 36
    #endif

    var body: some View {
        let category = plan.category, tint = category?.accent ?? Theme.secondary
        Image(systemName: category?.symbol ?? (plan.isEmpty ? "plus" : "link"))
            .font(.system(size: Self.size * 0.48, weight: .semibold))
            .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace.downUp))
            .foregroundStyle(tint)
            .frame(width: Self.size, height: Self.size)
            .background(category.map { $0.accent.opacity(0.13) } ?? Theme.hover, in: .rect(cornerRadius: Self.size * 0.29, style: .continuous))
            .animation(Motion.respecting(reduceMotion, Motion.pop), value: category)
            .accessibilityHidden(true)
    }
}

struct DestinationLine: View {
    let plan: AddPlan
    let existing: ItemDetail?
    let added: [AddResult]
    let problem: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var key: String {
        problem ?? existing.map(\.id) ?? (added.isEmpty ? plan.entries.count > 1 ? "\(plan.entries.count)" : plan.category?.rawValue ?? "" : added.map(\.id).joined())
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            line.id(key).transition(reduceMotion ? AnyTransition.opacity : .asymmetric(
                insertion: .offset(y: 8).combined(with: .opacity), removal: .offset(y: -8).combined(with: .opacity)))
        }
        .type(.body)
        .fixedSize(horizontal: false, vertical: true)
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: key)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder private var line: some View {
        if let problem {
            Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(Theme.danger).labelIconToTitleSpacing(6)
        } else if let existing {
            Text("Already in \(Text(existing.item.category.title).fontWeight(.semibold).foregroundStyle(Theme.text)): \(existing.title)").foregroundStyle(Theme.secondary).lineLimit(2)
        } else if let first = added.first {
            Label { Text(added.count > 1 ? "Added \(added.count). Add another?" : "Added to \(first.category.title). Add another?") } icon: { Image(systemName: "checkmark").foregroundStyle(Theme.success) }
                .foregroundStyle(Theme.secondary).labelIconToTitleSpacing(6)
        } else if plan.entries.count > 1 {
            Text("\(plan.entries.count) Links").foregroundStyle(Theme.secondary)
        } else if let entry = plan.entries.first {
            Text("\(Text(entry.category.title).fontWeight(.semibold).foregroundStyle(Theme.text))  \(entry.detail)").foregroundStyle(Theme.secondary).lineLimit(2)
        } else if !typeSize.isAccessibilitySize {
            Text("Links sort themselves by type").foregroundStyle(Theme.muted)
        }
    }
}

struct AddList: View {
    let entries: [AddPlan.Entry]
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        ScrollView {
            VStack(spacing: Space.xs) {
                ForEach(entries) { entry in
                    HStack(spacing: Space.s) {
                        CategoryMark(entry.category, size: 20)
                        Text(entry.detail).type(.body).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: Space.s)
                        if !typeSize.isAccessibilitySize { Text(entry.category.title).type(.caption).foregroundStyle(Theme.muted) }
                    }
                    .frame(minHeight: 26)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(entry.detail), goes to \(entry.category.title)")
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: typeSize.isAccessibilitySize ? 260 : 150)
        .fixedSize(horizontal: false, vertical: entries.count <= 5)
        .padding(.leading, DestinationMark.size + Space.m)
    }
}

struct ClipboardOffer: View {
    let offer: Clipboard.Offer
    let paste: ([DropItem]) -> Void
    // PasteButton uses white text and grays out light tints, so dark mode needs a darker shade.
    private static let pasteTint = Color(light: 0x141416, dark: 0x45454D)

    var body: some View {
        HStack(spacing: Space.m) {
            switch offer {
            case .link(let link):
                CategoryMark(link.category, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.placeholderTitle).type(.rowTitle).foregroundStyle(Theme.text).lineLimit(1)
                    Text("From your clipboard").type(.caption).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                Button("Add") { paste([.text(link.url.absoluteString)]) }.buttonStyle(.quiet).accessibilityLabel("Add the Link from Your Clipboard")
            case .unread:
                Image(systemName: "link").font(.system(size: Metrics.icon, weight: .medium)).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                Text("There’s a link on your clipboard").type(.body).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                PasteButton(payloadType: DropItem.self) { items in Task { @MainActor in paste(items) } }
                    .labelStyle(.titleOnly).buttonBorderShape(.roundedRectangle(radius: Radius.inner(Radius.row, padding: 6))).tint(Self.pasteTint)
            }
        }
        .padding(.leading, Space.m).padding(.trailing, 6).padding(.vertical, 6)
        .background(Theme.hover, in: .rect(cornerRadius: Radius.row + 3, style: .continuous))
    }
}

struct DropHint: View {
    var body: some View {
        VStack(spacing: Space.s) {
            Image(systemName: "arrow.down.doc").font(.system(size: 26, weight: .medium)).foregroundStyle(Theme.signal)
            Text("Drop to Add").type(.heading).foregroundStyle(Theme.text)
            Text("Links sort themselves. Your own papers and notes go to My Research.").type(.body).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.raised)
        .overlay(RoundedRectangle(cornerRadius: Radius.inner(Radius.card, padding: 8), style: .continuous).strokeBorder(Theme.signal, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])).padding(8))
        .allowsHitTesting(false)
    }
}

#if os(macOS)
struct SourceButtonStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .medium)
            .foregroundStyle(hovering ? Theme.text : Theme.secondary)
            .padding(.horizontal, 8).frame(height: Metrics.control)
            .background(configuration.isPressed ? Theme.pressed : hovering ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.control, style: .continuous))
            .contentShape(.rect)
            .onHover { hovering = $0 }
    }
}
#endif

extension View {
    func sourceButton() -> some View {
        #if os(macOS)
        buttonStyle(SourceButtonStyle())
        #else
        buttonStyle(.quiet)
        #endif
    }
    @ViewBuilder func fillsOnPhone() -> some View {
        #if os(macOS)
        self
        #else
        frame(maxWidth: .infinity)
        #endif
    }
}
