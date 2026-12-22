import Foundation
import SwiftSoup

struct MarkdownWriter {
    enum Dialect: Equatable {
        case latexML
        /// `texInText`: page runs MathJax/KaTeX, so inline `$...$` and `\(...\)` are math.
        case web(base: URL, texInText: Bool)
    }

    let dialect: Dialect
    /// Skipped nodes (tracked by identity because mutating SwiftSoup trees is slow).
    private var skipped: Set<ObjectIdentifier> = []
    private(set) var blocks: [String] = []
    private var line = ""
    /// Prefix prepended to the next emitted paragraph (e.g. "**Theorem 1.** ").
    private var runIn = ""
    /// Suppresses links and emphasis (headings, captions, table cells).
    private var plain = false
    private var inBold = false
    /// Flattens block output onto a single line for table cells.
    private var inCell = false
    private var footnotes: [String] = []
    private var footnoteCount = 0

    init(_ dialect: Dialect) { self.dialect = dialect }

    static func markdown(_ element: Element, _ dialect: Dialect, skipping skipped: Set<ObjectIdentifier> = []) -> [String] {
        var writer = MarkdownWriter(dialect)
        writer.skipped = skipped
        writer.walkChildren(element)
        writer.flush()
        writer.placeFootnotes()
        return writer.blocks
    }

    static func inline(_ element: Element, _ dialect: Dialect) -> String {
        var writer = MarkdownWriter(dialect)
        writer.plain = true
        return writer.inlineText(element)
    }

    private mutating func flush() {
        var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        line = ""
        if case .web(_, true) = dialect {
            text = Self.normalizeTeXDelimiters(text)
            // Escape currency `$` when unbalanced dollar signs indicate non-math text.
            if !text.count(where: { $0 == "$" }).isMultiple(of: 2) { text = text.replacing(/\$(?=\d)/, with: "\\$") }
        }
        // Restore math commands LaTeXML emitted as literal text (e.g. "91.9$\pm$.2").
        if text.contains("\\$\\") { text = text.replacing(/\\\$(\\[A-Za-z]+)\\\$/) { "$" + $0.1 + "$" } }
        if !text.isEmpty { add(text) }
    }

    private mutating func add(_ block: String) {
        if !runIn.isEmpty {
            let start = runIn
            runIn = ""
            if block.hasPrefix("$$") || block.hasPrefix("#") || block.hasPrefix("|") || block.hasPrefix("```") {
                blocks.append(start.trimmingCharacters(in: .whitespaces))
                blocks.append(block)
            } else {
                blocks.append(start + block)
            }
        } else if let last = blocks.last, dialect == .latexML, !inCell, Self.continues(last, block) {
            blocks[blocks.count - 1] = last + (block.hasPrefix("[") || ",.;:)".contains(block.first!) ? "" : " ") + block
        } else if blocks.last != block || block.count < 20 {
            blocks.append(block)
        }
    }

    /// LaTeXML splits paragraphs around some footnotes; detect continuations to rejoin them.
    private static func continues(_ last: String, _ block: String) -> Bool {
        if block.hasPrefix("[^"), block.wholeMatch(of: /\[\^\d+\]/) != nil { return !last.hasPrefix("#") && !last.hasPrefix("$$") }
        guard last.hasSuffix("]"), last.contains(/\[\^\d+\]$/), let first = block.first else { return false }
        return first.isLowercase || ",.;:)".contains(first)
    }

    /// Emits deferred footnote definitions at section boundaries.
    private mutating func placeFootnotes() {
        guard !inCell, !footnotes.isEmpty else { return }
        blocks.append(footnotes.joined(separator: "\n"))
        footnotes = []
    }

    private mutating func nested(_ element: Element, itself: Bool = false, _ setUp: (inout MarkdownWriter) -> Void = { _ in }) -> [String] {
        var inner = MarkdownWriter(dialect)
        inner.skipped = skipped
        inner.plain = plain; inner.inBold = inBold; inner.inCell = inCell; inner.footnoteCount = footnoteCount
        setUp(&inner)
        if itself { inner.walk(element) } else { inner.walkChildren(element) }
        inner.flush()
        footnoteCount = inner.footnoteCount
        // Bubble footnote definitions out of cells/captions to the enclosing block.
        footnotes += inner.footnotes
        return inner.blocks
    }

