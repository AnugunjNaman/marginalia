import Foundation
import MarginaliaCore
import SwiftSoup

enum PaperPage {
    /// Returns nil if the LaTeXML conversion is missing or incomplete.
    static func read(_ data: Data, kind: SourceKind) throws -> SourceText? {
        guard let html = HTMLTrimmer.latexML(data) else { return nil }
        let document = try SwiftSoup.parse(Data(html), "")
        guard let article = try document.select("article.ltx_document").first() else { return nil }
        var bibliography = MarkdownWriter.bibliography(article)
        var blocks = promotingHeadings(MarkdownWriter.markdown(article, .latexML))
        if let abstract = blocks.prefix(20).firstIndex(of: "## Abstract"), blocks[..<abstract].reduce(0, { $0 + $1.wordCount }) < 300 {
            // Drop frontmatter (title, affiliations, notices) before abstract.
            blocks.removeSubrange(..<abstract)
        }
        if bibliography.isEmpty { bibliography = References.split(from: &blocks) }
        let markdown = droppingUnusedFootnotes(blocks).joined(separator: "\n\n")
        // Reject partial LaTeXML conversions that stop after the abstract.
        guard markdown.wordCount >= 250 else { return nil }
        return SourceText(markdown: markdown, kind: kind, bibliography: bibliography)
    }

    /// Promotes bold section lines to headings for older plain-TeX papers lacking `<h2>` tags.
    static func promotingHeadings(_ blocks: [String]) -> [String] {
        guard !blocks.contains(where: { $0.hasPrefix("## ") && $0 != "## Abstract" }) else { return blocks }
        return blocks.map { block in
            guard block.count < 140, let match = block.wholeMatch(of: /\*\*((?:(?:Appendix|\d+|[A-Z])(?:\.\d+)*[.:)]?\s+\S|Abstract|Acknowledg|References|Introduction|Conclusion|Bibliography).*?)\.?\*\*/) else { return block }
            let level = match.1.prefixMatch(of: /\d+\.\d+/) == nil ? "## " : "### "
            return level + match.1.replacing("**", with: "")
        }
    }

    private static func droppingUnusedFootnotes(_ blocks: [String]) -> [String] {
        blocks.compactMap { block in
            guard block.hasPrefix("[^") else { return block }
            let kept = block.split(separator: "\n").filter { line in
                guard let mark = line.prefixMatch(of: /\[\^\d+\]/) else { return true }
                return blocks.contains { !$0.hasPrefix("[^") && $0.contains(mark.0) }
            }
            return kept.isEmpty ? nil : kept.joined(separator: "\n")
        }
    }
}

enum References {
    static func isHeading(_ text: some StringProtocol) -> Bool {
        guard text.count < 60 else { return false }
        let words = text.lowercased()
        guard ["references", "bibliography", "cited"].contains(where: words.contains) else { return false }
        return words.wholeMatch(of: /(?:#+\s*)?(?:\*\*)?(?:\d+\.?\s+|[a-z]\.\s+)?(?:references|bibliography|references and notes|literature cited|works cited)\s*[.:]?(?:\*\*)?/) != nil
    }

    /// Extracts trailing `[1] ...` bibliography entries and removes them from `blocks`.
    static func split(from blocks: inout [String]) -> [String] {
        guard let last = blocks.lastIndex(where: { $0.prefixMatch(of: /\[\d+\]\s/) != nil }) else { return [] }
        var first = last
        while first > 0, blocks[first - 1].prefixMatch(of: /\[\d+\]\s/) != nil { first -= 1 }
        guard last - first >= 4 else { return [] }
        let entries = blocks[first...last].map { $0.replacing("**", with: "").replacing("\n", with: " ") }
        if first > 0, isHeading(blocks[first - 1]) { first -= 1 }
        blocks.removeSubrange(first...last)
        return entries
    }

    static func section(from blocks: inout [String]) -> [String] {
        guard let heading = blocks.indices.last(where: { $0 * 2 > blocks.count && blocks[$0].hasPrefix("#") && isHeading(blocks[$0]) }) else { return [] }
        let end = blocks[(heading + 1)...].firstIndex { $0.hasPrefix("#") } ?? blocks.count
        let entries = blocks[(heading + 1)..<end].flatMap { block in
            block.isListBlock ? block.split(separator: "\n").filter { $0.first?.isWhitespace == false }.map(String.init) : [block]
        }
        // Require links, numbering, or years so prose under a matching heading isn't stripped.
        guard entries.count >= 3, entries.count(where: { $0.contains("](") || $0.prefixMatch(of: /\[?\d+[\].]/) != nil || $0.contains(/\b(19|20)\d\d\b/) }) * 2 > entries.count else { return [] }
        blocks.removeSubrange(heading..<end)
        return entries.map { $0.replacing(/^(?:- |\d+\.\s)/, with: "") }
    }
}
