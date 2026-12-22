import AppState
import CoreTransferable
import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

struct DropAnywhere: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: Dropped.self) { items, _ in
                ItemActions(model: model).add(files: items.compactMap(\.file), text: items.lazy.compactMap(\.text).first)
                return !items.isEmpty
            } isTargeted: { isTargeted = $0 }
            .overlay { if isTargeted { DropVeil().transition(.opacity) } }
            .animation(Motion.respecting(reduceMotion, Motion.fade), value: isTargeted)
    }
}

private struct DropVeil: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.down").font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.text).padding(.bottom, 4)
            Text("Drop to Add").type(.heading).foregroundStyle(Theme.text)
            Text("Links sort themselves. PDFs and notes go to My Research.").type(.body).foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.app.opacity(0.92))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Theme.lineStrong, style: .init(lineWidth: 1.5, dash: [6, 5])).padding(10))
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private enum Dropped: Transferable {
    case file(URL), text(String)
    var file: URL? { if case .file(let url) = self { url } else { nil } }
    var text: String? { if case .text(let text) = self { text } else { nil } }

    static var transferRepresentation: some TransferRepresentation {
        // Imported file URLs are only valid during the closure, so copy to temp storage.
        FileRepresentation(importedContentType: .pdf) { try keep($0.file) }
        FileRepresentation(importedContentType: UTType(filenameExtension: "md") ?? .plainText) { try keep($0.file) }
        FileRepresentation(importedContentType: UTType(filenameExtension: "tex") ?? .plainText) { try keep($0.file) }
        ProxyRepresentation(importing: { (url: URL) in url.isFileURL ? .file(url) : .text(url.absoluteString) })
        ProxyRepresentation(importing: { (text: String) in .text(text) })
    }
    private static func keep(_ file: URL) throws -> Dropped {
        let folder = URL.temporaryDirectory.appending(path: "Dropped-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: copy)
        return .file(copy)
    }
}