    private mutating func inlineText(_ element: Element) -> String {
        nested(element) { $0.plain = true; $0.inCell = true }.joined(separator: " ").replacing("\n", with: " ")
    }

    private mutating func append(_ text: String) {
        var out = ""
        var spaced = line.isEmpty || line.last?.isWhitespace == true
        for scalar in text.unicodeScalars {
            switch scalar {
            case " ", "\n", "\t", "\r", "\u{A0}", "\u{2002}"..."\u{200A}", "\u{202F}", "\u{3000}", "\u{C}":
                if !spaced { out.append(" "); spaced = true }
            // Strip soft hyphens, zero-width chars, and invisible math operators.
            case "\u{AD}", "\u{200B}"..."\u{200F}", "\u{2060}"..."\u{2064}", "\u{FEFF}": break
            case "$" where escapesDollar: out += "\\$"; spaced = false
            default: out.unicodeScalars.append(scalar); spaced = false
            }
        }
        line += out
    }

    private var escapesDollar: Bool {
        if case .web(_, true) = dialect { return false }
        return true
    }

    static func normalizeTeXDelimiters(_ text: String) -> String {
        guard text.contains("\\(") || text.contains("\\[") else { return text }
        return text.replacing(/\\\((.+?)\\\)/.dotMatchesNewlines()) { "$" + $0.1.trimmingCharacters(in: .whitespaces) + "$" }
            .replacing(/\\\[(.+?)\\\]/.dotMatchesNewlines()) { "$$" + $0.1.trimmingCharacters(in: .whitespacesAndNewlines) + "$$" }
    }

    private mutating func appendMath(_ raw: String, display: Bool) {
        let tex = Self.cleanTeX(raw)
        guard !tex.isEmpty else { return }
        if display, !inCell, !plain {
            flush()
            add("$$" + tex + "$$")
        } else {
            line += "$" + tex + "$"
        }
    }

    static func cleanTeX(_ raw: String) -> String {
        // Guard regex passes with cheap substring checks; papers have thousands of formulas.
        var tex = raw.contains("%") ? raw.replacing(/(^|[^\\])%[ \t]*\r?\n[ \t]*/) { $0.1 } : raw     // LaTeXML line-wrap comments.
        tex = tex.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let size = ["\\displaystyle", "\\textstyle", "\\footnotesize", "\\small", "\\normalsize", "\\scriptsize"].first(where: tex.hasPrefix), tex.dropFirst(size.count).first?.isLetter != true {
            tex = tex.dropFirst(size.count).trimmingCharacters(in: .whitespaces)
        }
        if tex.contains("\\color") { tex = tex.replacing(/\\color(?:\[[a-zA-Z]+\])?\{[^{}]*\}/, with: "") }
        if tex.hasPrefix("{\\displaystyle"), tex.hasSuffix("}") { tex = String(tex.dropFirst(14).dropLast()) }
        return tex.trimmingCharacters(in: .whitespaces)
    }

    private mutating func walkChildren(_ element: Element) {
        for child in element.getChildNodes() { walk(child) }
    }

    private mutating func walkBlock(_ element: Element) {
        flush()
        walkChildren(element)
        flush()
    }

