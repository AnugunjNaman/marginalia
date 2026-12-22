import Foundation

/// Splits text into prose and LaTeX math (`$...$`, `$$...$$`, `\(...\)`, `\[...\]`), ignoring currency like "$5".
public enum MathSegment: Equatable, Sendable {
    case text(String), inline(String), display(String)

    public static func parse(_ source: String) -> [MathSegment] {
        guard source.contains("$") || source.contains("\\(") || source.contains("\\[") else { return source.isEmpty ? [] : [.text(source)] }
        var segments: [MathSegment] = [], prose = "", rest = source[...]
        func flush() { if !prose.isEmpty { segments.append(.text(prose)); prose = "" } }
        while let c = rest.first {
            if rest.hasPrefix("\\$") { prose.append("$"); rest = rest.dropFirst(2); continue }
            if let (segment, end) = math(at: rest) { flush(); segments.append(segment); rest = rest[end...]; continue }
            prose.append(c); rest = rest.dropFirst()
        }
        flush()
        return segments
    }

    private static func math(at text: Substring) -> (MathSegment, String.Index)? {
        for (open, close, isDisplay) in [("$$", "$$", true), ("\\[", "\\]", true), ("\\(", "\\)", false)] where text.hasPrefix(open) {
            let body = text.dropFirst(2)
            guard let end = body.range(of: close) else { return nil }
            let latex = body[..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return latex.isEmpty ? nil : (isDisplay ? .display(latex) : .inline(latex), end.upperBound)
        }
        guard text.first == "$", let next = text.dropFirst().first, !next.isWhitespace, next != "$" else { return nil }
        let body = text.dropFirst()
        var i = body.startIndex
        while i < body.endIndex {
            if body[i] == "\\" { i = body.index(i, offsetBy: 2, limitedBy: body.endIndex) ?? body.endIndex; continue }
            if body[i] == "$" {
                let after = body.index(after: i)
                let closes = !body[body.index(before: i)].isWhitespace && !(after < body.endIndex && body[after].isNumber)
                return closes ? (.inline(String(body[..<i])), after) : nil
            }
            if body[i] == "\n", body[i...].hasPrefix("\n\n") { return nil }
            i = body.index(after: i)
        }
        return nil
    }
}

/// Converts LaTeX into Unicode text or VoiceOver speech.
public enum LaTeXText {
    public static func plain(_ source: String) -> String { join(source, spoken: false) }
    public static func spoken(_ source: String) -> String { join(source, spoken: true) }

    private static func join(_ source: String, spoken: Bool) -> String {
        MathSegment.parse(source).map {
            switch $0 {
            case .text(let text): text
            case .inline(let latex), .display(let latex): formula(latex, spoken: spoken)
            }
        }.joined()
    }

