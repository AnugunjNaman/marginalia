import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

enum SearchEntry: Identifiable, Equatable {
    case add(SourceLink), hit(SearchHit)
    var id: String { switch self { case .add(let link): "add:" + link.itemID; case .hit(let hit): hit.id } }

    @MainActor static func list(_ model: AppModel, recent: [ItemRow]) -> [SearchEntry] {
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return recent.map { .hit(SearchHit(row: $0, excerpt: "")) } }
        let hits = model.hits.map(SearchEntry.hit)
        // Only offer to add queries that look like a URL/domain and aren't already in hits.
        guard case .link(let link) = AddPreview(query), query.contains(where: { "./:".contains($0) }), !model.hits.contains(where: { $0.id == link.itemID }) else { return hits }
        return [.add(link)] + hits
    }
}

struct SearchRow: View {
    let entry: SearchEntry, query: String

    var body: some View {
        HStack(spacing: 11) {
            switch entry {
            case .add(let link):
                Image(systemName: "plus").type(.body, weight: .semibold).foregroundStyle(Theme.inverse)
                    .frame(width: 26, height: 26).background(Theme.text, in: .rect(cornerRadius: 7.5, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add to \(link.category.title)").type(.rowTitle).foregroundStyle(Theme.text)
                    Text(link.url.absoluteString).type(.caption).foregroundStyle(Theme.muted).truncationMode(.middle)
                }
            case .hit(let hit):
                CategoryMark(hit.row.category, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.highlight(words: query, in: LaTeXText.plain(hit.row.title))).type(.rowTitle, weight: query.isEmpty ? .medium : .regular).foregroundStyle(Theme.text)
                    Text(hit.excerpt.isEmpty ? AttributedString(hit.row.byline.isEmpty ? hit.row.category.title : hit.row.byline) : Self.excerpt(LaTeXText.plain(hit.excerpt)))
                        .type(.caption).foregroundStyle(Theme.muted)
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    static func excerpt(_ marked: String) -> AttributedString {
        // Trim leading context so the first match fits on one line.
        var text = marked
        if let first = marked.range(of: "**"), marked.distance(from: marked.startIndex, to: first.lowerBound) > 36 {
            let start = marked.index(first.lowerBound, offsetBy: -28)
            text = "…" + (marked[start...].split(separator: " ", maxSplits: 1).last.map(String.init) ?? String(marked[start...]))
        }
        return text.components(separatedBy: "**").enumerated().reduce(into: AttributedString()) { result, part in
            var piece = AttributedString(part.element.replacing("\n", with: " "))
            if !part.offset.isMultiple(of: 2) { piece.foregroundColor = Theme.text; piece.inlinePresentationIntent = .stronglyEmphasized }
            result += piece
        }
    }

    static func highlight(words query: String, in title: String) -> AttributedString {
        var result = AttributedString(title)
        for word in query.split(separator: " ") where word.count > 1 {
            var from = title.startIndex
            while let range = title.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<title.endIndex) {
                if let place = Range(range, in: result) { result[place].inlinePresentationIntent = .stronglyEmphasized }
                from = range.upperBound
            }
        }
        return result
    }
}

struct SearchMessage: View {
    let query: String
    var body: some View {
        VStack(spacing: 4) {
            Text("No Matches for “\(query)”").type(.body, weight: .medium).foregroundStyle(Theme.text)
            Text("Search looks through titles, summaries, notes and the full text.").type(.caption).foregroundStyle(Theme.muted)
        }
        .multilineTextAlignment(.center).lineLimit(3)
        .frame(maxWidth: .infinity).padding(.horizontal, Space.xl).padding(.vertical, 28)
    }
}

extension AppModel {
    func choose(_ entry: SearchEntry) {
        showsSearch = false
        switch entry {
        case .add(let link): Task { await add(.link(link.url.absoluteString)) }
        case .hit(let hit): open(hit.id, in: hit.row.category)
        }
        query = ""
    }
}