    private mutating func walk(_ node: Node) {
        if let text = node as? TextNode { append(text.getWholeText()); return }
        guard let element = node as? Element, skipped.isEmpty || !skipped.contains(ObjectIdentifier(element)) else { return }
        let tag = element.tagNameNormal()
        let classes = element.classList
        if dialect == .latexML {
            if handleLaTeXML(element, tag, classes) { return }
        } else if handleWebMath(element, tag, classes) || element.isHidden { return }

        if element.isInlineBox { walkChildren(element); return }
        // Notion renders list items as divs.
        if dialect != .latexML, tag == "div", !classes.isDisjoint(with: ["notion-bulleted_list-block", "notion-numbered_list-block", "notion-to_do-block"]) {
            flush()
            runIn = "- "
        }
        switch tag {
        case "h1", "h2", "h3", "h4", "h5", "h6": heading(element, level: Int(tag.suffix(1))!)
        case "p", "div", "section", "article", "main", "header", "footer", "aside", "address", "center", "dl", "fieldset", "details", "summary",
             "figcaption", "tbody", "thead", "tr", "td", "th", "caption", "hgroup", "li", "body":
            walkBlock(element)
        case "br":
            if inCell || plain { append(" ") } else if line.hasSuffix("\n") { flush() } else if !line.isEmpty { line = line.trimmingTrailingSpaces() + "\n" }
        case "hr": flush()
        case "ul", "ol", "menu": list(element, ordered: tag == "ol")
        case "dt":
            flush()
            let term = inlineText(element)
            if !term.isEmpty { runIn = "- **\(term)** " }
        case "dd": walkBlock(element)
        case "blockquote": quote(element)
        case "pre": code(element)
        case "code", "tt", "kbd", "samp": inlineCode(element)
        case "b", "strong": emphasis("**", element)
        case "i", "em", "var": emphasis("*", element)
        case "a": link(element)
        case "table": table(element)
        case "figure": figure(element)
        case "sup", "sub": script(element, up: tag == "sup")
        case "math": appendMath(MathML.tex(element), display: element.attribute("display") == "block")
        case "img":
            // WordPress/Wikipedia render fallback math images with LaTeX in `alt`.
            if classes.containsAny(["latex", "tex", "mwe-math-fallback-image-inline", "mwe-math-fallback-image-display"]) {
                appendMath(element.attribute("alt"), display: classes.contains("mwe-math-fallback-image-display"))
            } else if classes.contains("emoji") || classes.contains("wp-smiley") { append(element.attribute("alt")) }
        case "button", "input", "select", "textarea", "label", "nav", "script", "style", "noscript", "svg", "head", "option", "progress", "meter", "dialog":
            break
        default: walkChildren(element)
        }
    }

    private mutating func heading(_ element: Element, level: Int) {
        flush()
        let text = inlineText(element)
        guard !text.isEmpty else { return }
        if inCell { line += text; flush(); return }
        if level < 5 { placeFootnotes() }
        add(String(repeating: "#", count: max(level, 2)) + " " + (dialect == .latexML ? text.replacing(/[.:]$/, with: "") : text))
    }

    private mutating func list(_ element: Element, ordered: Bool) {
        flush()
        var number = Int(element.attribute("start")) ?? 1
        var items: [String] = []
        for case let child as Element in element.getChildNodes() where !(dialect != .latexML && child.isHidden) {
            if child.tagNameNormal() != "li" {
                items += nested(child, itself: true).map { $0.indented(by: "  ") }
                continue
            }
            var marker = ordered ? "\(number). " : "- "
            var own = ""
            if dialect == .latexML, let tag = child.childElements.first(where: { $0.classList.contains("ltx_tag_item") }) {
                let text = inlineText(tag)
                if text.wholeMatch(of: /\d+\./) != nil { marker = text + " " } else if text.contains(where: { $0.isLetter || $0.isNumber }) {
                    marker = "- "; own = text + " "
                } else { marker = "- " }
            }
            number += 1
            let parts = nested(child)
            guard !parts.isEmpty else { continue }
            if inCell { items.append(own + parts.joined(separator: " ")); continue }
            var text = own + parts[0]
            for (previous, part) in zip(parts, parts.dropFirst()) {
                let tight = part.isListBlock && !previous.isListBlock
                text += (tight ? "\n" : "\n\n") + part
            }
            items.append(marker + text.indented(by: String(repeating: " ", count: marker.count), skippingFirst: true))
        }
        guard !items.isEmpty else { return }
        add(items.joined(separator: inCell ? "; " : "\n"))
    }

    private mutating func quote(_ element: Element) {
        flush()
        let parts = nested(element)
        guard !parts.isEmpty else { return }
        add(inCell ? parts.joined(separator: " ") : parts.joined(separator: "\n\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n"))
    }

