import Foundation

/// Normalizes text for quote matching: folds letters/markup while delimiting numbers so numeric values stay distinct.
struct Canonical {
    private(set) var bytes: [UInt8] = []
    /// Token boundaries in `bytes` and source scalar indices.
    private(set) var tokens: [Token] = []
    /// Byte ranges of inline citations that quotes may omit.
    private(set) var citations: [Range<Int>] = []

    struct Token {
        var start: Int, end: Int
        var source: Int
        var isNumber: Bool
    }

    private static let numberStart: UInt8 = 1, numberEnd: UInt8 = 2

    var wordCount: Int { tokens.count }

    init(_ text: String) { self.init(Array(text.unicodeScalars)) }

    init(_ scalars: [Unicode.Scalar]) {
        // Fold mathematical/fullwidth digits to ASCII so styled numbers parse uniformly.
        let s = scalars.map { c -> Unicode.Scalar in
            switch c.value {
            case 0x1D7CE...0x1D7FF: Unicode.Scalar(0x30 + (c.value - 0x1D7CE) % 10)!
            case 0xFF10...0xFF19: Unicode.Scalar(c.value - 0xFF10 + 0x30)!
            default: c
            }
        }
        bytes.reserveCapacity(s.count)
        var i = 0
        var wordOpen = false
        var exponent = false            // just after ^ or inside a superscript
        var cache: [Unicode.Scalar: Fold] = [:]

        func at(_ index: Int) -> Unicode.Scalar? { s.indices.contains(index) ? s[index] : nil }
        func digit(_ index: Int) -> Bool { at(index).map { ("0"..."9").contains($0) } ?? false }
        func name(from start: Int) -> String {
            var end = start
            while let c = at(end), Self.isLetter(c) { end += 1 }
            return String(String.UnicodeScalarView(s[start..<end]))
        }

        func addWord(_ letters: some Collection<UInt8>, at source: Int) {
            guard !letters.isEmpty else { return }
            if !wordOpen { tokens.append(.init(start: bytes.count, end: bytes.count, source: source, isNumber: false)) }
            bytes.append(contentsOf: letters)
            tokens[tokens.count - 1].end = bytes.count
            wordOpen = true
            exponent = false
        }
        func addMark(_ mark: String, at source: Int) {
            wordOpen = false
            tokens.append(.init(start: bytes.count, end: bytes.count + mark.utf8.count, source: source, isNumber: true))
            bytes.append(contentsOf: mark.utf8)
        }
        func addNumber(_ digits: String, at source: Int) {
            wordOpen = false
            let start = bytes.count
            bytes.append(Self.numberStart)
            bytes.append(contentsOf: digits.utf8)
            bytes.append(Self.numberEnd)
            tokens.append(.init(start: start, end: bytes.count, source: source, isNumber: true))
            exponent = false
        }
        // Treat dash before digit as minus unless joining/subtracting (e.g., "3-5", "GPT-4").
        func isMinus(_ index: Int) -> Bool {
            guard let c = at(index), Self.isDash(c), digit(index + 1) || (at(index + 1) == "." && digit(index + 2)) else { return false }
            if exponent { return true }
            guard let before = at(index - 1) else { return true }
            return before.properties.isWhitespace || Self.beforeMinus.contains(before)
        }
        func number(from start: Int) -> Int {
            var j = start
            var out = exponent ? "^" : ""
            if isMinus(j) { out += "-"; j += 1 }
            if at(j) == "." { out += "0" }
            while let c = at(j) {
                if digit(j) { out.unicodeScalars.append(c); j += 1 } else if c == ".", digit(j + 1) { out += "."; j += 1 } else {
                    // Thousands: "1,024" and LaTeX "1{,}024".
                    let skip = c == "," ? 1 : (c == "{" && at(j + 1) == "," && at(j + 2) == "}" ? 3 : 0)
                    guard skip > 0, digit(j + skip), digit(j + skip + 1), digit(j + skip + 2), !digit(j + skip + 3) else { break }
                    j += skip
                }
            }
            if let e = at(j), e == "e" || e == "E" {
                let signed = at(j + 1).map { $0 == "+" || Self.isDash($0) } ?? false
                if digit(j + (signed ? 2 : 1)) {
                    out += "e" + (signed && at(j + 1) != "+" ? "-" : "")
                    j += signed ? 2 : 1
                    while digit(j) { out.unicodeScalars.append(s[j]); j += 1 }
                }
            }
            addNumber(out, at: start)
            return j
        }

        while i < s.count {
            let c = s[i]

            if Self.isLetter(c) {
                addWord(CollectionOfOne(UInt8(c.value | 0x20)), at: i)
                i += 1; continue
            }
            if digit(i) || (c == "." && digit(i + 1) && !digit(i - 1)) || isMinus(i) { i = number(from: i); continue }

            switch c {
            case " ", "\t", "\n", "\r", "\u{A0}":
                wordOpen = false
                exponent = false
                // Skip blockquote `>` prefixes at line starts.
                if c == "\n" {
                    var j = i + 1
                    while at(j) == " " { j += 1 }
                    while at(j) == ">" { j += 1; while at(j) == " " { j += 1 } }
                    i = max(i, j - 1)
                }
            case "^": wordOpen = false; exponent = true
            case "{": break                                  // keeps an open exponent, as in ^{-4}
            case "}", "$": exponent = false
            case "%": addMark("%", at: i)
            case "<":
                if let tag = Self.tag(s, i) {
                    if tag.name == "sup" { exponent = !tag.closing }
                    wordOpen = false
                    i = tag.end; continue
                }
                addMark("<", at: i)
            case ">": addMark(">", at: i)
            case "+":
                var before = i - 1, after = i + 1
                while at(before) == " " { before -= 1 }
                while at(after) == " " { after += 1 }
                if digit(before), digit(after) { addMark("+", at: i) }
                wordOpen = false
            case "&":
                if let entity = Self.entities.first(where: { entity in s[i...].starts(with: entity.name.unicodeScalars) }) {
                    wordOpen = false
                    if !entity.mark.isEmpty { addMark(entity.mark, at: i) }
                    i += entity.name.unicodeScalars.count; continue
                }
            case "]":
                wordOpen = false
                // Skip Markdown link URL.
                if at(i + 1) == "(", let close = s[(i + 1)...].prefix(2000).firstIndex(of: ")") { i = close + 1; continue }
            case "[":
                wordOpen = false
                if at(i + 1) == "^", let close = s[i...].prefix(40).firstIndex(of: "]") { i = close + 1; continue }
            case "\\":
                var word = name(from: i + 1)
                if word.isEmpty { i += at(i + 1).map { Self.escaped.contains($0) } == true ? 1 : 2; continue }
                var end = i + 1 + word.count
                if Self.references.contains(word) {
                    while at(end) == "[", let close = s[end...].prefix(200).firstIndex(of: "]") { end = close + 1 }
                    if at(end) == "{", let close = s[end...].prefix(400).firstIndex(of: "}") { end = close + 1 }
                } else if let mark = Self.relations[word] {
                    addMark(mark, at: i)
                } else if !Self.markup.contains(word) {
                    if word.hasPrefix("var") { word.removeFirst(3) }     // \varepsilon is still epsilon
                    addWord(word.lowercased().utf8, at: i)
                }
                i = end; continue
            case "'", "\u{2019}", "\u{2018}", "\u{AD}", "\u{200B}", "\u{FEFF}", "*", "_", "`":
                break                                        // don't break words on apostrophes, zero-width chars, or emphasis
            default:
                if !c.isASCII {
                    let fold = cache[c] ?? {
                        let made = Fold(c)
                        cache[c] = made
                        return made
                    }()
                    switch fold {
                    case .letters(let letters): addWord(letters, at: i)
                    case .mark(let mark): addMark(mark, at: i)
                    case .digits(let digits): addNumber(digits, at: i)
                    case .superscript:
                        var j = i, out = "^"
                        while let next = at(j), let plain = Self.superscripts[next] { out.append(plain); j += 1 }
                        addNumber(out, at: i)
                        i = j; continue
                    case .nothing: break
                    case .space: wordOpen = false
                    }
                } else { wordOpen = false }
            }
            i += 1
        }
        findCitations(in: s)
    }

