import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct ItemToolbar: ToolbarContent {
    let detail: ItemDetail, modes: [ReaderMode]
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        if modes.count > 1 {
            ToolbarItem(placement: .principal) { ReaderSwitch(modes: modes) }
        }
        #if os(macOS)
        // Keeps trailing actions anchored right when the center switch is absent.
        if modes.count <= 1 { ToolbarSpacer(.flexible, placement: .primaryAction) }
        if detail.item.url != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Open Source Page", systemImage: "arrow.up.right") { actions.openSource(detail.id) }.help("Open Source Page (⌘O)")
                Button("Copy BibTeX", systemImage: "quote.closing") { actions.copyCitation(detail.id) }.help("Copy BibTeX (⇧⌘C)")
            }
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Menu("More", systemImage: "ellipsis") { if model.reader == .pdf { PDFMenu(); Divider() }; ItemMenu(detail) }.menuIndicator(.hidden).help("More Actions")
        }
    }
    private var actions: ItemActions { ItemActions(model: model) }
}

struct ReaderSwitch: View {
    let modes: [ReaderMode]
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 2) {
            ForEach(modes, id: \.self) { mode in
                Button { model.reader = mode } label: {
                    Text(mode.title).type(.body, weight: .medium)
                        .foregroundStyle(model.reader == mode ? Theme.text : Theme.secondary)
                        .padding(.horizontal, 12).frame(height: Self.height).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pillTarget(mode)
                .accessibilityAddTraits(model.reader == mode ? .isSelected : [])
            }
        }
        .stretchPill(model.reader, radius: Self.height / 2, fill: Theme.pressed)
        .padding(.horizontal, 3)
        .fixedSize()
        .accessibilityElement(children: .contain).accessibilityLabel("View")
    }

    private static var height: CGFloat {
        #if os(macOS)
        26
        #else
        34
        #endif
    }
}

struct PDFMenu: View {
    @AppStorage("pdfOriginalColors") private var usesOriginalColors = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button("Find in PDF", systemImage: "magnifyingglass") { PDFSession.current?.isFinding = true }
        Button("Fit Width", systemImage: "arrow.left.and.right") { PDFSession.current?.fitWidth() }
        if scheme == .dark { Toggle("Original Colors", systemImage: "circle.lefthalf.filled", isOn: $usesOriginalColors) }
    }
}

extension ReaderMode {
    var title: String { switch self { case .summary: "Summary"; case .pdf: "PDF"; case .text: "Text" } }
}
