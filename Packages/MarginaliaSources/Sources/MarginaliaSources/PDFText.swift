import Foundation
import MarginaliaCore
import PDFKit

enum PDFText {
    struct Reading: Sendable {
        var markdown: String
        var bibliography: [String]
        var title: String?
        var authors: [String]
    }

    static func read(_ url: URL) throws -> Reading {
        guard let document = PDFDocument(url: url), document.pageCount > 0 else {
            throw AppFailure(.unreadable, "This PDF is damaged and can’t be opened.")
        }
        guard !document.isLocked else { throw AppFailure(.unreadable, "This PDF is protected with a password.") }

        var pages: [[String]] = []
        var letters = 0
        for index in 0..<min(document.pageCount, 1500) {
            try Task.checkCancellation()
            autoreleasepool {
                let lines = clean(document.page(at: index)?.string ?? "")
                letters += lines.reduce(0) { $0 + $1.unicodeScalars.count(where: \.properties.isAlphabetic) }
                pages.append(lines)
            }
        }
        guard letters >= 40 * min(pages.count, 25), letters >= 100 else {
            throw AppFailure(.unreadable, "This PDF is a scan without any text, so it can’t be read.")
        }
        let facts = autoreleasepool { self.facts(document) }
        let (body, references) = splitReferences(droppingRunningHeads(pages))
        let hyphens = HyphenRules(pages)
        var blocks = paragraphs(body, hyphens: hyphens)
        if let title = facts.title?.lettersOnly, let index = blocks.prefix(4).firstIndex(where: { $0.lettersOnly == title }) { blocks.remove(at: index) }
        return Reading(markdown: blocks.joined(separator: "\n\n"), bibliography: entries(references, hyphens: hyphens),
                       title: facts.title, authors: facts.authors)
    }

    private static let ligatures = ["ff", "fi", "fl", "ffi", "ffl", "st", "st"]

