import Foundation

struct BibTeX {
    var key: String
    var type: String
    var fields: [String: String]

    /// "Vaswani, A., Shazeer, N. (2017). Attention is all you need. NeurIPS. https://… [vaswani2017]"
    var line: String {
        let people = (fields["author"] ?? fields["editor"] ?? "").collapsed.components(separatedBy: " and ").filter { !$0.isEmpty }
        var who = people.prefix(8).map { $0 == "others" ? "et al." : $0 }.joined(separator: people.contains { $0.contains(",") } ? "; " : ", ")
        if people.count > 8 { who += " et al." }
        let year = fields["year"] ?? fields["date"].map { String($0.prefix(4)) }
        let venue = ["journal", "journaltitle", "booktitle", "publisher", "school", "institution", "howpublished", "note"].lazy.compactMap { fields[$0] }.first { !$0.isEmpty && !$0.hasPrefix("http") }
        var link = fields["url"]
        if link == nil, let id = fields["eprint"], fields["archiveprefix"]?.lowercased() ?? "arxiv" == "arxiv", id.contains(/^\d{4}\.\d{4,5}|\//) { link = "https://arxiv.org/abs/" + id }
        if link == nil, let doi = fields["doi"] { link = doi.hasPrefix("http") ? doi : "https://doi.org/" + doi }
        var parts = [who + (year.map { who.isEmpty ? $0 : " (\($0))" } ?? ""), fields["title"] ?? "", venue ?? ""].filter { !$0.isEmpty }.map { $0.hasSuffix(".") || $0.hasSuffix("?") ? $0 : $0 + "." }
        if let link { parts.append(link) }
        parts.append("[\(key)]")
        return parts.joined(separator: " ")
    }

    static func entries(in text: String) -> [BibTeX] {
        let chars = Array(text)
        var entries: [BibTeX] = []
        var strings: [String: String] = Dictionary(uniqueKeysWithValues: ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"].map { ($0, $0.capitalized) })
        var i = 0

        func skipSpace() { while i < chars.count, chars[i].isWhitespace { i += 1 } }
        func word() -> String {
            let start = i
            while i < chars.count, chars[i].isLetter || chars[i].isNumber || "_-:.+/'".contains(chars[i]) { i += 1 }
            return String(chars[start..<i])
        }
        func value() -> String {
            var out = ""
            while i < chars.count {
                skipSpace()
                guard i < chars.count else { break }
                if chars[i] == "{" || chars[i] == "\"" {
                    let quote = chars[i] == "\""
                    var depth = 0
                    i += 1
                    let start = i
                    while i < chars.count {
                        if chars[i] == "\\" { i += 2; continue }
                        if chars[i] == "{" { depth += 1 } else if chars[i] == "}" { if depth == 0, !quote { break }; depth -= 1 } else if quote, chars[i] == "\"", depth == 0 { break }
                        i += 1
                    }
                    out += String(chars[start..<min(i, chars.count)])
                    i += 1
                } else {
                    let name = word()
                    if name.isEmpty { break }
                    out += strings[name.lowercased()] ?? name
                }
                skipSpace()
                guard i < chars.count, chars[i] == "#" else { break }
                i += 1
            }
            return TeXText.plain(out).collapsed
        }

        while i < chars.count {
            guard chars[i] == "@" else { i += 1; continue }
            i += 1
            let type = word().lowercased()
            skipSpace()
            guard i < chars.count, chars[i] == "{" || chars[i] == "(", !["comment", "preamble"].contains(type) else { continue }
            i += 1
            skipSpace()
            var entry = BibTeX(key: "", type: type, fields: [:])
            if type != "string" {
                let start = i
                while i < chars.count, chars[i] != ",", chars[i] != "}" { i += 1 }
                entry.key = String(chars[start..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            while i < chars.count, chars[i] != "}", chars[i] != ")", chars[i] != "@" {
                if chars[i] == "," || chars[i].isWhitespace { i += 1; continue }
                let name = word().lowercased()
                skipSpace()
                guard !name.isEmpty, i < chars.count, chars[i] == "=" else { i += 1; continue }
                i += 1
                let content = value()
                if type == "string" { strings[name] = content } else if !content.isEmpty { entry.fields[name] = content }
            }
            if type != "string", !entry.fields.isEmpty { entries.append(entry) }
        }
        return entries
    }
}
