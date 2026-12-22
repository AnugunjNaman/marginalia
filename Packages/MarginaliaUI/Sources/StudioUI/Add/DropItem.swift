import CoreTransferable
import Foundation
import MarginaliaCore
import UniformTypeIdentifiers

enum DropItem: Transferable {
    case file(URL), text(String)

    static var transferRepresentation: some TransferRepresentation {
        // FileRepresentation URLs are only valid during the closure, so copy them to a temp directory.
        FileRepresentation(importedContentType: .pdf) { try keep($0.file) }
        FileRepresentation(importedContentType: .research(.markdown)) { try keep($0.file) }
        ProxyRepresentation(importing: { (url: URL) in url.isFileURL ? .file(url) : .text(url.absoluteString) })
        ProxyRepresentation(importing: { (text: String) in .text(text) })
    }

    private static func keep(_ file: URL) throws -> DropItem {
        let folder = URL.temporaryDirectory.appending(path: "Dropped-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: copy)
        return .file(copy)
    }
}

extension UTType {
    enum Research: String, CaseIterable { case markdown = "md", latex = "tex", bibliography = "bib" }
    static func research(_ kind: Research) -> UTType { UTType(filenameExtension: kind.rawValue) ?? .plainText }
    static let researchFiles: [UTType] = [.pdf, .plainText] + Research.allCases.map(research)
}

func withAccess<T>(to urls: [URL], isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> T) async rethrows -> T {
    let opened = urls.filter { $0.startAccessingSecurityScopedResource() }
    defer { opened.forEach { $0.stopAccessingSecurityScopedResource() } }
    return try await work()
}