    private static func clean(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = ""
            for scalar in raw.unicodeScalars {
                switch scalar {
                case "!"..."~": line.unicodeScalars.append(scalar)
                case "ﬀ"..."ﬆ": line += ligatures[Int(scalar.value) - 0xFB00]
                case "\u{AD}": line += "-"
                case "\u{FFFC}", "\u{FFFD}", "\0"..."\u{8}", "\u{E000}"..."\u{F8FF}", "\u{200B}"..."\u{200F}": break
                case _ where scalar.properties.isWhitespace: if line.unicodeScalars.last != " " { line += " " }
                default: line.unicodeScalars.append(scalar)
                }
            }
            line = line.trimmingCharacters(in: .whitespaces)
            // Strip vertical arXiv margin stamp.
            if line.isEmpty || line.hasPrefix("arXiv:") && line.wholeMatch(of: /arXiv:\S+\s*(?:\[[\w.\-]+\])?\s*\d{1,2}\s\w{3}\s\d{4}/) != nil { return nil }
            return line
        }
    }

    private static func droppingRunningHeads(_ pages: [[String]]) -> [[String]] {
        let depth = 3
        func key(_ line: String) -> String { String(line.lowercased().map { $0.isNumber ? "#" : $0 }) }
        var seen: [String: Int] = [:]
        for page in pages { for line in Set((page.prefix(depth) + page.suffix(depth)).map(key)) { seen[line, default: 0] += 1 } }
        // Threshold at 1/3 of pages to catch alternating recto/verso headers.
        let often = max(3, pages.count / 3)
        return pages.map { page in
            page.enumerated().filter { index, line in
                let edge = index < depth || index >= page.count - depth
                let nearest = index == 0 || index == page.count - 1
                if nearest, line.count < 20, line.wholeMatch(of: /(?:[Pp]age\s+)?[-–]?\s*(?:\d{1,4}|[ivxl]{1,6})\s*[-–]?(?:\s*(?:of|\/)\s*\d+)?/) != nil { return false }
                return !(edge && line.count < 120 && seen[key(line), default: 0] >= often)
            }.map(\.element)
        }
    }

    /// Resolves line-break hyphens using unsplit word frequencies from the document.
    struct HyphenRules {
        private var hyphenated: Set<String> = []
        private var words: Set<String> = []

        init(_ pages: [[String]]) {
            for line in pages.joined() {
                for part in line.split(whereSeparator: { !$0.isLetter && $0 != "-" }) {
                    let word = part.lowercased()
                    if word.dropFirst().dropLast().contains("-") { hyphenated.insert(word) } else { words.insert(word) }
                }
            }
        }

        func join(_ line: String, _ next: String) -> String {
            guard line.hasSuffix("-"), line.dropLast().last?.isLetter == true, let first = next.first, first.isLetter else { return line + " " + next }
            let head = line.dropLast().reversed().prefix { $0.isLetter || $0 == "-" }.reversed().map(String.init).joined().lowercased()
            let tail = next.prefix { $0.isLetter || $0 == "-" }.lowercased()
            if first.isUppercase || hyphenated.contains(head + "-" + tail) || (head.contains("-") && !words.contains(head + tail)) { return line + next }
            if !words.contains(head + tail), ["self", "well", "low", "high", "state", "long", "short", "cross", "zero", "few"].contains(head) { return line + next }
            return line.dropLast() + next
        }
    }

    /// Precompiled once per document to avoid recompiling regexes per line.
    private struct HeadingPatterns {
        let known = /(?i)abstract|introduction|conclusions?|references|bibliography|acknowledge?ments?|appendix(?:\s[A-Z])?|related work|discussion|limitations/
        let numbered = /(\d{1,2}|[A-H])((?:\.\d{1,2}){0,3})\.?\s+(\p{Lu}[^∑∫{}|<>]{2,75})/
    }

    static func paragraphs(_ pages: [[String]], hyphens: HyphenRules) -> [String] {
        let patterns = HeadingPatterns()
        var blocks: [String] = []
        var current = ""
        var lastChapter = 0
        func close() { if !current.isEmpty { blocks.append(current); current = "" } }
        var inTable = false
        for page in pages {
            let lengths = page.map(\.count).sorted()
            // 75th-percentile line width; shorter lines signal paragraph breaks.
            let full = lengths.isEmpty ? 0 : lengths[lengths.count * 3 / 4]
            var previous = 0
            for line in page {
                defer { previous = line.count }
                let atBreak = current.isEmpty || previous * 20 < full * 17 || current.last.map { ".!?:)”\"".contains($0) } == true
                if let heading = heading(line, patterns, after: &lastChapter, atBreak: atBreak) {
                    close()
                    blocks.append(heading)
                    continue
                }
                // Preserve line breaks for numeric table rows.
                let isRow = isTableRow(line)
                if isRow != inTable { close(); inTable = isRow }
                if isRow { current += (current.isEmpty ? "" : "\n") + line; continue }
                if line.first.map({ "•◦▪‣–∙".contains($0) }) == true, line.dropFirst().first == " " {
                    close()
                    current = "- " + line.dropFirst(2)
                } else {
                    current = current.isEmpty ? line : hyphens.join(current, line)
                }
                if line.count * 10 < full * 8, let last = line.last(where: { !$0.isNumber && !"”\")]".contains($0) }), ".!?:".contains(last) { close() }
            }
        }
        close()
        return blocks
    }

    private static func isTableRow(_ line: String) -> Bool {
        let parts = line.split(separator: " ")
        let numbers = parts.count { $0.first?.isNumber == true || $0.dropFirst().first?.isNumber == true }
        return numbers >= 3 && numbers * 5 >= parts.count * 2
    }

    private static func heading(_ line: String, _ patterns: HeadingPatterns, after chapter: inout Int, atBreak: Bool) -> String? {
        guard line.count < 90, let first = line.first, first.isUppercase || first.isNumber, let last = line.last, !",;:.-".contains(last) || line.count < 25 else { return nil }
        let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: " .:—-"))
        if first.isUppercase, bare.count < 20, bare.wholeMatch(of: patterns.known) != nil { return "## " + (bare == bare.uppercased() ? bare.capitalized : bare) }
        guard atBreak, first.isNumber || line.dropFirst().first.map({ ". ".contains($0) }) == true,
              line.wordCount <= 14, let match = line.wholeMatch(of: patterns.numbered) else { return nil }
        let title = match.3
        let letters = title.count { $0.isLetter }
        guard letters * 10 >= title.count * 6, title.split(separator: " ").contains(where: { $0.count > 3 }) else { return nil }
        // Require sequential chapter numbering to avoid matching numbered list items.
        if let number = Int(match.1) {
            guard match.2.isEmpty ? number == chapter + 1 : (number == chapter || number == chapter + 1) else { return nil }
            if match.2.isEmpty { chapter = number }
        } else if match.2.isEmpty, chapter < 3 { return nil }
        return String(repeating: "#", count: min(2 + match.2.count(where: { $0 == "." }), 5)) + " " + line
    }

    private static func splitReferences(_ pages: [[String]]) -> (body: [[String]], references: [String]) {
        var start: (page: Int, line: Int)?
        for (p, page) in pages.enumerated() {
            for (l, line) in page.enumerated() where References.isHeading(line) { start = (p, l) }
        }
        // Ignore early "References" matches (typically table of contents).
        guard let start, pages.count < 4 || start.page * 3 >= pages.count else { return (pages, []) }
        var rest = Array(pages[start.page][(start.line + 1)...])
        for page in pages[(start.page + 1)...] { rest += page }
        var body = Array(pages[..<start.page])
        body.append(Array(pages[start.page][..<start.line]))
        let appendix = rest.indices.first { index in
            index > 3 && rest[index].count < 80 && "AS".contains(rest[index].first ?? " ") && rest[index].wholeMatch(of: /(?:Appendix|APPENDIX|Appendices|Supplement(?:ary|al)\s.*|Supplementary Material|Attention Visualizations)(?:\s?.*)?|A\.?\s+\p{Lu}[\p{L} \-:,]{3,60}/) != nil
        }
        if let appendix { body.append(Array(rest[appendix...])); rest.removeSubrange(appendix...) }
        return (body, rest)
    }

    private static func entries(_ lines: [String], hyphens: HyphenRules) -> [String] {
        guard !lines.isEmpty else { return [] }
        let mark = /\[\d+\]|\[[A-Z][\w+]{1,8}\]/, number = /\d{1,3}\.\s/, yearOrPages = /(?:\d{4}[a-z]?|\d+[–-]\d+)\.$/, marks = /^(?:\[\d+\]\s*){2,}/
        let numbered = lines.count { $0.hasPrefix("[") && $0.prefixMatch(of: mark) != nil } >= 3
        let dotted = !numbered && lines.count { $0.first?.isNumber == true && $0.prefixMatch(of: number) != nil } * 6 >= lines.count
        let full = lines.map(\.count).sorted()[lines.count * 3 / 4]
        var entries: [String] = []
        var closed = true
        for line in lines {
            let starts: Bool = if numbered { line.hasPrefix("[") && line.prefixMatch(of: mark) != nil } else if dotted { line.first?.isNumber == true && line.prefixMatch(of: number) != nil } else {
                // Unmarked author-year entries start with an uppercase line after a closed entry.
                closed && line.first?.isUppercase == true
            }
            if starts || entries.isEmpty { entries.append(line) } else { entries[entries.count - 1] = hyphens.join(entries[entries.count - 1], line) }
            closed = line.hasSuffix(".") && line.count * 20 < full * 19 || line.hasSuffix(".") && line.suffix(16).contains(yearOrPages)
        }
        // Strip stacked citation numbers emitted ahead of entries by some PDFs.
        return entries.map { $0.replacing(marks, with: "") }.filter { $0.count > 15 }
    }

    private static func facts(_ document: PDFDocument) -> (title: String?, authors: [String]) {
        let attributes = document.documentAttributes ?? [:]
        func attribute(_ key: PDFDocumentAttribute) -> String? {
            (attributes[key] as? String)?.collapsed.nonEmpty
        }
        let page = document.page(at: 0)
        let stated = attribute(.titleAttribute).flatMap { title -> String? in
            title.count < 8 || title.contains(/(?i)^(microsoft word|untitled|paper|main|title|document)|arxiv:|\.(docx?|tex|dvi|pdf|indd|qxd)$|^[\w\-]+$/) ? nil : title
        }
        let authors = attribute(.authorAttribute).map { $0.count < 400 && !$0.contains("@") ? PageFacts.names($0) : [] } ?? []
        // Trust PDF metadata title only if it appears on page 1; otherwise use largest text.
        let printed = (page?.string ?? "").lettersOnly
        let title = if let stated, printed.contains(stated.lettersOnly) { stated } else { largestText(page) ?? stated }
        return (title, authors.filter { $0.contains(" ") })
    }

    private static func largestText(_ page: PDFPage?) -> String? {
        guard let text = page?.attributedString else { return nil }
        #if os(macOS)
        typealias Font = NSFont
        #else
        typealias Font = UIFont
        #endif
        var runs: [(size: Double, text: String)] = []
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: min(text.length, 4000))) { value, range, _ in
            guard let font = value as? Font else { return }
            let part = text.attributedSubstring(from: range).string
            let size = (Double(font.pointSize) * 2).rounded() / 2
            if let last = runs.last, last.size == size || part.allSatisfy(\.isWhitespace) { runs[runs.count - 1].text += part } else { runs.append((size, part)) }
        }
        let candidates = runs.filter { run in
            !run.text.contains("arXiv:") && run.text.count(where: \.isLetter) >= 8 && run.text.count < 300
        }
        guard let largest = candidates.map(\.size).max(), let title = candidates.first(where: { $0.size == largest }), runs.map(\.size).min() ?? 0 < largest else { return nil }
        return clean(title.text).joined(separator: " ").nonEmpty
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
