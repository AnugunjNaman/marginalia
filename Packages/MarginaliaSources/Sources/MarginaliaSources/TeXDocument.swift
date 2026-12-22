import Foundation

struct TeXDocument {
    private(set) var title: String?
    private(set) var authors: [String] = []
    private(set) var abstract: String?
    private(set) var markdown = ""
    private(set) var bibliography: [String] = []

    init(main url: URL) {
        var loader = TeXLoader(main: url)
        self.init(source: loader.load(), folder: loader.root)
    }

    init(source: String, folder: URL? = nil) {
        let (preamble, body) = Self.split(source)
        let macros = Self.macros(in: preamble + "\n" + body)
        let expanded = Self.expand(body, macros)
        let everything = Self.expand(preamble, macros) + "\n" + expanded

        title = Self.argument(of: "title", in: everything).map { TeXConverter.inline($0) }?.nonEmpty
        authors = Self.argument(of: "author", in: everything).map(Self.people) ?? []

        var converter = TeXConverter()
        converter.convert(expanded)
        markdown = converter.blocks.joined(separator: "\n\n")
        abstract = converter.abstract ?? Self.argument(of: "abstract", in: everything).map { TeXConverter.inline($0) }?.nonEmpty
        bibliography = converter.bibliography
        if bibliography.isEmpty, let folder { bibliography = Self.references(expanded, cited: converter.cited, folder: folder) }
    }

    private static func split(_ source: String) -> (preamble: String, body: String) {
        guard let start = source.range(of: "\\begin{document}") else { return ("", source) }
        let end = source.range(of: "\\end{document}", range: start.upperBound..<source.endIndex)?.lowerBound ?? source.endIndex
        return (String(source[..<start.lowerBound]), String(source[start.upperBound..<end]))
    }

