import Foundation
import MarginaliaCore

/// Token estimation and context-window truncation.
enum Budget {
    /// Conservative token estimate (~3 ASCII bytes/token, 1 non-ASCII scalar/token).
    static func tokens(_ text: some StringProtocol) -> Int {
        var ascii = 0, other = 0
        for byte in text.utf8 { if byte < 0x80 { ascii += 1 } else if byte >= 0xC0 { other += 1 } }
        return ascii / 3 + other + 1
    }

    /// Fallback context size when unknown.
    static let usualContext = 1_000_000

    /// Available input tokens with a 10% safety margin.
    static func room(for model: CatalogModel, answer: Int, besides used: Int) -> Int {
        let context = model.info.contextTokens ?? usualContext
        let input = min(model.inputTokens ?? context, context - answer)
        return max(0, input * 9 / 10 - used)
    }

    /// Truncates from the end of the appendix first, then the middle of the body.
    static func fit(_ markdown: String, tokens limit: Int) -> (text: String, note: String?) {
        var total = tokens(markdown)
        guard total > limit else { return (markdown, nil) }
        var pieces = pieces(of: markdown)
        let sizes = pieces.map(tokens)
        total = sizes.reduce(0, +)
        var notes: [String] = []

        if let appendix = appendixStart(pieces) {
            var end = pieces.count, dropped = 0
            while end > appendix, total > limit { end -= 1; total -= sizes[end]; dropped += words(pieces[end]) }
            pieces.removeSubrange(end...)
            pieces.append("\n[About \(dropped) words of the appendix are left out here.]\n")
            notes.append("about \(dropped) words from the end of the appendix")
        }
        if total > limit {
            // Preserve head (60%) and tail (40%), dropping the middle.
            var head = 0, headSize = 0
            while head < pieces.count, headSize + tokens(pieces[head]) <= limit * 6 / 10 { headSize += tokens(pieces[head]); head += 1 }
            var tail = pieces.count, tailSize = 0
            while tail > head, headSize + tailSize + tokens(pieces[tail - 1]) <= limit { tail -= 1; tailSize += tokens(pieces[tail]) }
            let dropped = pieces[head..<tail].map(words).reduce(0, +)
            pieces.replaceSubrange(head..<tail, with: ["\n[About \(dropped) words are left out here.]\n"])
            notes.append("about \(dropped) words from the middle")
        }
        return (pieces.joined(), "The text was too long to include whole. Left out: \(notes.joined(separator: ", and ")). The gaps are marked. Don't guess what they say.")
    }

    static func clip(_ text: String, tokens limit: Int) -> String {
        guard tokens(text) > limit else { return text }
        var size = 0
        var kept = ""
        for piece in pieces(of: text, longest: 200) {
            size += tokens(piece)
            if size > limit { break }
            kept += piece
        }
        return kept + "\n[The rest is left out.]"
    }

    /// Splits text into lossless line/word chunks capped around `longest` bytes.
    private static func pieces(of text: String, longest: Int = 1500) -> [String] {
        let bytes = Array(text.utf8)
        var pieces: [String] = []
        var start = 0, space = 0
        func cut(at end: Int) {
            pieces.append(String(decoding: bytes[start..<end], as: UTF8.self))
            start = end
        }
        for (index, byte) in bytes.enumerated() {
            if byte == 0x0A { cut(at: index + 1) } else if byte == 0x20 { space = index + 1 }
            // Fallback split on a UTF-8 scalar boundary if no space was found.
            if index + 1 - start >= longest, index + 1 == bytes.count || bytes[index + 1] & 0xC0 != 0x80 { cut(at: space > start ? space : index + 1) }
        }
        if start < bytes.count { cut(at: bytes.count) }
        return pieces
    }

    static func words(_ text: String) -> Int { text.utf8.split { $0 == 0x20 || $0 == 0x0A || $0 == 0x09 || $0 == 0x0D }.count }

    private static func appendixStart(_ pieces: [String]) -> Int? {
        var concluded = false
        for (index, piece) in pieces.enumerated() {
            guard piece.utf8.first == UInt8(ascii: "#") || piece.utf8.count < 100 else { continue }
            let line = piece.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isHeading = line.hasPrefix("#")
            if line.count < 100, line.firstMatch(of: /^(?:#+\s*)?(?:[\da-z.]+\s+)?(?:appendix|appendices|supplementa\w*|supporting information)\b/) != nil,
               isHeading || index > pieces.count / 2 { return index }
            if isHeading, line.contains(/conclu|discussion|acknowledg/) { concluded = true }
            if concluded, line.firstMatch(of: /^#+\s*a[.:]?\s+\S/) != nil { return index }
        }
        return nil
    }
}
