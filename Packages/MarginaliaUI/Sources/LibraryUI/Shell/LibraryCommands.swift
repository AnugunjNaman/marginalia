import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

public struct LibraryCommands: Commands {
    let model: AppModel
    public init(model: AppModel) { self.model = model }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add…") { model.showsAdd = true }.keyboardShortcut("n")
            Button("Record an Idea…") { model.recordingTarget = nil; model.showsRecorder = true }.keyboardShortcut("r", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .importExport) { ExportCommand(model: model) }
        #if os(macOS)
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { send(#selector(NSText.cut)) }.keyboardShortcut("x")
            Button("Copy") { copy() }.keyboardShortcut("c")
            Button("Paste") { paste() }.keyboardShortcut("v")
            Button("Select All") { if model.picked != nil, !isEditingText { model.pickAll(true) } else { send(#selector(NSText.selectAll)) } }.keyboardShortcut("a")
        }
        #endif
        CommandGroup(replacing: .textEditing) {
            Button("Search Library…") { model.showsSearch = true }.keyboardShortcut("k")
            Button("Find…") { if let pdf = PDFSession.current { pdf.isFinding = true } else { model.showsSearch = true } }.keyboardShortcut("f")
            Button("Find Next") { PDFSession.current?.step(1) }.keyboardShortcut("g")
            Button("Find Previous") { PDFSession.current?.step(-1) }.keyboardShortcut("g", modifiers: [.command, .shift])
        }
        CommandGroup(before: .sidebar) {
            ForEach(Array(ItemCategory.allCases.enumerated()), id: \.element) { index, category in
                Button(category.title) { model.filter = .category(category) }.keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button("PDF Contents") { PDFSession.current?.showsContents.toggle() }.keyboardShortcut("t", modifiers: [.command, .option])
            Button("Zoom In") { PDFSession.current?.zoomIn() }.keyboardShortcut("+")
            Button("Zoom Out") { PDFSession.current?.zoomOut() }.keyboardShortcut("-")
            Button("Fit Width") { PDFSession.current?.fitWidth() }.keyboardShortcut("0")
            OriginalColorsToggle()
            Divider()
        }
        SidebarCommands()
        CommandMenu("Item") { ItemCommands(model: model) }
    }

    private var actions: ItemActions { ItemActions(model: model) }

    #if os(macOS)
    private func copy() {
        if send(#selector(NSText.copy(_:))) || isEditingText { return }
        if let id = model.selection { actions.copyLink(id) }
    }

    private func paste() {
        if isEditingText { send(#selector(NSText.paste)); return }
        let board = NSPasteboard.general
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        actions.add(files: files, text: board.string(forType: .string))
    }
    #endif
}

private struct ExportCommand: View {
    let model: AppModel
    var body: some View {
        Button(model.picked?.isEmpty == false ? "Export BibTeX…" : "Select Papers for BibTeX") {
            if model.picked?.isEmpty == false { model.exportsBibTeX = true } else { model.startPicking() }
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        .disabled(model.picked == nil && !model.rows.contains(where: \.canBeCited))
    }
}

private struct OriginalColorsToggle: View {
    @AppStorage("pdfOriginalColors") private var usesOriginalColors = false
    var body: some View { Toggle("Original PDF Colors in Dark Mode", isOn: $usesOriginalColors) }
}

/// Wrapped in a View so SwiftUI observes `AppModel` changes and updates enabled state.
private struct ItemCommands: View {
    let model: AppModel
    private var actions: ItemActions { ItemActions(model: model) }

    var body: some View {
        let id = model.selection, isLink = id != nil && model.detail?.item.url != nil
        Button("Open Source Page") { id.map(actions.openSource) }.keyboardShortcut("o").disabled(!isLink)
        Button("Copy Link") { id.map(actions.copyLink) }.disabled(!isLink)
        Button("Copy BibTeX") { id.map(actions.copyCitation) }.keyboardShortcut("c", modifiers: [.command, .shift]).disabled(!isLink)
        Divider()
        Button("Summary") { model.reader = .summary }.keyboardShortcut("1", modifiers: [.command, .option]).disabled(id == nil)
        Button("PDF") { model.reader = .pdf }.keyboardShortcut("2", modifiers: [.command, .option]).disabled(id == nil || model.detail?.item.pdf == nil)
        Button("Source Text") { model.reader = .text }.keyboardShortcut("3", modifiers: [.command, .option]).disabled(!isLink || model.detail?.item.sourceKind == nil)
        Divider()
        Button("Redo Summary") { id.map { actions.redo($0, from: .summary) } }.keyboardShortcut("r").disabled(!isLink)
        Button("Redo Use for My Research") { id.map { actions.redo($0, from: .relevance) } }.disabled(!isLink)
        Divider()
        #if os(macOS)
        Button("Delete…") {
            // Preserve Cmd-Delete text editing behavior when a text field has focus.
            if isEditingText { send(#selector(NSResponder.deleteToBeginningOfLine)) } else { askToDelete() }
        }
        .keyboardShortcut(.delete).disabled(id == nil)
        #else
        Button("Delete…", action: askToDelete).disabled(id == nil)
        #endif
    }

    private func askToDelete() {
        if let detail = model.detail, detail.item.linkedFolderID == nil { actions.askToDelete(detail.id, title: detail.title) }
    }
}

#if os(macOS)
/// Forces the Item menu to revalidate on state changes so keyboard shortcuts don't see stale disabled state.
struct FreshItemMenu: ViewModifier {
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        let detail = model.detail
        content.onChange(of: [model.selection != nil, detail?.item.url != nil, detail?.item.pdf != nil, detail?.item.sourceKind != nil]) {
            guard let menu = NSApp.mainMenu?.item(withTitle: "Item")?.submenu else { return }
            menu.delegate?.menuNeedsUpdate?(menu)
        }
    }
}

@MainActor private var isEditingText: Bool { NSApp.keyWindow?.firstResponder is NSText }
@MainActor @discardableResult private func send(_ action: Selector) -> Bool { NSApp.sendAction(action, to: nil, from: nil) }
#endif