    // MARK: - Citations

    /// Scans numeric (`[12]`, `[3, 7–9]`) and author-year (`(Vaswani et al., 2017)`) citations without regex overhead.
    private mutating func findCitations(in s: [Unicode.Scalar]) {
        var open = 0
        for index in s.indices where s[index] == "[" || s[index] == "(" {
            let isSquare = s[index] == "["
            guard let end = s[index...].prefix(300).firstIndex(of: isSquare ? "]" : ")") else { continue }
            while open < tokens.count, tokens[open].source < index { open += 1 }
            var last = open
            while last < tokens.count, tokens[last].source < end { last += 1 }
            guard last > open else { continue }
            let isCitation = isSquare
                ? s[(index + 1)..<end].allSatisfy { ("0"..."9").contains($0) || " ,;".unicodeScalars.contains($0) || Self.isDash($0) }
                    && tokens[open..<last].allSatisfy { $0.end - $0.start <= 5 }
                : (open + 1..<max(last, open + 1)).contains { isYear(tokens[$0]) && isName(tokens[$0 - 1], in: s) }
            if isCitation { citations.append(tokens[open].start..<tokens[last - 1].end) }
        }
    }

    private func isYear(_ token: Token) -> Bool {
        guard token.isNumber, token.end - token.start == 6 else { return false }
        let century = bytes[(token.start + 1)..<(token.start + 3)]
        return century.elementsEqual("19".utf8) || century.elementsEqual("20".utf8)
    }
    private func isName(_ token: Token, in s: [Unicode.Scalar]) -> Bool {
        !token.isNumber && (s[token.source].properties.isUppercase || bytes[token.start..<token.end].elementsEqual("al".utf8))
    }

