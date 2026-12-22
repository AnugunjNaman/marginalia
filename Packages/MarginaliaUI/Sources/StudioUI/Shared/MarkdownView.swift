import DesignSystem
import SwiftUI

struct MarkdownView: View {
    nonisolated enum Block: Equatable { case heading(String), bullet(String), paragraph(String) }
    let blocks: [Block], style: TypeStyle
    init(_ source: String, style: TypeStyle = .body) { blocks = Self.parse(source); self.style = style }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                switch block {
                case .heading(let text):
                    inline(text).type(.body, weight: .medium).foregroundStyle(Theme.muted).padding(.top, index == 0 ? 0 : 9).accessibilityAddTraits(.isHeader)
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Circle().fill(Theme.muted).frame(width: 3.5, height: 3.5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }.accessibilityHidden(true)
                        inline(text).type(style).foregroundStyle(Theme.text)
                    }
                case .paragraph(let text): inline(text).type(style).foregroundStyle(Theme.text)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> Text { Text((try? AttributedString(markdown: text)) ?? AttributedString(text)) }

    nonisolated static func parse(_ source: String) -> [Block] {
        var blocks: [Block] = [], paragraph: [String] = []
        func close() { if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] } }
        for raw in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { close() }
            else if let match = line.wholeMatch(of: /#{1,6}\s+(.+)/) { close(); blocks.append(.heading(String(match.1))) }
            else if let match = line.wholeMatch(of: /(?:[-*+]|\d+\.)\s+(.+)/) { close(); blocks.append(.bullet(String(match.1))) }
            else { paragraph.append(line) }
        }
        close()
        return blocks
    }
}
