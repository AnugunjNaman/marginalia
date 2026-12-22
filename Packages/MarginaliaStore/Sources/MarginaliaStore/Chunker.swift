import Foundation

enum Chunker {
    static let shortest = 80, longest = 250

    static func chunks(_ markdown: String) -> [String] {
        var result: [String] = [], current: [Substring] = [], words = 0
        func flush() {
            defer { current = []; words = 0 }
            guard words > 0 else { return }
            let text = current.joined(separator: "\n\n")
            if words < shortest, let last = result.last, count(last) + words <= longest { result[result.count - 1] = last + "\n\n" + text } else { result.append(text) }
        }
        for block in blocks(markdown) {
            let size = count(block)
            let isHeading = block.hasPrefix("#")
            if words >= shortest, isHeading || words + size > longest { flush() }
            if size > longest {
                flush()
                result += split(block)
            } else {
                if words + size > longest { flush() }
                current.append(block); words += size
            }
        }
        flush()
        return result.filter { count($0) >= 5 }
    }

    static func count(_ text: some StringProtocol) -> Int {
        var words = 0, inside = false
        for byte in text.utf8 {
            let space = byte == 32 || (9...13).contains(byte)
            if inside && space { inside = false } else if !inside && !space { inside = true; words += 1 }
        }
        return words
    }

    /// Splits into paragraphs, keeping fenced code and display math blocks intact and dropping images.
    private static func blocks(_ markdown: String) -> [Substring] {
        var blocks: [Substring] = [], start: String.Index?, end = markdown.startIndex, fence = false
        func close() { if let first = start { blocks.append(markdown[first..<end]) }; start = nil }
        for line in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let text = line.drop { $0 == " " || $0 == "\t" }
            if text.hasPrefix("```") || text.hasPrefix("$$") && !text.dropFirst(2).contains("$$") { fence.toggle() }
            if !fence, text.isEmpty { close(); continue }
            if !fence, text.hasPrefix("![") { continue }
            if !fence, text.hasPrefix("#") { close() }
            if start == nil { start = line.startIndex }
            end = line.endIndex
        }
        close()
        return blocks
    }

    private static func split(_ block: Substring) -> [String] {
        var pieces: [String] = [], current: [Substring] = []
        let target = 180
        for word in block.split(whereSeparator: \.isWhitespace) {
            current.append(word)
            let ends = word.last.map { ".!?".contains($0) } ?? false
            if (current.count >= target && ends) || current.count >= longest { pieces.append(current.joined(separator: " ")); current = [] }
        }
        if !current.isEmpty {
            if current.count < shortest, let last = pieces.last, count(last) + current.count <= longest {
                pieces[pieces.count - 1] = last + " " + current.joined(separator: " ")
            } else { pieces.append(current.joined(separator: " ")) }
        }
        return pieces
    }
}