    private mutating func code(_ element: Element) {
        flush()
        var text = ""
        Self.codeText(element, into: &text)
        text = text.replacing("\r\n", with: "\n").replacing("\u{A0}", with: " ").trimmingBlankLines()
        // Skip gutter-only blocks containing just line numbers.
        guard !text.isEmpty, text.contains(where: { !$0.isNumber && !$0.isWhitespace }) else { return }
        if inCell { append(text); return }
        let marks = ([element] + element.childElements + [element.parent()].compactMap { $0 })
        var language = marks.lazy.map { $0.attribute("data-lang") + $0.attribute("data-language") }.first { !$0.isEmpty } ?? ""
        if language.isEmpty {
            language = marks.lazy.compactMap { $0.attribute("class").firstMatch(of: /\b(?:language|lang|highlight-source|brush:)[-\s]?([a-zA-Z+#]+)/)?.1 }.first.map(String.init) ?? ""
        }
        if ["plaintext", "text", "none", "plain", "undefined"].contains(language.lowercased()) { language = "" }
        let fence = text.contains("```") ? "````" : "```"
        add(fence + language.lowercased() + "\n" + text + "\n" + fence)
    }

    private static func codeText(_ element: Element, into text: inout String) {
        for child in element.getChildNodes() {
            if let node = child as? TextNode { text += node.getWholeText(); continue }
            guard let child = child as? Element else { continue }
            let tag = child.tagNameNormal()
            if tag == "br" { text += "\n"; continue }
            if ["button", "svg", "style", "script"].contains(tag) { continue }
            let classes = child.classList
            if classes.containsAny(["lineno", "linenos", "line-number", "line-numbers", "line-numbers-rows", "gutter", "lnt", "ln", "copy", "copy-button", "ltx_tag_listingline"]) { continue }
            let isRow = ["div", "li", "tr", "p"].contains(tag) || classes.containsAny(["line", "code-line", "view-line", "token-line"])
            if isRow, !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            codeText(child, into: &text)
        }
    }

    private mutating func figure(_ element: Element) {
        flush()
        if element.hasDescendant(["table", "pre", "p", "blockquote", "ul", "ol"]) { walkBlock(element); return }
        for caption in element.descendants(["figcaption"]) { walkBlock(caption) }
    }

    private mutating func emphasis(_ mark: String, _ element: Element) {
        let bold = mark == "**"
        if plain || inCell || (bold && inBold) || element.hasDescendant(Self.blockTags) { walkChildren(element); return }
        let before = line
        line = ""
        if bold { inBold = true }
        walkChildren(element)
        if bold { inBold = false }
        let inner = line
        line = before
        let core = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        // Avoid wrapping block formulas or punctuation-only runs in emphasis.
        guard !core.isEmpty, !core.hasPrefix("$$"), !core.contains("\n"), core.contains(where: { $0.isLetter || $0.isNumber }) else { append(inner); return }
        if inner.first?.isWhitespace == true { append(" ") }
        if bold, line.hasSuffix("**"), !line.hasSuffix(" **"), line.count > 4 { line.removeLast(2) } else { line += mark }
        line += core + mark
        if inner.last?.isWhitespace == true { append(" ") }
    }

    private mutating func inlineCode(_ element: Element) {
        if element.hasDescendant(["pre"]) { walkChildren(element); return }
        var text = ""
        Self.codeText(element, into: &text)
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return }
        if plain { append(text); return }
        line += text.contains("`") ? "`` \(text) ``" : "`\(text)`"
    }

    private mutating func link(_ element: Element) {
        let href = element.attribute("href")
        let own = element.ownPlainText
        if ["#", "¶", "§", "🔗", "", "↩", "↩︎", "^", "Link to this heading", "link", "⬇"].contains(own), !element.hasDescendant(["img", "code", "span", "p", "h1", "h2", "h3", "h4", "em", "strong", "b", "i", "math"]) { return }
        guard !plain, !inCell || dialect != .latexML, !element.hasDescendant(Self.blockTags), let target = absolute(href) else { walkChildren(element); return }
        let before = line
        line = ""
        walkChildren(element)
        let inner = line
        line = before
        let text = inner.trimmingCharacters(in: .whitespacesAndNewlines).replacing("\n", with: " ")
        guard !text.isEmpty else { return }
        if inner.first?.isWhitespace == true { append(" ") }
        let bare = { (address: String) in
            var rest = address[...]
            for start in ["https://", "http://", "www."] where rest.hasPrefix(start) { rest = rest.dropFirst(start.count) }
            return rest.hasSuffix("/") ? rest.dropLast() : rest
        }
        line += bare(text) == bare(target) ? target : "[\(text)](\(target))"
        if inner.last?.isWhitespace == true { append(" ") }
    }

    /// Returns nil for empty, non-http(s), or same-page fragment links.
    private func absolute(_ href: String) -> String? {
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty, !href.hasPrefix("#") else { return nil }
        let url: URL?
        if case .web(let base, _) = dialect {
            url = URL(string: href, relativeTo: base)?.absoluteURL
            if let url, url.fragment() != nil, url.host() == base.host(), url.path() == base.path() { return nil }
        } else { url = URL(string: href) }
        guard let url, ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url.absoluteString.replacing("(", with: "%28").replacing(")", with: "%29")
    }

    private mutating func script(_ element: Element, up: Bool) {
        let text = inlineText(element)
        guard !text.isEmpty else { return }
        if up, !element.descendants(["a"]).isEmpty {
            line += text.hasPrefix("[") ? text : "[\(text)]"
        } else if text.count <= 12, !["st", "nd", "rd", "th"].contains(text), text.allSatisfy({ $0.isNumber || $0.isLetter || "+-−*,".contains($0) }), line.last?.isWhitespace == false {
            line += (up ? "^" : "_") + (text.count > 1 && !text.allSatisfy(\.isNumber) ? "{\(text)}" : text)
        } else {
            append(text)
        }
    }

    private mutating func table(_ element: Element) {
        if inCell {
            for cell in element.tableRows.joined() { append(" "); walkChildren(cell); append(" ") }
            return
        }
        flush()
        let rows = element.tableRows
        if dialect != .latexML, isLayout(element, rows) { walkBlock(element); return }
        let caption = element.childElements.first { $0.tagNameNormal() == "caption" }.map { inlineText($0) } ?? ""
        if !caption.isEmpty { add(caption) }

        var grid: [[String]] = []
        // Remaining rowspan rows per column.
        var covered: [Int: Int] = [:]
        for row in rows {
            var out: [String] = []
            func skipCovered() {
                while let left = covered[out.count], left > 0 { covered[out.count] = left - 1; out.append("") }
            }
            for cell in row {
                skipCovered()
                let text = nested(cell) { $0.plain = true; $0.inCell = true }.joined(separator: " ")
                    .replacing("\n", with: " ").replacing("|", with: "\\|").trimmingCharacters(in: .whitespaces)
                let span = min(max(Int(cell.attribute("colspan")) ?? 1, 1), 40)
                let down = min(max(Int(cell.attribute("rowspan")) ?? 1, 1), 200)
                for column in 0..<span {
                    if down > 1 { covered[out.count] = down - 1 }
                    out.append(column == 0 ? text : "")
                }
            }
            skipCovered()
            if out.contains(where: { !$0.isEmpty }) { grid.append(out) }
        }
        guard let width = grid.map(\.count).max(), !grid.isEmpty else { return }
        if width == 1 { for row in grid { add(row[0]) }; return }
        // Drop empty spacer columns.
        let used = (0..<width).filter { column in grid.contains { column < $0.count && !$0[column].isEmpty } }
        let lines = grid.map { row in "| " + used.map { $0 < row.count ? row[$0] : "" }.joined(separator: " | ") + " |" }
        add(([lines[0], "|" + String(repeating: " --- |", count: used.count)] + lines.dropFirst()).joined(separator: "\n"))
    }

    /// Detects layout tables (e.g. old page grids, code line-number tables).
    private func isLayout(_ element: Element, _ rows: [[Element]]) -> Bool {
        if rows.count < 2 || rows.allSatisfy({ $0.count < 2 }) { return true }
        if element.hasDescendant(["table", "pre", "h1", "h2", "h3"]) || element.attribute("role") == "presentation" { return true }
        return rows.joined().contains { $0.childElements.filter { $0.tagNameNormal() == "p" }.count > 3 }
    }

    static let blockTags: Set<String> = ["p", "div", "section", "article", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "table", "pre",
                                         "blockquote", "figure", "header", "footer", "aside", "dl", "details"]
}

// MARK: - Web Math

extension MarkdownWriter {
    /// Extracts LaTeX from KaTeX/MathJax/Distill elements and drops visual duplicates.
    private mutating func handleWebMath(_ element: Element, _ tag: String, _ classes: Set<Substring>) -> Bool {
        if tag == "script" {
            let type = element.attribute("type")
            if type.hasPrefix("math/tex") { appendMath(element.data(), display: type.contains("mode=display")) }
            return true
        }
        if tag == "d-math", !element.hasDescendant(["span"]) { appendMath(element.ownPlainText, display: element.hasAttr("block")); return true }
        if tag == "d-cite" { line = line.trimmingTrailingSpaces(); return true }
        if classes.containsAny(["MathJax_Preview", "MathJax", "MathJax_SVG", "MathJax_CHTML", "MathJax_Display", "MathJax_SVG_Display"]), tag != "mjx-container" {
            return true
        }
        guard classes.contains("katex") || classes.contains("katex-display") || tag == "mjx-container" || classes.contains("mwe-math-element") else { return false }
        let display = classes.contains("katex-display") || element.attribute("display") == "true"
            || element.parent()?.classList.contains("katex-display") == true
        if let source = element.descendants(["annotation"]).first(where: { $0.attribute("encoding").contains("tex") }) {
            appendMath((try? source.text()) ?? "", display: display)
        } else if let math = element.descendants(["math"]).first {
            appendMath(MathML.tex(math), display: display || math.attribute("display") == "block")
        } else { return classes.contains("katex") || tag == "mjx-container" }
        return true
    }
}

// MARK: - LaTeXML

extension MarkdownWriter {
    private static let ltxDropped: Set<Substring> = [
        "ltx_authors", "ltx_title_document", "ltx_TOC", "ltx_page_footer", "ltx_page_header", "ltx_page_logo", "ltx_pagination", "ltx_rule",
        "ltx_phantom", "ltx_ERROR", "ltx_note_mark", "ltx_dates", "ltx_date", "ltx_listing_data", "ltx_role_thanks", "ltx_note_frontmatter",
        "ltx_role_footnotemark", "ltx_bibliography", "ltx_tag_item", "ltx_tag_bibitem", "ltx_role_newpage", "ltx_graphics", "ltx_index",
        "ltx_missing_image", "ltx_author_notes", "ltx_bib_cited", "ltx_role_institutetext", "ltx_role_affiliationtext",
    ]
    /// LaTeXML classes that behave as block elements even on `<span>` tags.
    private static let ltxBlocks: Set<Substring> = ["ltx_p", "ltx_para", "ltx_minipage", "ltx_block", "ltx_logical-block", "ltx_foreignobject_content",
                                                    "ltx_float", "ltx_theorem", "ltx_proof", "ltx_caption", "ltx_inline-logical-block"]

    private mutating func handleLaTeXML(_ element: Element, _ tag: String, _ classes: Set<Substring>) -> Bool {
        if classes.isEmpty, tag != "svg" { return false }
        if !classes.isDisjoint(with: Self.ltxDropped) { return true }
        if tag == "math" { return false }

        if classes.contains("ltx_note") {
            // Strip LaTeXML's synthetic "footnote:" prefix and repeated number.
            guard let content = element.descendants(["span"]).first(where: { $0.classList.contains("ltx_note_content") }) else { return true }
            let text = nested(content) { $0.plain = true; $0.inCell = true }.joined(separator: " ")
                .replacing(/^(?:footnote|endnote|margin):?\s*/, with: "").replacing(/^\d+\s+/, with: "")
            guard !text.isEmpty else { return true }
            footnoteCount += 1
            if !inCell { line = line.trimmingTrailingSpaces() }
            line += "[^\(footnoteCount)]"
            footnotes.append("[^\(footnoteCount)]: \(text)")
            return true
        }
        if classes.contains("ltx_bib_links") {
            append(element.descendants(["a"]).map { $0.attribute("href") }.filter { $0.hasPrefix("http") }.joined(separator: " "))
            return true
        }
        if classes.contains("ltx_note_type") || classes.contains("ltx_tag_note") { return true }

        if classes.containsAny(["ltx_equation", "ltx_equationgroup", "ltx_eqn_table"]) { equation(element); return true }
        if classes.contains("ltx_tabular") { table(element); return true }
        if classes.containsAny(["ltx_listing", "ltx_lstlisting"]), !classes.contains("ltx_float") { return listing(element) }
        if classes.contains("ltx_verbatim") {
            if tag == "pre" || tag == "div" { code(element) } else { inlineCode(element) }
            return true
        }
        if classes.contains("ltx_picture") || tag == "svg" {
            // Ignore diagram labels; keep prose inside SVG <foreignObject> boxes.
            for box in element.descendants(["foreignobject"]) where ((try? box.text()) ?? "").count > 80 { walkBlock(box) }
            return true
        }
        if classes.contains("ltx_title") {
            if classes.contains("ltx_title_abstract") { flush(); add("## Abstract"); return true }
            if classes.containsAny(["ltx_title_theorem", "ltx_title_proof", "ltx_title_keywords", "ltx_title_classification", "ltx_title_acknowledgements"]) || ["h6"].contains(tag) {
                flush()
                let text = inlineText(element).trimmingCharacters(in: CharacterSet(charactersIn: " .:"))
                if !text.isEmpty { runIn = "**" + text.prefix(1).uppercased() + text.dropFirst() + (classes.contains("ltx_title_keywords") || classes.contains("ltx_title_classification") ? ":" : ".") + "** " }
                return true
            }
            return false
        }
        if classes.contains("ltx_font_bold"), !plain { emphasis("**", element); return true }
        if classes.contains("ltx_sup") || classes.contains("ltx_sub") { return false }
        if !classes.isDisjoint(with: Self.ltxBlocks) || (tag == "figure" || tag == "figcaption") {
            if inCell { append(" "); walkChildren(element); append(" ") } else { walkBlock(element) }
            return true
        }
        return false
    }

    private mutating func equation(_ element: Element) {
        if inCell || plain { for math in element.descendants(["math"]) { appendMath(MathML.tex(math), display: false); append(" ") }; return }
        flush()
        var rows: [String] = []
        var tags: [String] = []
        for row in element.equationRows {
            let cells = row.childElements.compactMap { cell -> String? in
                let parts = (cell.tagNameNormal() == "math" ? [cell] : cell.descendants(["math"])).map { Self.cleanTeX(MathML.tex($0)) }
                return parts.isEmpty ? nil : parts.joined(separator: " ")
            }
            for tag in row.descendants(["span"]) where tag.classList.containsAny(["ltx_tag_equation", "ltx_tag_equationgroup"]) {
                let text = (try? tag.text()) ?? ""
                if !text.isEmpty, !tags.contains(text) { tags.append(text) }
            }
            if !cells.isEmpty { rows.append(cells.joined(separator: " & ")) } else {
                // Inter-equation text rows (e.g. "where").
                let text = row.descendants(["td"]).filter { !$0.classList.contains("ltx_eqn_eqno") }.map { inlineText($0) }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { rows.append("\\text{\(text)}") }
            }
        }
        guard !rows.isEmpty else { walkChildren(element); return }
        let body = rows.count == 1 ? rows[0].replacing(" & ", with: " ") : "\\begin{aligned} " + rows.joined(separator: " \\\\ ") + " \\end{aligned}"
        add("$$" + body + "$$" + (tags.isEmpty ? "" : " " + tags.joined(separator: ", ")))
    }

    private mutating func listing(_ element: Element) -> Bool {
        let lines = element.descendants(["div", "span"]).filter { $0.classList.contains("ltx_listingline") }
        guard !lines.isEmpty else { return false }
        flush()
        if element.hasDescendant(["math"]) || !element.classList.contains("ltx_lstlisting") {
            // Algorithm listing: preserve one step per line with inline math.
            let steps = lines.map { inlineText($0) }.filter { !$0.isEmpty }
            if !steps.isEmpty { add(steps.joined(separator: inCell ? " " : "  \n")) }
        } else {
            var text = ""
            for line in lines {
                var row = ""
                Self.codeText(line, into: &row)
                text += row.replacing("\n", with: "").trimmingTrailingSpaces() + "\n"
            }
            text = text.replacing("\u{A0}", with: " ").trimmingBlankLines()
            if inCell { append(text) } else if !text.isEmpty { let fence = text.contains("```") ? "````" : "```"; add(fence + "\n" + text + "\n" + fence) }
        }
        return true
    }

    static func bibliography(_ root: Element) -> [String] {
        let items = (try? root.select("li.ltx_bibitem")) ?? Elements()
        return items.compactMap { item in
            let tag = item.childElements.first { $0.classList.contains("ltx_tag_bibitem") }.map { inline($0, .latexML) } ?? ""
            let parts = item.childElements.filter { $0.classList.contains("ltx_bibblock") && !$0.classList.contains("ltx_bib_cited") }
            var joined = parts.isEmpty ? inline(item, .latexML) : ""
            for part in parts.lazy.map({ inline($0, .latexML).trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
                // BibLaTeX omits the period after authors.
                if let last = joined.last, last.isLetter || last.isNumber || last == ")", part.first?.isUppercase == true { joined += "." }
                joined += (joined.isEmpty ? "" : " ") + part
            }
            let text = joined
                .replacing(/(?:External Links|Note):\s*/, with: "").replacing(/\s+([.,])/) { $0.1 }.replacing(/\.\.+(?=\s|$)/, with: ".")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { return nil }
            if tag.isEmpty { return text }
            return tag.hasPrefix("[") ? tag + " " + text : tag + ": " + text
        }
    }
}

// MARK: - Helpers

extension Element {
    var classList: Set<Substring> {
        let value = attribute("class")
        return value.isEmpty ? [] : Set(value.split(whereSeparator: \.isWhitespace))
    }
    func attribute(_ name: String) -> String { (try? attr(name)) ?? "" }
    var childElements: [Element] { getChildNodes().compactMap { $0 as? Element } }
    var isHidden: Bool {
        // React streaming SSR puts deferred content in hidden "S:*" templates.
        (hasAttr("hidden") && !id().hasPrefix("S:")) || attribute("aria-hidden") == "true"
    }
    /// Marked by `PageRenderer` for block tags styled with `display: inline*`.
    var isInlineBox: Bool { hasAttr("data-inline") }
    var ownPlainText: String { ((try? text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    func hasDescendant(_ tags: Set<String>) -> Bool {
        for case let child as Element in getChildNodes() where tags.contains(child.tagNameNormal()) || child.hasDescendant(tags) { return true }
        return false
    }

    /// Document-order descendants; stops at matches except for nested spans (LaTeXML).
    func descendants(_ tags: Set<String>) -> [Element] {
        var found: [Element] = []
        func visit(_ element: Element) {
            for case let child as Element in element.getChildNodes() {
                if tags.contains(child.tagNameNormal()) { found.append(child); if tags != ["span"], tags != ["div", "span"] { continue } }
                visit(child)
            }
        }
        visit(self)
        return found
    }

    /// Direct table rows without descending into nested tables (handles LaTeXML span tables).
    var tableRows: [[Element]] {
        var rows: [[Element]] = []
        func cells(_ row: Element) -> [Element] {
            row.childElements.flatMap { child -> [Element] in
                let classes = child.classList
                if ["td", "th"].contains(child.tagNameNormal()) || classes.containsAny(["ltx_td", "ltx_th"]) { return [child] }
                return []
            }
        }
        func visit(_ element: Element) {
            for child in element.childElements {
                let tag = child.tagNameNormal(), classes = child.classList
                if tag == "tr" || classes.contains("ltx_tr") { rows.append(cells(child)); continue }
                if tag == "table" || classes.contains("ltx_tabular") || tag == "td" { continue }
                visit(child)
            }
        }
        visit(self)
        return rows
    }

    var equationRows: [Element] {
        var rows: [Element] = []
        func visit(_ element: Element) {
            for child in element.childElements {
                if child.classList.contains("ltx_eqn_row") || child.tagNameNormal() == "tr" { rows.append(child) } else { visit(child) }
            }
        }
        visit(self)
        return rows.isEmpty ? [self] : rows
    }
}

extension Set<Substring> {
    func containsAny(_ names: Set<Substring>) -> Bool { !isDisjoint(with: names) }
}

extension String {
    var isListBlock: Bool {
        hasPrefix("- ") || first?.isNumber == true && drop(while: \.isNumber).hasPrefix(". ")
    }

    func indented(by indent: String, skippingFirst: Bool = false) -> String {
        split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { $0.offset == 0 && skippingFirst || $0.element.isEmpty ? String($0.element) : indent + $0.element }.joined(separator: "\n")
    }
    func trimmingTrailingSpaces() -> String {
        var copy = self
        while let last = copy.last, last == " " || last == "\t" { copy.removeLast() }
        return copy
    }
    /// Trims leading/trailing blank lines while preserving indentation.
    func trimmingBlankLines() -> String {
        var lines = split(separator: "\n", omittingEmptySubsequences: false)
        while let first = lines.first, first.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
    var wordCount: Int { split(whereSeparator: \.isWhitespace).count }
}
