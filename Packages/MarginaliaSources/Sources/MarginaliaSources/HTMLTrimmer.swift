import Foundation

/// Pre-strips scripts, styles, comments, MathML bodies, and unused attributes before SwiftSoup parses HTML.
enum HTMLTrimmer {
    struct Result { var html: [UInt8]; var hasTeXScript: Bool }

    private static let droppedAlways: Set<String> = ["style", "noscript", "template", "iframe", "object", "audio", "video", "canvas"]
    private static let kept: Set<String> = [
        "class", "id", "href", "src", "alt", "alttext", "encoding", "display", "type", "role", "property", "name", "content", "datetime",
        "itemprop", "rel", "colspan", "rowspan", "start", "hidden", "aria-hidden", "lang", "data-lang", "data-language", "charset", "http-equiv", "block", "data-inline",
    ]

    static func latexML(_ data: Data) -> [UInt8]? {
        guard let start = data.range(of: Data("<article".utf8)),
              let end = data.range(of: Data("</article>".utf8), options: .backwards), start.lowerBound < end.lowerBound else { return nil }
        // Keep <svg> so LaTeXML <foreignObject> text boxes can be inspected.
        return trim(data[start.lowerBound..<end.upperBound], dropSVG: false).html
    }

    static func page(_ data: Data) -> Result { trim(data, dropSVG: true) }

    private static func trim(_ data: Data, dropSVG: Bool) -> Result {
        let bytes = [UInt8](data)
        return bytes.withUnsafeBufferPointer { trim($0, dropSVG: dropSVG) }
    }

    private static func trim(_ s: UnsafeBufferPointer<UInt8>, dropSVG: Bool) -> Result {
        var out: [UInt8] = []
        out.reserveCapacity(s.count / 2)
        var hasTeXScript = false
        var i = 0
        let n = s.count
        while i < n {
            guard s[i] == .lt else {
                let from = i
                while i < n, s[i] != .lt { i += 1 }
                out.append(contentsOf: s[from..<i])
                continue
            }
            if matches(s, i, "<!--") {
                i = find(s, "-->", from: i + 4).map { $0 + 3 } ?? n
                continue
            }
            let closing = i + 1 < n && s[i + 1] == .slash
            let nameStart = i + (closing ? 2 : 1)
            guard nameStart < n, isLetter(s[nameStart]) else {
                out.append(s[i]); i += 1
                continue
            }
            var j = nameStart
            while j < n, !isSpace(s[j]), s[j] != .gt, s[j] != .slash { j += 1 }
            let name = String(decoding: s[nameStart..<j], as: UTF8.self).lowercased()

            // Parse attributes per HTML spec: quotes only delimit values immediately after '='.
            var attributes: [UInt8] = []
            var type = "", hasAltText = false, selfClosing = false
            while j < n, s[j] != .gt {
                if isSpace(s[j]) || s[j] == .slash { selfClosing = s[j] == .slash; j += 1; continue }
                let keyStart = j
                j += 1
                while j < n, !isSpace(s[j]), s[j] != .gt, s[j] != .equals, s[j] != .slash { j += 1 }
                let keyRange = keyStart..<j
                var k = j
                while k < n, isSpace(s[k]) { k += 1 }
                var value: Range<Int>?
                if k < n, s[k] == .equals {
                    k += 1
                    while k < n, isSpace(s[k]) { k += 1 }
                    if k < n, s[k] == .quote || s[k] == .apostrophe {
                        let quote = s[k]
                        let from = k + 1
                        k = from
                        while k < n, s[k] != quote { k += 1 }
                        value = from..<k
                        j = min(k + 1, n)
                    } else {
                        let from = k
                        while k < n, !isSpace(s[k]), s[k] != .gt { k += 1 }
                        value = from..<k
                        j = k
                    }
                }
                selfClosing = false
                if closing { continue }
                let key = String(decoding: s[keyRange], as: UTF8.self).lowercased()
                if key == "style", let value {
                    let style = String(decoding: s[value], as: UTF8.self).lowercased().filter { !$0.isWhitespace }
                    if style.contains("display:none") || style.contains("visibility:hidden") { attributes += Array(" hidden".utf8) }
                    continue
                }
                guard kept.contains(key) else { continue }
                if key == "alttext" { hasAltText = true }
                if key == "type", let value { type = String(decoding: s[value], as: UTF8.self).lowercased() }
                attributes.append(.space)
                attributes += Array(key.utf8)
                if let value {
                    if value.count > 4096, key != "alttext", key != "content", key != "alt" { attributes += Array("=\"\"".utf8); continue }
                    attributes += [.equals, .quote]
                    for byte in s[value] { if byte == .quote { attributes += Array("&quot;".utf8) } else { attributes.append(byte) } }
                    attributes.append(.quote)
                }
            }
            let next = min(j + 1, n)

            if closing {
                out += [.lt, .slash]; out += Array(name.utf8); out.append(.gt)
                i = next
                continue
            }
            var drop = droppedAlways.contains(name) || (dropSVG && name == "svg")
            if name == "script" {
                let isMath = type.hasPrefix("math/tex")
                hasTeXScript = hasTeXScript || isMath
                drop = !(isMath || type == "application/ld+json")
            }
            if name == "script", !hasTeXScript, drop {
                let end = closeTag(s, "script", from: next)
                hasTeXScript = mentionsTeX(s, i..<end.start)
            }
            // Strip MathML children when `alttext` already holds the LaTeX source.
            if name == "math", hasAltText {
                out += Array("<math".utf8); out += attributes; out += Array("></math>".utf8)
                i = selfClosing ? next : closeTag(s, name, from: next).end
                continue
            }
            if drop {
                let end = closeTag(s, name, from: next)
                let unclosed = end.start == n && !["script", "style"].contains(name)
                i = unclosed || (selfClosing && name != "script") ? next : end.end
                continue
            }
            out.append(.lt); out += Array(name.utf8); out += attributes
            if selfClosing { out.append(.slash) }
            out.append(.gt)
            i = next
            if name == "script" || name == "title" || name == "textarea" {
                let end = closeTag(s, name, from: next)
                out.append(contentsOf: s[next..<end.end])
                i = end.end
            }
        }
        return Result(html: out, hasTeXScript: hasTeXScript)
    }