    // MARK: - Tables

    private static func isLetter(_ c: Unicode.Scalar) -> Bool { (0x61...0x7A).contains(c.value | 0x20) && c.value < 0x80 }

    private enum Fold {
        case letters([UInt8]), digits(String), mark(String), superscript, space, nothing

        init(_ c: Unicode.Scalar) {
            if Canonical.superscripts[c] != nil { self = .superscript; return }
            if let mark = Canonical.marks[c] { self = .mark(mark); return }
            if let name = Canonical.names[c] { self = .letters(Array(name.utf8)); return }
            if c.properties.isWhitespace { self = .space; return }
            if Canonical.isDash(c) { self = .space; return }
            let plain = String(Character(c)).decomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            if plain.allSatisfy({ ("0"..."9").contains($0) }) { self = .digits(String(String.UnicodeScalarView(plain))); return }
            var letters: [UInt8] = []
            for part in plain where part.properties.isAlphabetic {
                if let name = Canonical.names[part] { letters += Array(name.utf8) } else { letters += Array(String(Character(part)).utf8) }
            }
            // Ignore combining marks and format chars inside words; treat other symbols as separators.
            if letters.isEmpty {
                self = c.properties.generalCategory == .nonspacingMark || c.properties.generalCategory == .format ? .nothing : .space
            } else { self = .letters(letters) }
        }
    }

