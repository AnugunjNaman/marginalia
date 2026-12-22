import DesignSystem
import SwiftUI

struct PDFContents: View {
    static let width: CGFloat = 236
    let session: PDFSession, url: URL, isDark: Bool
    @State private var showsPages = false
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    var body: some View {
        let hasOutline = !session.headings.isEmpty
        VStack(spacing: 0) {
            if hasOutline {
                HStack(spacing: 2) { tab("Outline", false); tab("Pages", true) }
                    .stretchPill(showsPages, radius: Radius.control)
                    .padding(.horizontal, 10).padding(.top, topInset).padding(.bottom, 6)
            }
            if showsPages || !hasOutline { PageGrid(session: session, url: url, isDark: isDark, done: done).id(isDark).padding(.top, hasOutline ? 0 : topInset - 8) }
            else { OutlineList(session: session, done: done) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func tab(_ title: String, _ pages: Bool) -> some View {
        Button { showsPages = pages } label: {
            Text(title).type(.body, weight: .medium).foregroundStyle(showsPages == pages ? Theme.text : Theme.secondary)
                .frame(maxWidth: .infinity, minHeight: Metrics.control - 4).contentShape(.rect)
        }
        .buttonStyle(.plain).pillTarget(pages).accessibilityAddTraits(showsPages == pages ? .isSelected : [])
    }

    private var isSheet: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }
    private var topInset: CGFloat { isSheet ? 26 : 10 }
    private func done() { if isSheet { dismiss() } }
}

private struct OutlineList: View {
    let session: PDFSession, done: () -> Void

    var body: some View {
        let current = session.headings.last { $0.page <= session.page }?.id
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(session.headings) { heading in
                        OutlineRow(heading: heading, isCurrent: heading.id == current) { session.go(to: heading); done() }
                    }
                }
                .stretchPill(current)
                .padding(.horizontal, 10).padding(.bottom, 16)
            }
            .onAppear { if let current { scroll.scrollTo(current, anchor: .center) } }
        }
    }
}

private struct OutlineRow: View {
    let heading: PDFSession.Heading, isCurrent: Bool, open: () -> Void
    @State private var isHovering = false
    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(heading.title).type(.body, weight: isCurrent ? .semibold : heading.level == 0 ? .medium : .regular)
                    .foregroundStyle(isCurrent || heading.level == 0 ? Theme.text : Theme.secondary).lineLimit(3).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Text(heading.page, format: .number).type(.caption).monospacedDigit().foregroundStyle(Theme.muted)
            }
            .padding(.leading, 9 + CGFloat(heading.level) * 13).padding(.trailing, 9).padding(.vertical, 5)
            .frame(minHeight: Metrics.control - 2)
            .background(isHovering && !isCurrent ? Theme.hover : .clear, in: .rect(cornerRadius: Radius.control, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { isHovering = $0 }
        .pillTarget(heading.id).id(heading.id)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

private struct PageGrid: View {
    let session: PDFSession, url: URL, isDark: Bool, done: () -> Void
    @State private var images: PageImages?

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 12)], spacing: 14) {
                    ForEach(1...max(session.pageCount, 1), id: \.self) { number in
                        Button { session.go(to: number); done() } label: { PageThumbnail(number: number, isCurrent: number == session.page, images: images) }.buttonStyle(.plain)
                    }
                }
                .padding(14)
            }
            .onAppear { images = PageImages(url: url, isDark: isDark); scroll.scrollTo(session.page, anchor: .center) }
        }
    }
}

private struct PageThumbnail: View {
    let number: Int, isCurrent: Bool, images: PageImages?
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        VStack(spacing: 5) {
            ZStack {
                if let image { Image(decorative: image, scale: scale).resizable().scaledToFit() } else { Theme.hover.aspectRatio(0.77, contentMode: .fit) }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(isCurrent ? Theme.text : Theme.lineStrong, lineWidth: isCurrent ? 2 : 1))
            Text(number, format: .number).type(.caption, weight: isCurrent ? .semibold : .regular).monospacedDigit().foregroundStyle(isCurrent ? Theme.text : Theme.muted)
        }
        .contentShape(.rect)
        .task(id: images == nil) { if image == nil, let images { image = await images.image(number, width: 100 * scale) } }
        .accessibilityElement().accessibilityLabel("Page \(number)").accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}