    private static func closeTag(_ s: UnsafeBufferPointer<UInt8>, _ name: String, from: Int) -> (start: Int, end: Int) {
        let mark = "</" + name
        var i = from
        while let found = find(s, "</", from: i) {
            if matches(s, found, mark) {
                var end = found + mark.utf8.count
                while end < s.count, s[end] != .gt { end += 1 }
                return (found, min(end + 1, s.count))
            }
            i = found + 2
        }
        return (s.count, s.count)
    }

    /// Detects MathJax/KaTeX loaders so inline `$...$` can be treated as math.
    private static func mentionsTeX(_ s: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Bool {
        // Skip large JS bundles that mention these names incidentally.
        guard range.count < 20_000 else { return false }
        let text = String(decoding: s[range], as: UTF8.self).lowercased()
        return text.contains("mathjax") || text.contains("katex") || text.contains("rendermathinelement")
    }

    private static func find(_ s: UnsafeBufferPointer<UInt8>, _ text: StaticString, from: Int) -> Int? {
        let count = text.utf8CodeUnitCount
        guard from + count <= s.count, let base = s.baseAddress else { return nil }
        guard let hit = memmem(base + from, s.count - from, text.utf8Start, count) else { return nil }
        return UnsafeRawPointer(base).distance(to: hit)
    }

    /// ASCII case-insensitive match; `text` must be lowercase.
    private static func matches(_ s: UnsafeBufferPointer<UInt8>, _ at: Int, _ text: String) -> Bool {
        guard at + text.utf8.count <= s.count else { return false }
        var i = at
        for byte in text.utf8 {
            let c = s[i]
            guard (c >= 65 && c <= 90 ? c | 32 : c) == byte else { return false }
            i += 1
        }
        return true
    }

    private static func isLetter(_ b: UInt8) -> Bool { (b | 32) >= 97 && (b | 32) <= 122 }
    private static func isSpace(_ b: UInt8) -> Bool { b == 32 || (b >= 9 && b <= 13) }
}

extension UInt8 {
    static let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), slash = UInt8(ascii: "/"), equals = UInt8(ascii: "=")
    static let quote = UInt8(ascii: "\""), apostrophe = UInt8(ascii: "'"), space = UInt8(ascii: " ")
}

enum PageText {
    /// Decodes HTML to UTF-8: HTTP charset -> meta charset -> UTF-8 -> Windows-1252.
    static func utf8(_ data: Data, charset: String?) -> Data {
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        let declared = charset ?? head.firstMatch(of: /(?i)charset=["']?([a-z0-9_\-]+)/).map { String($0.1) }
        if let declared, !["utf-8", "utf8"].contains(declared.lowercased()) {
            let cf = CFStringConvertIANACharSetNameToEncoding(declared as CFString)
            if cf != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) { return Data(text.utf8) }
        }
        if String(validating: data, as: UTF8.self) != nil { return data }
        // Tolerate sparse invalid UTF-8 bytes when charset was declared.
        let repaired = String(decoding: data, as: UTF8.self)
        if repaired.unicodeScalars.lazy.filter({ $0 == "\u{FFFD}" }).prefix(200).count < 200, declared != nil { return Data(repaired.utf8) }
        return Data((String(data: data, encoding: .windowsCP1252) ?? repaired).utf8)
    }
}
