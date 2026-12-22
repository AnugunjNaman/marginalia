import Foundation
import MarginaliaCore

enum LocalFile {
    static func read(_ url: URL) throws -> SourceText {
        let name = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else { throw AppFailure(.notFound, "“\(name)” isn’t there any more.") }
        switch url.pathExtension.lowercased() {
        case "pdf":
            let pdf = try PDFText.read(url)
            return SourceText(markdown: pdf.markdown, kind: .importedFile, bibliography: pdf.bibliography,
                              metadata: SourceMetadata(title: pdf.title ?? stem(url), authors: pdf.authors))
        case "tex", "ltx", "latex":
            let paper = TeXDocument(main: url)
            return try checked(SourceText(markdown: paper.markdown, kind: .importedFile, bibliography: paper.bibliography,
                                          metadata: SourceMetadata(title: paper.title ?? stem(url), authors: paper.authors, abstract: paper.abstract)), name)
        case "bib":
            let lines = BibTeX.entries(in: try string(url)).map(\.line)
            return try checked(SourceText(markdown: lines.map { "- " + $0 }.joined(separator: "\n"), kind: .importedFile, metadata: SourceMetadata(title: stem(url))), name)
        case "md", "markdown", "mdown", "txt", "text", "":
            let (title, text) = markdown(try string(url))
            return try checked(SourceText(markdown: text, kind: .importedFile, metadata: SourceMetadata(title: title ?? stem(url))), name)
        default:
            throw AppFailure(.unreadable, "“\(name)” is a kind of file that can’t be read. PDF, Markdown, LaTeX, BibTeX and text files work.")
        }
    }

    private static func checked(_ text: SourceText, _ name: String) throws -> SourceText {
        guard text.markdown.contains(where: { !$0.isWhitespace }) else { throw AppFailure(.unreadable, "“\(name)” is empty.") }
        return text
    }

    private static func stem(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    static func string(_ url: URL) throws -> String {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 50 << 20, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw AppFailure(.unreadable, "“\(url.lastPathComponent)” couldn’t be opened.")
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16) { return text }
        if data.prefix(4096).contains(0) { throw AppFailure(.unreadable, "“\(url.lastPathComponent)” isn’t a text file.") }
        let text = String(validating: data, as: UTF8.self) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
        return text.replacing("\r\n", with: "\n").replacing("\r", with: "\n").replacing("\u{FEFF}", with: "")
    }

    /// Strips YAML front matter and extracts title from `title:` or the first `#` heading.
    static func markdown(_ text: String) -> (title: String?, text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var title: String?
        if text.hasPrefix("---\n"), let end = text.firstRange(of: "\n---\n") ?? (text.hasSuffix("\n---") ? text.range(of: "\n---", options: .backwards) : nil) {
            let front = text[..<end.lowerBound]
            title = front.firstMatch(of: /(?m)^title:\s*["']?(.+?)["']?\s*$/).map { String($0.1) }
            text = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if title == nil, let heading = text.prefix(4000).firstMatch(of: /(?m)^#\s+(.+?)\s*#*$/) { title = String(heading.1) }
        return (title?.nonEmpty, text)
    }
}
