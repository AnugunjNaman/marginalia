import Foundation

/// Decodes TeX accents/symbols in metadata text while leaving `$...$` math intact.
enum TeXText {
    static func plain(_ text: String) -> String {
        guard text.contains(where: { "\\{~`'-".contains($0) }) else { return text }
        var out = ""
        for (index, part) in text.split(separator: "$", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { out += "$" }
            out += index.isMultiple(of: 2) ? decode(part) : String(part)
        }
        return out
    }

    private static let accents: [Character: String] = [
        "'": "\u{301}", "`": "\u{300}", "^": "\u{302}", "\"": "\u{308}", "~": "\u{303}", "=": "\u{304}", ".": "\u{307}",
        "c": "\u{327}", "v": "\u{30C}", "u": "\u{306}", "H": "\u{30B}", "k": "\u{328}", "r": "\u{30A}", "d": "\u{323}", "b": "\u{331}",
    ]
    static let symbols: [String: String] = [
        "ss": "ß", "o": "ø", "O": "Ø", "l": "ł", "L": "Ł", "ae": "æ", "AE": "Æ", "oe": "œ", "OE": "Œ", "aa": "å", "AA": "Å",
        "i": "ı", "j": "ȷ", "S": "§", "P": "¶", "dots": "…", "ldots": "…", "textendash": "–", "textemdash": "—", "textregistered": "®",
        "texttrademark": "™", "copyright": "©", "pounds": "£", "textbackslash": "\\", "textasciitilde": "~", "textasciicircum": "^",
        "textquoteright": "’", "textquoteleft": "‘", "textquotedblleft": "“", "textquotedblright": "”", "textbar": "|",
        "textless": "<", "textgreater": ">", "textdegree": "°", "TeX": "TeX", "LaTeX": "LaTeX", "LaTeXe": "LaTeX", "BibTeX": "BibTeX",
        "quad": " ", "qquad": " ", "euro": "€", "checkmark": "✓", "textbullet": "•", "slash": "/",
    ]

    /// Parses a TeX accent starting at `index` (after `\`) and advances `index`.
    static func accent(_ chars: [Character], _ index: inout Int) -> String? {
        guard index < chars.count, let mark = accents[chars[index]] else { return nil }
        var i = index + 1
        // Letter accents require a following brace or space (e.g. \c{c} vs \cite).
        if chars[index].isLetter { guard i < chars.count, chars[i] == "{" || chars[i] == " " else { return nil } }
        while i < chars.count, chars[i] == " " { i += 1 }
        let braced = i < chars.count && chars[i] == "{"
        if braced { i += 1 }
        if i < chars.count, chars[i] == "\\" { i += 1 }     // \'{\i}
        guard i < chars.count, chars[i].isLetter else { return nil }
        let letter = chars[i] == "ı" ? "i" : String(chars[i])
        i += 1
        if braced { guard i < chars.count, chars[i] == "}" else { return nil }; i += 1 }
        index = i
        return (letter + mark).precomposedStringWithCanonicalMapping
    }

    private static func decode(_ part: Substring) -> String {
        let chars = Array(part)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                i += 1
                guard i < chars.count else { out += "\\"; break }
                if let letter = accent(chars, &i) { out += letter; continue }
                if "&%$#_{} ".contains(chars[i]) { out.append(chars[i]); i += 1; continue }
                if chars[i] == "\\" { out += " "; i += 1; continue }
                var name = ""
                while i < chars.count, chars[i].isASCII, chars[i].isLetter { name.append(chars[i]); i += 1 }
                if let symbol = symbols[name] {
                    out += symbol
                    if i < chars.count, chars[i] == " " { i += 1 }
                } else if name.isEmpty {
                    if i < chars.count, !",;:!/-".contains(chars[i]) { out.append(chars[i]) }
                    i += 1
                } else if ["emph", "textit", "textbf", "texttt", "textsc", "textrm", "textsf", "text", "it", "bf", "em", "tt", "sc", "rm", "url",
                           "mbox", "textsuperscript", "textsubscript", "noopsort", "relax"].contains(name) {
                    while i < chars.count, chars[i] == " " { i += 1 }
                } else {
                    out += "\\" + name      // Keep unknown commands in case they are unescaped math.
                }
                continue
            case "{", "}": break
            case "~": out += " "
            case "`" where chars[safe: i + 1] == "`": out += "“"; i += 1
            case "'" where chars[safe: i + 1] == "'": out += "”"; i += 1
            case "-" where chars[safe: i + 1] == "-":
                if chars[safe: i + 2] == "-" { out += "—"; i += 2 } else { out += "–"; i += 1 }
            default: out.append(c)
            }
            i += 1
        }
        return out
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
