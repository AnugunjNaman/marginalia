import Foundation
import MarginaliaCore

/// Extracts and sanitizes bracketed `[item-id]` citations in library digests.
enum Citations {
    static func ids(in text: String) -> [ItemID] {
        text.matches(of: /\[([^\[\]\n]{1,400})\]/).flatMap { split($0.1) }.filter(isID).unique
    }

    /// Strips unknown ID citations and flattens Markdown links/images; preserves non-citation brackets like `[0, 1]`.
    static func clean(_ text: String, known: some Sequence<ItemID>) -> String {
        let known = Dictionary(known.map { ($0.lowercased(), $0) }) { first, _ in first }
        func find(_ id: String) -> ItemID? { known[id.lowercased()] ?? known["arxiv-" + id.lowercased()] }

        return text
            .replacing(/!?\[([^\[\]\n]*)\]\([^()\n]*\)/) { (match) -> String in find(String(match.1)).map { "[\($0)]" } ?? String(match.1) }
            .replacing(/([ \t]*)\[([^\[\]\n]{1,400})\]/) { (match) -> String in
                let ids = split(match.2)
                let kept = ids.compactMap(find).unique
                if !kept.isEmpty { return match.1 + kept.map { "[\($0)]" }.joined(separator: " ") }
                // Strip standalone numeric citations like " [7]", but keep "x[7]" and "[0, 1]".
                let isNumber = ids.count == 1 && !match.1.isEmpty && ids[0].allSatisfy(\.isNumber)
                return !ids.isEmpty && ids.allSatisfy(isID) || isNumber ? "" : String(match.0)
            }
    }

    private static func split(_ text: Substring) -> [String] {
        text.split { ",; `".contains($0) }.map(String.init)
    }

    private static func isID(_ text: String) -> Bool {
        text.wholeMatch(of: /(?:(?:arxiv|blog|tweet|idea|research)-[\w.\-]+|\d{4}\.\d{4,5}(?:v\d+)?)/.ignoresCase()) != nil
    }
}