    private static func isDash(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "-", "\u{2010}"..."\u{2013}", "\u{2212}", "\u{FE63}", "\u{FF0D}": true
        default: false
        }
    }
    private static let beforeMinus: Set<Unicode.Scalar> = ["(", "[", "{", "$", "=", "~", "≈", "<", ">", "≤", "≥", ",", ":", "±", "/", "|", "*", "\u{201C}", "\""]
    private static let marks: [Unicode.Scalar: String] = ["≤": "<=", "≥": ">=", "±": "+-", "×": "x", "≪": "<<", "≫": ">>", "≠": "!=", "√": "sqrt", "∞": "infty"]
    private static let relations = ["leq": "<=", "le": "<=", "leqslant": "<=", "geq": ">=", "ge": ">=", "geqslant": ">=", "lt": "<", "gt": ">",
                                    "pm": "+-", "times": "x", "ll": "<<", "gg": ">>", "neq": "!=", "ne": "!=", "sqrt": "sqrt", "infty": "infty"]
    private static let entities: [(name: String, mark: String)] = [("&lt;", "<"), ("&gt;", ">"), ("&amp;", ""), ("&nbsp;", ""), ("&quot;", ""), ("&#39;", "")]
    private static let escaped: Set<Unicode.Scalar> = ["%", "<", ">", "[", "]", "*", "_", "#", "+", "-", "."]
    private static let references: Set = ["cite", "citep", "citet", "citealp", "citeauthor", "citeyear", "ref", "eqref", "cref", "Cref", "autoref", "label", "footnotemark"]
    private static let markup: Set = [
        "text", "textbf", "textit", "textrm", "textsf", "texttt", "textsc", "emph", "underline", "mathbf", "mathbb", "mathcal", "mathrm", "mathit",
        "mathsf", "mathtt", "mathfrak", "mathscr", "boldsymbol", "bm", "bf", "rm", "it", "operatorname", "mbox", "hbox", "left", "right", "big", "Big",
        "bigl", "bigr", "Bigl", "Bigr", "displaystyle", "textstyle", "frac", "tfrac", "dfrac", "quad", "qquad", "cdot", "cdots", "ldots", "dots", "in",
        "to", "rightarrow", "leftarrow", "Rightarrow", "approx", "sim", "simeq", "propto", "mid", "vert", "Vert", "hat", "bar", "tilde", "vec",
        "overline", "widehat", "widetilde", "limits", "nolimits", "begin", "end", "langle", "rangle", "lbrace", "rbrace", "xspace", "subset", "cup", "cap",
    ]
    private static let superscripts: [Unicode.Scalar: Character] = [
        "⁰": "0", "¹": "1", "²": "2", "³": "3", "⁴": "4", "⁵": "5", "⁶": "6", "⁷": "7", "⁸": "8", "⁹": "9", "⁻": "-", "⁺": "+",
    ]
    private static let names: [Unicode.Scalar: String] = {
        let greek = ["alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa", "lambda", "mu", "nu", "xi",
                     "omicron", "pi", "rho", "sigma", "sigma", "tau", "upsilon", "phi", "chi", "psi", "omega"]
        var table: [Unicode.Scalar: String] = ["ϵ": "epsilon", "ϕ": "phi", "ϑ": "theta", "µ": "mu", "ℓ": "ell",
                                               "ı": "i", "ł": "l", "ø": "o", "æ": "ae", "œ": "oe", "ß": "ss"]
        for (index, name) in greek.enumerated() {
            table[Unicode.Scalar(0x3B1 + UInt32(index))!] = name
            if index != 17 { table[Unicode.Scalar(0x391 + UInt32(index))!] = name }
        }
        return table
    }()
    private static let tags: Set = ["a", "b", "i", "u", "em", "strong", "sub", "sup", "span", "br", "p", "div", "code", "cite", "mark", "small", "img", "td", "tr", "th", "li"]

    private static func tag(_ s: [Unicode.Scalar], _ start: Int) -> (name: String, closing: Bool, end: Int)? {
        guard let end = s[start...].prefix(300).firstIndex(of: ">") else { return nil }
        var body = String(String.UnicodeScalarView(s[(start + 1)..<end])).lowercased()
        let closing = body.hasPrefix("/")
        if closing { body.removeFirst() }
        let name = String(body.prefix { $0.isLetter })
        let rest = body.dropFirst(name.count).first
        guard tags.contains(name), rest == nil || rest == " " || rest == "/" else { return nil }
        return (name, closing, end + 1)
    }
}