    static func argument(of command: String, in text: String) -> String? {
        var from = text.startIndex
        while let found = text.range(of: "\\" + command, range: from..<text.endIndex) {
            from = found.upperBound
            var i = found.upperBound
            if i < text.endIndex, text[i].isLetter { continue }
            while i < text.endIndex, text[i].isWhitespace || text[i] == "*" { i = text.index(after: i) }
            if i < text.endIndex, text[i] == "[" { i = text[i...].firstIndex(of: "]").map { text.index(after: $0) } ?? text.endIndex }
            guard i < text.endIndex, text[i] == "{" else { continue }
            var depth = 0
            let start = text.index(after: i)
            while i < text.endIndex {
                if text[i] == "\\" { i = text.index(i, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex; continue }
                if text[i] == "{" { depth += 1 } else if text[i] == "}" { depth -= 1; if depth == 0 { return String(text[start..<i]) } }
                i = text.index(after: i)
            }
        }
        return nil
    }

    private static func people(_ raw: String) -> [String] {
        let text = raw.replacing(/\\(?:thanks|footnote|email|affiliation|inst|orcid|textsuperscript)\s*\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}|\$[^$]*\$/, with: "")
        return text.replacing(/\\(?:and|And|AND|quad|qquad)(?![a-zA-Z])/, with: "\n").components(separatedBy: "\n\n").joined(separator: "\n").components(separatedBy: "\\\\").joined(separator: "\n")
            .split(separator: "\n").flatMap { TeXConverter.inline(String($0)).components(separatedBy: ", ") }
            .map { $0.replacing(/^and\s+/, with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ,*†‡")) }
            // Filter out affiliations/addresses mixed into \author.
            .filter { (4...40).contains($0.count) && $0.contains(" ") && !$0.contains(/\d|@|(?i)universit|institut|department|school|research|laborator|college|inc\b|google|microsoft|meta ai/) }
    }

    /// Collects zero-argument text macros so custom paper names expand.
    private static func macros(in text: String) -> [String: String] {
        var macros: [String: String] = [:]
        for match in text.matches(of: /\\(?:(?:re)?newcommand|providecommand|DeclareRobustCommand)\*?\s*\{?\s*\\([a-zA-Z]+)\s*\}?\s*\{|\\def\s*\\([a-zA-Z]+)\s*\{/) {
            guard let name = match.1 ?? match.2 else { continue }
            var depth = 1, i = match.range.upperBound
            let start = i
            while i < text.endIndex, depth > 0 {
                if text[i] == "\\" { i = text.index(i, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex; continue }
                if text[i] == "{" { depth += 1 } else if text[i] == "}" { depth -= 1 }
                if depth > 0 { i = text.index(after: i) }
            }
            let value = String(text[start..<min(i, text.endIndex)]).replacing(/\\(?:xspace|ensuremath)(?![a-zA-Z])/, with: "")
            if value.count < 200, !value.contains("#"), !value.contains("\\" + name) { macros[String(name)] = value }
        }
        return macros
    }

    private static func expand(_ text: String, _ macros: [String: String]) -> String {
        guard !macros.isEmpty else { return text }
        var text = text
        for _ in 0..<3 {
            var changed = false
            text = text.replacing(/((?:re)?newcommand\*?\s*\{?\s*|\\def\s*)?\\([a-zA-Z]+)(\{\})?/) { match in
                guard match.1 == nil, let value = macros[String(match.2)] else { return String(match.0) }
                changed = true
                return value
            }
            if !changed { break }
        }
        return text
    }

    private static func references(_ body: String, cited: Set<String>, folder: URL) -> [String] {
        let names = body.matches(of: /\\(?:bibliography|addbibresource)\s*(?:\[[^\]]*\])?\{([^}]+)\}/).flatMap { $0.1.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !names.isEmpty else { return [] }
        var entries: [BibTeX] = []
        for name in names {
            guard let file = TeXLoader.inside(folder, name.hasSuffix(".bib") ? name : name + ".bib", from: folder), let text = try? LocalFile.string(file) else { continue }
            entries += BibTeX.entries(in: text)
        }
        let everything = body.contains("\\nocite{*}")
        return entries.filter { everything || cited.contains($0.key) }.map(\.line)
    }
}

// MARK: - TeXLoader

/// Expands `\input`/`\include` graphs, sandboxed to the main file's directory.
struct TeXLoader {
    let root: URL
    private let main: URL
    private var open: Set<String> = []
    private var budget = 20 << 20

    init(main: URL) {
        self.main = main.standardizedFileURL.resolvingSymlinksInPath()
        root = self.main.deletingLastPathComponent()
    }

    mutating func load() -> String { read(main) }

    private mutating func read(_ url: URL) -> String {
        guard open.count < 20, !open.contains(url.path), budget > 0, let raw = try? LocalFile.string(url) else { return "" }
        budget -= raw.utf8.count
        open.insert(url.path)
        defer { open.remove(url.path) }
        // Strip comments before resolving \input.
        let text = Self.strippingComments(raw)
        var out = ""
        var position = text.startIndex
        for match in text.matches(of: /\\(input|include|subfile|subimport|import)(?:\s*\{([^{}]*)\}(?:\s*\{([^{}]*)\})?|\s+([^\s\\{}]+))/) {
            let isImport = match.1.hasSuffix("import")
            if isImport, match.3 == nil { continue }
            let name = (isImport ? (match.2 ?? "") + "/" + (match.3 ?? "") : match.2 ?? match.4 ?? "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            out += text[position..<match.range.lowerBound]
            position = match.range.upperBound
            // `\input{a}{b}`: the second group is ordinary text.
            if !isImport, let extra = match.3 { position = text.index(before: extra.startIndex) }
            // Resolve relative to main folder first, then the current file's folder.
            let file = [name + ".tex", name].lazy.compactMap { [root] candidate in
                Self.inside(root, candidate, from: root) ?? Self.inside(root, candidate, from: url.deletingLastPathComponent())
            }.first
            if let file { out += "\n" + Self.bodyOnly(read(file)) + "\n" }
        }
        return out + text[position...]
    }

    /// Strips preambles from `subfiles`/`standalone` includes.
    private static func bodyOnly(_ text: String) -> String {
        guard let start = text.range(of: "\\begin{document}") else { return text }
        return String(text[start.upperBound..<(text.range(of: "\\end{document}")?.lowerBound ?? text.endIndex)])
    }

    /// Resolves `name` under `root`, rejecting missing files and symlink escapes.
    static func inside(_ root: URL, _ name: String, from folder: URL) -> URL? {
        guard !name.hasPrefix("/"), !name.hasPrefix("~") else { return nil }
        let file = folder.appending(path: name).standardizedFileURL.resolvingSymlinksInPath()
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard file.path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder) && !isFolder.boolValue ? file : nil
    }

    static func strippingComments(_ text: String) -> String {
        var out: [Substring] = []
        var verbatim = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.contains(/\\begin\{(?:verbatim|lstlisting|minted)/) { verbatim = true }
            if verbatim {
                out.append(line)
                if line.contains(/\\end\{(?:verbatim|lstlisting|minted)/) { verbatim = false }
                continue
            }
            var escaped = false
            let cut = line.indices.first { index in
                if escaped { escaped = false; return false }
                if line[index] == "\\" { escaped = true }
                return line[index] == "%"
            }
            guard let cut else { out.append(line); continue }
            // Drop comment-only lines so they don't create blank-line paragraph breaks.
            let rest = line[..<cut]
            if !rest.allSatisfy(\.isWhitespace) { out.append(rest) }
        }
        return out.joined(separator: "\n")
            .replacing(/\\begin\{comment\}.*?\\end\{comment\}/.dotMatchesNewlines(), with: "")
            .replacing(/\\iffalse(?![a-zA-Z]).*?\\fi(?![a-zA-Z])/.dotMatchesNewlines(), with: "")
    }
}

// MARK: - TeXConverter

struct TeXConverter {
    private(set) var blocks: [String] = []
    private(set) var bibliography: [String] = []
    private(set) var cited: Set<String> = []
    private(set) var abstract: String?
    private var line = ""

    private static let mathEnvironments: Set<String> = ["equation", "align", "gather", "multline", "eqnarray", "displaymath", "alignat", "flalign", "math", "dmath", "IEEEeqnarray"]
    private static let aligned: Set<String> = ["align", "eqnarray", "alignat", "flalign", "IEEEeqnarray"]
    private static let headings: [String: Int] = ["part": 2, "chapter": 2, "section": 2, "subsection": 3, "subsubsection": 4]
    /// Non-text commands mapped to the number of brace arguments to skip.
    private static let silent: [String: Int] = [
        "label": 1, "vspace": 1, "hspace": 1, "includegraphics": 1, "bibliographystyle": 1, "bibliography": 1, "addbibresource": 1, "usepackage": 1, "documentclass": 1,
        "pagestyle": 1, "thispagestyle": 1, "setlength": 2, "addtolength": 2, "setcounter": 2, "addtocounter": 2, "newcommand": 2, "renewcommand": 2, "providecommand": 2,
        "newtheorem": 2, "title": 1, "author": 1, "date": 1, "thanks": 1, "affiliation": 1, "email": 1, "input": 1, "include": 1, "color": 1, "graphicspath": 1, "hypersetup": 1,
        "nocite": 1, "vskip": 0, "resizebox": 2, "scalebox": 1, "rotatebox": 1, "textcolor": 1, "colorbox": 1, "definecolor": 3, "cmidrule": 1, "cline": 1, "rule": 2, "markboth": 2,
        "fontsize": 2, "captionsetup": 1, "raisebox": 1, "multirow": 2, "multicolumn": 2, "tikzset": 1, "DeclareMathOperator": 2, "let": 0, "def": 0, "phantom": 1, "hyphenation": 1,
        "keywords": 0, "institute": 1, "parbox": 1, "adjustbox": 1, "footnotetext": 0, "linewidth": 0, "textwidth": 0, "columnwidth": 0, "abstract": 1, "lstset": 1, "todo": 1,
    ]

    static func inline(_ tex: String) -> String {
        var converter = TeXConverter()
        converter.convert(tex.replacing("\\\\", with: " "))
        return converter.blocks.joined(separator: " ").collapsed
    }

    mutating func convert(_ text: String) {
        run(Array(text))
        flush()
    }

    private mutating func flush() {
        let text = line.replacing(/[ \t\n]+/, with: " ").trimmingCharacters(in: .whitespaces).replacing(/\s+([,.;:](?:\s|$))/) { $0.1 }
        line = ""
        if !text.isEmpty { blocks.append(text) }
    }

    private func nested(_ body: ArraySlice<Character>) -> TeXConverter {
        var inner = TeXConverter()
        inner.run(Array(body))
        inner.flush()
        return inner
    }

    private mutating func absorb(_ inner: TeXConverter) { cited.formUnion(inner.cited); bibliography += inner.bibliography }

    private mutating func textOf(_ body: ArraySlice<Character>) -> String {
        let inner = nested(body)
        absorb(inner)
        return inner.blocks.joined(separator: " ")
    }

    private func group(_ s: [Character], _ i: inout Int, _ open: Character = "{", _ close: Character = "}") -> ArraySlice<Character>? {
        var j = i
        while j < s.count, s[j] == " " || s[j] == "\n" { j += 1 }
        guard j < s.count, s[j] == open else { return nil }
        let start = j + 1
        var depth = 0
        while j < s.count {
            if s[j] == "\\" { j += 2; continue }
            if s[j] == open { depth += 1 } else if s[j] == close { depth -= 1; if depth == 0 { i = j + 1; return s[start..<j] } }
            j += 1
        }
        i = s.count
        return s[min(start, s.count)...]
    }

    private func find(_ s: [Character], _ text: String, from: Int) -> Int? {
        let t = Array(text)
        guard s.count >= t.count, from <= s.count - t.count else { return nil }
        return (from...(s.count - t.count)).first { i in s[i] == t[0] && s[i..<(i + t.count)].elementsEqual(t) }
    }

    private func end(of name: String, _ s: [Character], from: Int) -> Int {
        var depth = 1, i = from
        let open = "\\begin{\(name)}", close = "\\end{\(name)}"
        while let next = find(s, close, from: i) {
            var j = i
            while let inner = find(s, open, from: j), inner < next { depth += 1; j = inner + 1 }
            depth -= 1
            if depth == 0 { return next }
            i = next + 1
        }
        return s.count
    }

    private mutating func run(_ s: [Character]) {
        var i = 0
        while i < s.count {
            let c = s[i]
            switch c {
            case "\\": command(s, &i)
            case "$":
                let double = s[safe: i + 1] == "$"
                let from = i + (double ? 2 : 1)
                var j = from
                while j < s.count, s[j] != "$" { j += s[j] == "\\" ? 2 : 1 }
                let tex = Self.math(s[min(from, s.count)..<min(j, s.count)])
                if double { flush(); if !tex.isEmpty { blocks.append("$$\(tex)$$") } } else if !tex.isEmpty { line += "$\(tex)$" }
                i = min(j, s.count) + (double ? 2 : 1)
            case "{", "}", "&": i += 1
            case "~": line += " "; i += 1
            case "\n":
                var j = i
                var breaks = 0
                while j < s.count, s[j].isWhitespace { if s[j] == "\n" { breaks += 1 }; j += 1 }
                if breaks > 1 { flush() } else { line += " " }
                i = j
            case "`" where s[safe: i + 1] == "`": line += "“"; i += 2
            case "'" where s[safe: i + 1] == "'": line += "”"; i += 2
            case "-" where s[safe: i + 1] == "-":
                if s[safe: i + 2] == "-" { line += "—"; i += 3 } else { line += "–"; i += 2 }
            default: line.append(c); i += 1
            }
        }
    }

    static func math(_ body: ArraySlice<Character>) -> String {
        String(body).replacing(/\\label\s*\{[^}]*\}|\\(?:nonumber|notag)(?![a-zA-Z])/, with: "").collapsed
    }

    private mutating func command(_ s: [Character], _ i: inout Int) {
        i += 1
        guard i < s.count else { return }
        if s[i] == "(" || s[i] == "[" {
            let display = s[i] == "["
            let end = find(s, display ? "\\]" : "\\)", from: i + 1) ?? s.count
            let tex = Self.math(s[(i + 1)..<end])
            if display { flush(); blocks.append("$$\(tex)$$") } else { line += "$\(tex)$" }
            i = min(end + 2, s.count)
            return
        }
        if let letter = TeXText.accent(s, &i) { line += letter; return }
        guard s[i].isLetter else {
            if s[i] == "\\" {
                i += 1
                _ = group(s, &i, "[", "]")
                line += " "
            } else {
                line += s[i] == "$" ? "\\$" : "&%#_{}".contains(s[i]) ? String(s[i]) : " "
                i += 1
            }
            return
        }
        var name = ""
        while i < s.count, s[i].isASCII, s[i].isLetter { name.append(s[i]); i += 1 }
        if i < s.count, s[i] == "*" { i += 1 }

        if name == "begin" { environment(s, &i); return }
        if name == "end" { _ = group(s, &i); return }
        if name == "verb" || name == "lstinline" {
            guard i < s.count else { return }
            let mark: Character = s[i] == "{" ? "}" : s[i]
            let end = s[(i + 1)...].firstIndex(of: mark) ?? s.count
            line += "`" + String(s[(i + 1)..<end]) + "`"
            i = min(end + 1, s.count)
            return
        }
        if let level = Self.headings[name] {
            flush()
            _ = group(s, &i, "[", "]")
            if let body = group(s, &i) { let title = textOf(body); if !title.isEmpty { blocks.append(String(repeating: "#", count: level) + " " + title) } }
            return
        }
        switch name {
        case "paragraph", "subparagraph":
            flush()
            if let body = group(s, &i) { line = "**" + textOf(body) + "** " }
        case "textbf", "textit", "emph", "textsl", "bm", "underline":
            guard let body = group(s, &i) else { return }
            let text = textOf(body).trimmingCharacters(in: .whitespaces), mark = name == "textbf" ? "**" : name == "underline" ? "" : "*"
            if !text.isEmpty { line += text.hasPrefix("$") || text.hasPrefix("*") ? text : mark + text + mark }
        case "texttt", "url", "path", "nolinkurl":
            guard let body = group(s, &i) else { return }
            line += name == "texttt" ? "`" + textOf(body) + "`" : String(body)
        case "href":
            let target = group(s, &i).map { String($0) } ?? ""
            let text = group(s, &i).map { textOf($0) } ?? ""
            line += text.isEmpty ? target : "[\(text)](\(target))"
        case "cite", "citep", "citet", "citealp", "citealt", "citeauthor", "citeyear", "parencite", "textcite", "autocite", "Citet", "Citep", "footcite", "supercite":
            while group(s, &i, "[", "]") != nil {}
            guard let body = group(s, &i) else { return }
            let keys = String(body).split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            cited.formUnion(keys)
            line += "[" + keys.joined(separator: ", ") + "]"
        case "ref", "eqref", "cref", "Cref", "autoref", "pageref", "nameref":
            if let body = group(s, &i) { line += name == "eqref" ? "(\(String(body)))" : String(body) }
        case "footnote":
            _ = group(s, &i, "[", "]")
            if let body = group(s, &i) { let text = textOf(body); if !text.isEmpty { line += " (\(text))" } }
        case "caption", "captionof":
            flush()
            if name == "captionof" { _ = group(s, &i) }
            _ = group(s, &i, "[", "]")
            if let body = group(s, &i) { let text = textOf(body); if !text.isEmpty { blocks.append("Caption: " + text) } }
        case "item": flush()        // Fallback for stray \item outside a list.
        case "par", "newpage", "clearpage", "maketitle", "appendix", "bigskip", "medskip", "smallskip", "noindent": if name != "noindent" { flush() }
        case "bibitem": _ = group(s, &i, "[", "]"); _ = group(s, &i)
        case "newline", "linebreak": line += " "
        default:
            if let symbol = TeXText.symbols[name] { line += symbol; if s[safe: i] == " " { i += 1 } else if s[safe: i] == "{", s[safe: i + 1] == "}" { i += 2; }; return }
            if let count = Self.silent[name] {
                while group(s, &i, "[", "]") != nil {}
                for _ in 0..<count { if group(s, &i) == nil { break }; if name.hasSuffix("command") { while group(s, &i, "[", "]") != nil {} } }
                return
            }
            // Unknown command: drop macro name and keep braced content.
            if s[safe: i] == "[" { _ = group(s, &i, "[", "]") }
            if s[safe: i] == " ", line.last?.isWhitespace == true { i += 1 }
        }
    }

    private mutating func environment(_ s: [Character], _ i: inout Int) {
        guard let raw = group(s, &i) else { return }
        let full = String(raw), name = full.hasSuffix("*") ? String(full.dropLast()) : full
        let stop = end(of: full, s, from: i)
        defer { i = min(stop + "\\end{\(full)}".count, s.count) }
        guard i <= stop else { return }

        if Self.mathEnvironments.contains(name) {
            if name == "alignat" || name == "IEEEeqnarray" { _ = group(s, &i) }
            flush()
            let tex = Self.math(s[i..<max(i, stop)])
            if !tex.isEmpty { blocks.append(Self.aligned.contains(name) ? "$$\\begin{aligned} \(tex) \\end{aligned}$$" : "$$\(tex)$$") }
            return
        }
        switch name {
        case "verbatim", "lstlisting", "minted", "Verbatim", "alltt":
            flush()
            _ = group(s, &i, "[", "]")
            var language = ""
            if name == "minted" { language = group(s, &i).map { String($0) } ?? "" }
            blocks.append("```\(language)\n" + String(s[i..<max(i, stop)]).trimmingBlankLines() + "\n```")
        case "itemize", "enumerate", "description", "compactitem", "compactenum", "inparaenum", "itemize*", "enumerate*":
            flush()
            _ = group(s, &i, "[", "]")
            list(Array(s[i..<max(i, stop)]), numbered: name.contains("enum"))
        case "tabular", "tabularx", "tabulary", "longtable", "array", "tabu":
            flush()
            if name == "tabularx" || name == "tabulary" || full.hasSuffix("*") { _ = group(s, &i) }
            _ = group(s, &i, "[", "]")
            _ = group(s, &i)
            table(s[i..<max(i, stop)])
        case "abstract":
            flush()
            let inner = nested(s[i..<max(i, stop)])
            absorb(inner)
            abstract = inner.blocks.joined(separator: " ").nonEmpty
            blocks += ["## Abstract"] + inner.blocks
        case "thebibliography":
            flush()
            _ = group(s, &i)
            references(Array(s[i..<max(i, stop)]))
        case "comment", "tikzpicture", "pgfpicture", "CCSXML", "filecontents", "axis": break
        case "theorem", "lemma", "proposition", "corollary", "definition", "remark", "proof", "assumption", "example", "claim", "conjecture", "fact", "observation", "hypothesis":
            flush()
            let note = group(s, &i, "[", "]").map { textOf($0) }
            let inner = nested(s[i..<max(i, stop)])
            absorb(inner)
            let start = "**" + name.capitalized + (note.map { " (\($0))" } ?? "") + ".**"
            if let first = inner.blocks.first, !first.hasPrefix("$$"), !first.hasPrefix("- ") { blocks.append(start + " " + first); blocks += inner.blocks.dropFirst() } else { blocks.append(start); blocks += inner.blocks }
        default:
            flush()
            while group(s, &i, "[", "]") != nil {}
            if ["minipage", "wrapfigure", "wraptable", "adjustbox", "multicols", "subfigure", "subtable", "spacing", "threeparttable", "tcolorbox", "mdframed"].contains(name) { while s[safe: i] == "{" { _ = group(s, &i) } }
            let inner = nested(s[i..<max(i, stop)])
            absorb(inner)
            if abstract == nil { abstract = inner.abstract }
            blocks += inner.blocks
        }
    }

    /// Finds top-level `mark` offsets, skipping nested environments.
    private func splitItems(_ s: [Character], _ mark: String) -> [Int] {
        var found: [Int] = []
        var depth = 0, i = 0
        let mark = Array(mark)
        while i < s.count {
            guard s[i] == "\\" else { i += 1; continue }
            if s[i...].starts(with: "\\begin{") { depth += 1 } else if s[i...].starts(with: "\\end{") { depth -= 1 } else if depth == 0, s[i...].starts(with: mark), s[safe: i + mark.count]?.isLetter != true { found.append(i) }
            i += 2
        }
        return found
    }

    private mutating func list(_ s: [Character], numbered: Bool) {
        let starts = splitItems(s, "\\item")
        var items: [String] = []
        for (index, start) in starts.enumerated() {
            var i = start + 5
            let stop = index + 1 < starts.count ? starts[index + 1] : s.count
            let label = group(s, &i, "[", "]").map { textOf($0) }
            let inner = nested(s[min(i, stop)..<stop])
            absorb(inner)
            guard !inner.blocks.isEmpty || label != nil else { continue }
            let marker = numbered && label == nil ? "\(items.count + 1). " : "- "
            var text = label.map { $0.contains(where: \.isLetter) ? "**\($0)** " : "" } ?? ""
            for (n, block) in inner.blocks.enumerated() { text += (n == 0 ? "" : block.isListBlock ? "\n" : "\n\n") + block }
            items.append(marker + text.indented(by: String(repeating: " ", count: marker.count), skippingFirst: true))
        }
        if !items.isEmpty { blocks.append(items.joined(separator: "\n")) }
    }

    private mutating func table(_ body: ArraySlice<Character>) {
        let text = String(body).replacing(/\\(?:hline|toprule|midrule|bottomrule|addlinespace|cmidrule|cline|specialrule|endhead|endfirsthead|endfoot|endlastfoot)(?![a-zA-Z])(?:\([lr]+\))?(?:\[[^\]]*\])?(?:\{[^}]*\})*(?:\([lr]+\))?/, with: "")
        var rows: [[String]] = []
        for row in Self.split(Array(text), at: "\\\\") {
            var cells: [String] = []
            for cell in Self.split(row, at: "&") {
                var span = 1
                if let match = String(cell).firstMatch(of: /\\multicolumn\s*\{(\d+)\}/) { span = min(Int(match.1) ?? 1, 30) }
                cells.append(textOf(cell[...]).replacing("|", with: "\\|").replacing("**", with: ""))
                cells += Array(repeating: "", count: span - 1)
            }
            if cells.contains(where: { !$0.isEmpty }) { rows.append(cells) }
        }
        guard let width = rows.map(\.count).max(), width > 1 else { blocks += rows.compactMap(\.first); return }
        let lines = rows.map { "| " + ($0 + Array(repeating: "", count: width - $0.count)).joined(separator: " | ") + " |" }
        blocks.append(([lines[0], "|" + String(repeating: " --- |", count: width)] + lines.dropFirst()).joined(separator: "\n"))
    }

    /// Splits at top-level `separator` outside braces, environments, and math.
    private static func split(_ s: [Character], at separator: String) -> [[Character]] {
        let mark = Array(separator)
        var parts: [[Character]] = [[]]
        var depth = 0, i = 0
        var inMath = false
        while i < s.count {
            if depth == 0, !inMath, s[i...].starts(with: mark) {
                parts.append([])
                i += mark.count
                continue
            }
            if s[i] == "\\", i + 1 < s.count {
                if s[i...].starts(with: "\\begin{") { depth += 1 } else if s[i...].starts(with: "\\end{") { depth -= 1 }
                parts[parts.count - 1] += [s[i], s[i + 1]]
                i += 2
                continue
            }
            if s[i] == "{" { depth += 1 } else if s[i] == "}" { depth -= 1 } else if s[i] == "$" { inMath.toggle() }
            parts[parts.count - 1].append(s[i])
            i += 1
        }
        return parts
    }

    private mutating func references(_ s: [Character]) {
        let starts = splitItems(s, "\\bibitem")
        for (index, start) in starts.enumerated() {
            var i = start + 8
            _ = group(s, &i, "[", "]")
            _ = group(s, &i)
            let stop = index + 1 < starts.count ? starts[index + 1] : s.count
            guard i < stop else { continue }
            let text = textOf(s[i..<stop]).replacing("*", with: "").replacing(/\\newblock\s*/, with: "").collapsed
            if !text.isEmpty { bibliography.append("[\(index + 1)] " + text) }
        }
    }
}
