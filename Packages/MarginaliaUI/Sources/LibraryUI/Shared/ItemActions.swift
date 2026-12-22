import AppState
import MarginaliaCore
import SwiftUI

@MainActor struct ItemActions {
    let model: AppModel

    func openSource(_ id: ItemID) { withItem(id) { if let url = $0.item.url { open(url) } } }
    func copyCitation(_ id: ItemID) {
        withItem(id) { Pasteboard.copy(Citation.bibTeX($0.item, title: $0.title)); model.show("BibTeX copied", tone: .success) }
    }
    func copyLink(_ id: ItemID) {
        withItem(id) { if let url = $0.item.url { Pasteboard.copy(url.absoluteString); model.show("Link copied", tone: .success) } }
    }
    func retry(_ id: ItemID) { model.perform { try await $0.retry(id) } }
    func redo(_ id: ItemID, from stage: Stage) { model.perform { try await $0.redo(id, from: stage) } }
    func askToDelete(_ id: ItemID, title: String) { model.deletion = Deletion(id: id, title: title) }

    func add(files: [URL], text: String?) {
        Task {
            if !files.isEmpty {
                let opened = files.filter { $0.startAccessingSecurityScopedResource() }
                defer { opened.forEach { $0.stopAccessingSecurityScopedResource() } }
                await model.add(.files(files))
            } else if let text, let link = SourceLink.first(in: text) {
                await model.add(.link(link.url.absoluteString))
            } else {
                model.show("There’s no link there to add")
            }
        }
    }

    private func withItem(_ id: ItemID, _ body: @escaping @MainActor (ItemDetail) -> Void) {
        if let open = model.detail, open.id == id { body(open); return }
        Task { if let detail = try? await model.backend.detail(id) { body(detail) } }
    }

    private func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }
}

@MainActor enum Pasteboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

struct ItemMenu: View {
    let id: ItemID, title: String, category: ItemCategory, isReadOnly: Bool
    @Environment(AppModel.self) private var model

    init(_ row: ItemRow) { id = row.id; title = row.title; category = row.category; isReadOnly = row.linkedFolderID != nil }
    init(_ detail: ItemDetail) { id = detail.id; title = detail.title; category = detail.item.category; isReadOnly = detail.item.linkedFolderID != nil }

    private var isLink: Bool { [.arxiv, .blogs, .tweets].contains(category) }

    var body: some View {
        let actions = ItemActions(model: model)
        if isLink {
            Button("Open Source Page", systemImage: "arrow.up.right") { actions.openSource(id) }
            Button("Copy Link", systemImage: "link") { actions.copyLink(id) }
            Button("Copy BibTeX", systemImage: "quote.closing") { actions.copyCitation(id) }
            Divider()
            Button("Redo Summary", systemImage: "arrow.clockwise") { actions.redo(id, from: .summary) }
            Button("Redo Use for My Research", systemImage: "arrow.clockwise") { actions.redo(id, from: .relevance) }
            Button("Read the Source Again", systemImage: "arrow.down.doc") { actions.redo(id, from: .metadata) }
            Divider()
        }
        // Linked-folder files are read-only and never deleted from Marginalia.
        if !isReadOnly { Button("Delete", systemImage: "trash", role: .destructive) { actions.askToDelete(id, title: title) } }
    }
}

extension View {
    func linkPointer() -> some View {
        #if os(macOS)
        pointerStyle(.link)
        #else
        self
        #endif
    }
}