    static func formula(_ latex: String, spoken: Bool) -> String {
        var reader = Reader(rest: latex[...], spoken: spoken)
        return reader.sequence(until: nil).replacing(#/ {2,}/#, with: " ").replacing(#/([(\[]) /#) { $0.1 }.trimmingCharacters(in: .whitespaces)
    }

    private struct Reader {
        var rest: Substring
        let spoken: Bool

        mutating func sequence(until close: Character?) -> String {
            var out = ""
            while let c = rest.first {
                if c == close { rest.removeFirst(); return out }
                out += piece()
            }
            return out
        }

        mutating func piece() -> String {
            guard let c = rest.popFirst() else { return "" }
            switch c {
            case "{": return sequence(until: "}")
            case "}", "&": return " "
            case "\\": return command()
            case "^": return script(raised: true)
            case "_": return script(raised: false)
            case "~": return " "
            default:
                guard spoken else { return String(c) }
                if let word = Self.spokenCharacters[c] { return " \(word) " }
                return c.isLetter ? " \(c) " : String(c)
            }
        }

        private mutating func argument() -> String {
            while rest.first == " " { rest.removeFirst() }
            return piece().trimmingCharacters(in: .whitespaces)
        }

        private mutating func script(raised: Bool) -> String {
            let value = argument()
            if spoken {
                if raised { return switch value { case "2": " squared "; case "3": " cubed "; case "T", "top", "transpose": " transpose "; default: " to the \(value) " } }
                return " sub \(value) "
            }
            let table = raised ? Self.superscripts : Self.subscripts
            let mapped = value.compactMap { table[$0] }
            if mapped.count == value.count { return String(mapped) }
            return (raised ? "^" : "_") + (value.count > 1 ? "(\(value))" : value)
        }

        private mutating func command() -> String {
            guard let first = rest.first else { return "" }
            guard first.isLetter else {
                rest.removeFirst()
                return switch first { case "|": "‖"; case ",", ";", ":", " ", "\\": " "; case "!": ""; default: String(first) }
            }
            let name = String(rest.prefix(while: \.isLetter))
            rest = rest.dropFirst(name.count)
            if rest.first == " " { rest.removeFirst() }
            switch name {
            case "frac", "dfrac", "tfrac":
                let top = argument(), bottom = argument()
                return spoken ? " \(top) over \(bottom) " : "\(grouped(top))/\(grouped(bottom))"
            case "sqrt":
                let value = argument()
                return spoken ? " square root of \(value) " : value.count > 1 ? "√(\(value))" : "√\(value)"
            case "text", "mathrm", "operatorname", "textbf", "textit", "mathbf", "mathit", "mathcal", "mathbb", "mathsf", "boldsymbol", "bm":
                if name == "mathbb", rest.hasPrefix("{"), let letter = rest.dropFirst().first, rest.dropFirst(2).first == "}", let set = Self.sets[letter] {
                    rest = rest.dropFirst(3)
                    return spoken ? " \(set.spoken) " : set.symbol
                }
                if rest.first == "{" {
                    // Keep plain words intact for spoken output instead of spacing letters.
                    let word = rest.dropFirst().prefix { $0 != "}" && $0 != "{" && $0 != "\\" }
                    if rest.dropFirst(word.count + 1).first == "}" { rest = rest.dropFirst(word.count + 2); return spoken ? " \(word) " : String(word) }
                }
                return argument()
            case "hat", "bar", "tilde", "vec", "overline", "widehat", "widetilde":
                let value = argument(), marks = ["hat": "\u{302}", "widehat": "\u{302}", "tilde": "\u{303}", "widetilde": "\u{303}", "vec": "\u{20D7}"]
                return spoken ? " \(value) \(name.replacing("wide", with: "").replacing("overline", with: "bar")) " : value + (value.count == 1 ? marks[name] ?? "\u{304}" : "")
            case "begin", "end": _ = argument(); return " "
            case "left", "right", "big", "Big", "bigl", "bigr", "Bigl", "Bigr", "displaystyle", "textstyle", "limits", "nolimits", "mathstrut":
                if rest.first == "." { rest.removeFirst() }
                return ""
            case "quad", "qquad": return " "
            default:
                if let symbol = Self.symbols[name] {
                    if spoken { return " \(symbol.spoken) " }
                    return symbol.isRelation ? " \(symbol.symbol) " : symbol.symbol
                }
                // Treat unknown commands as function names (e.g. `log T`, `min(d, k)`).
                return spoken || !"(_^{".contains(rest.first ?? " ") ? " \(name) " : " \(name)"
            }
        }

        private func grouped(_ text: String) -> String { text.count > 1 && text.contains { !$0.isLetter && !$0.isNumber } ? "(\(text))" : text }

        static let spokenCharacters: [Character: String] = ["=": "equals", "+": "plus", "-": "minus", "*": "times", "/": "over", "<": "is less than", ">": "is greater than", "|": "bar"]
        static let sets: [Character: (symbol: String, spoken: String)] = ["R": ("ℝ", "the reals"), "N": ("ℕ", "the naturals"), "Z": ("ℤ", "the integers"), "Q": ("ℚ", "the rationals"), "C": ("ℂ", "the complex numbers"), "E": ("𝔼", "expectation"), "P": ("ℙ", "probability")]
        static let superscripts = Dictionary(uniqueKeysWithValues: zip("0123456789+-=()nTi", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿᵀⁱ"))
        static let subscripts = Dictionary(uniqueKeysWithValues: zip("0123456789+-=()aeijkmnoprstuvx", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑᵢⱼₖₘₙₒₚᵣₛₜᵤᵥₓ"))

        static let symbols: [String: (symbol: String, spoken: String, isRelation: Bool)] = {
            var table: [String: (symbol: String, spoken: String, isRelation: Bool)] = [:]
            let greek = "alpha α beta β gamma γ delta δ epsilon ε varepsilon ε zeta ζ eta η theta θ vartheta ϑ iota ι kappa κ lambda λ mu μ nu ν xi ξ pi π rho ρ sigma σ tau τ upsilon υ phi φ varphi φ chi χ psi ψ omega ω Gamma Γ Delta Δ Theta Θ Lambda Λ Xi Ξ Pi Π Sigma Σ Phi Φ Psi Ψ Omega Ω".split(separator: " ")
            for i in stride(from: 0, to: greek.count, by: 2) { table[String(greek[i])] = (String(greek[i + 1]), String(greek[i]).replacing("var", with: ""), false) }
            for (name, symbol, spoken) in [
                ("approx", "≈", "is about"), ("sim", "∼", "is distributed as"), ("leq", "≤", "is at most"), ("le", "≤", "is at most"), ("geq", "≥", "is at least"), ("ge", "≥", "is at least"),
                ("neq", "≠", "is not equal to"), ("ne", "≠", "is not equal to"), ("equiv", "≡", "is equivalent to"), ("propto", "∝", "is proportional to"), ("in", "∈", "in"), ("notin", "∉", "not in"),
                ("subset", "⊂", "is a subset of"), ("subseteq", "⊆", "is a subset of"), ("to", "→", "to"), ("rightarrow", "→", "to"), ("Rightarrow", "⇒", "implies"), ("leftarrow", "←", "from"), ("mapsto", "↦", "maps to"),
                ("ll", "≪", "is much less than"), ("gg", "≫", "is much greater than"), ("times", "×", "times"), ("pm", "±", "plus or minus"), ("cup", "∪", "union"), ("cap", "∩", "intersection"), ("mid", "|", "given"),
            ] { table[name] = (symbol, spoken, true) }
            for (name, symbol, spoken) in [
                ("cdot", "·", "times"), ("cdots", "⋯", "and so on"), ("ldots", "…", "and so on"), ("dots", "…", "and so on"), ("infty", "∞", "infinity"), ("partial", "∂", "partial"), ("nabla", "∇", "gradient of"),
                ("sum", "∑", "sum"), ("prod", "∏", "product"), ("int", "∫", "integral"), ("forall", "∀", "for all"), ("exists", "∃", "there exists"), ("odot", "⊙", "elementwise times"), ("otimes", "⊗", "tensor"), ("oplus", "⊕", "direct sum"),
                ("top", "⊤", "transpose"), ("ell", "ℓ", "ell"), ("circ", "∘", "composed with"), ("star", "⋆", "star"), ("ast", "∗", "star"), ("dagger", "†", "dagger"), ("prime", "′", "prime"), ("langle", "⟨", "("), ("rangle", "⟩", ")"),
                ("lVert", "‖", "norm of"), ("rVert", "‖", ""), ("Vert", "‖", "norm"), ("lvert", "|", "bar"), ("rvert", "|", "bar"), ("lfloor", "⌊", "floor of"), ("rfloor", "⌋", ""), ("lceil", "⌈", "ceiling of"), ("rceil", "⌉", ""), ("setminus", "∖", "minus"), ("emptyset", "∅", "the empty set"),
            ] { table[name] = (symbol, spoken, false) }
            return table
        }()
    }
}
