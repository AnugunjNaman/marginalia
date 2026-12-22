import Foundation
import MarginaliaCore

// Avoids collision with SwiftUI.Link.
typealias SourceLink = MarginaliaCore.Link

struct AddPlan: Equatable {
    struct Entry: Equatable, Identifiable {
        let id: ItemID
        let category: MarginaliaCore.Category
        let detail: String
        let input: AddInput
        let link: Link?
    }
    let entries: [Entry]

    init(_ text: String) {
        if let links = Self.links(in: text) { entries = links.map(Entry.init); return }
        let preview = AddPreview(text)
        // Prose containing multiple links is treated as an idea rather than dropping extra links.
        let linksMentioned = text.split(whereSeparator: \.isWhitespace).count { $0.contains("://") }
        switch preview {
        case .empty: entries = []
        case .link(let link) where linksMentioned < 2: entries = [Entry(link)]
        case .link, .idea: entries = [Entry(idea: text.trimmingCharacters(in: .whitespacesAndNewlines))]
        }
    }

    var isEmpty: Bool { entries.isEmpty }
    var category: MarginaliaCore.Category? { Set(entries.map(\.category)).count == 1 ? entries[0].category : nil }

    // Returns deduplicated links only when every non-empty line consists solely of links (2+ unique).
    private static func links(in text: String) -> [Link]? {
        var found: [Link] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
            let words = line.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",;")) }.filter { !$0.isEmpty }
            let links = words.compactMap { Link($0) }
            if links.count == words.count { found += links }
            else if case .link(let link) = AddPreview(String(line)) { found.append(link) }
            else { return nil }
        }
        var seen = Set<ItemID>()
        let unique = found.filter { seen.insert($0.itemID).inserted }
        return unique.count > 1 ? unique : nil
    }
}

extension AddPlan.Entry {
    init(idea: String) {
        self.init(id: "idea", category: .ideas, detail: String(localized: "Gets written up with your papers and research"), input: .idea(idea), link: nil)
    }
    init(_ link: Link) {
        let detail = switch link {
        case .arxiv(let id, _): String(localized: "Paper \(id)")
        case .tweet: link.placeholderTitle
        case .web(let url): url.host()?.replacing(/^www\./, with: "") ?? link.placeholderTitle
        }
        self.init(id: link.itemID, category: link.category, detail: detail, input: .link(link.url.absoluteString), link: link)
    }
}
