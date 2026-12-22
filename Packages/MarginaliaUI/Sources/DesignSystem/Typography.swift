import Foundation

extension String {
    /// Converts straight quotes and apostrophes to curly ones; skips strings containing backticks.
    public var typographic: String {
        guard contains(where: { $0 == "'" || $0 == "\"" }), !contains("`") else { return self }
        var result = "", previous: Character = " "
        for c in self {
            switch c {
            case "'" where previous.isLetter || previous.isNumber: result.append("\u{2019}")
            case "\"": result.append(previous.isWhitespace || "([{/\u{2014}\u{2013}".contains(previous) ? "\u{201C}" : "\u{201D}")
            default: result.append(c)
            }
            previous = c
        }
        return result
    }

    /// Inserts word joiners after hyphens to prevent line breaks inside hyphenated compounds.
    public var keepingCompounds: String {
        guard contains("-") else { return self }
        var result = "", previous: Character = " "
        for c in self {
            if previous == "-", c.isLetter || c.isNumber { result.append("\u{2060}") }
            result.append(c); previous = c
        }
        return result
    }
}
