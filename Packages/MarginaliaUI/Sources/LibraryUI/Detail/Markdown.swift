import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

enum MarkdownBlock: Sendable, Equatable {
    case heading(Int, String), paragraph(String), bullet(String, marker: String?), quote(String), code(String), footnote(String, marker: String)

    static func parse(_ source: String) -> [MarkdownBlock] {
        let source = source.contains("[^") ? source.replacing(/\[\^(\d+)\](?!:)/) { String($0.1.map { Self.raised[$0] ?? $0 }) } : source
        var blocks: [MarkdownBlock] = [], paragraph: [Substring] = [], code: [Substring]? = nil, inMath = false
        func flush() { if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] } }
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("```") {
                if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code?.append(line); continue }
            // Keep blank lines and lines starting with '-' inside display math blocks.
            if text.components(separatedBy: "$$").count.isMultiple(of: 2) { inMath.toggle(); paragraph.append(Substring(text)); continue }
            if inMath { if !text.isEmpty { paragraph.append(Substring(text)) }; continue }
            if text.isEmpty { flush() }
            else if let match = text.wholeMatch(of: /\[\^([^\]]+)\]:\s*(.+)/) { flush(); blocks.append(.footnote(String(match.2), marker: String(match.1))) }
            else if let match = text.wholeMatch(of: /(#{1,6})\s+(.+?)\s*#*/) { flush(); blocks.append(.heading(match.1.count, String(match.2))) }
            else if let match = text.wholeMatch(of: /[-*•]\s+(.+)/) { flush(); blocks.append(.bullet(String(match.1), marker: nil)) }
            else if let match = text.wholeMatch(of: /(\d{1,3}[.)])\s+(.+)/) { flush(); blocks.append(.bullet(String(match.2), marker: String(match.1))) }
            else if text.hasPrefix(">") { flush(); blocks.append(.quote(text.drop { $0 == ">" || $0 == " " }.description)) }
            else if text.hasPrefix("|") { if case .code(let table)? = blocks.last, table.hasPrefix("|"), paragraph.isEmpty { blocks[blocks.count - 1] = .code(table + "\n" + text) } else { flush(); blocks.append(.code(text)) } }
            else { paragraph.append(Substring(text)) }
        }
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static let raised: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹"]

    /// Strips a leading H1 if it duplicates `title`.
    @concurrent static func parsed(_ source: String, under title: String) async -> [MarkdownBlock] {
        var blocks = parse(source)
        if case .heading(1, let first)? = blocks.first, first.localizedCaseInsensitiveCompare(title) == .orderedSame { blocks.removeFirst() }
        return blocks
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    var body: some View {
        switch block {
        case .heading(let level, let text):
            MathText(text, style: level <= 2 ? .lead : .heading, weight: .semibold).foregroundStyle(Theme.text)
                .padding(.top, level <= 2 ? 22 : 12).accessibilityAddTraits(.isHeader)
        case .paragraph(let text): MathText(text).foregroundStyle(Theme.text)
        case .bullet(let text, let marker):
            if let marker {
                HStack(alignment: .firstTextBaseline, spacing: 8) { Text(marker).type(.reading).monospacedDigit().foregroundStyle(Theme.muted); MathText(text).foregroundStyle(Theme.text) }
            } else { Bullet { MathText(text).foregroundStyle(Theme.text) } }
        case .footnote(let text, let marker):
            HStack(alignment: .firstTextBaseline, spacing: 8) { Text(marker).type(.caption).monospacedDigit().foregroundStyle(Theme.muted); MathText(text, style: .body).foregroundStyle(Theme.secondary) }
        case .quote(let text):
            HStack(spacing: 12) { Capsule().fill(Theme.lineStrong).frame(width: 2); MathText(text, style: .quote).foregroundStyle(Theme.secondary) }.fixedSize(horizontal: false, vertical: true)
        case .code(let text):
            ScrollView(.horizontal) { Text(text).type(.caption).monospaced().foregroundStyle(Theme.text).padding(12) }
                .scrollIndicators(.hidden).background(Theme.field, in: .rect(cornerRadius: Radius.row, style: .continuous))
        }
    }
}

struct SourceReader: View {
    let id: ItemID, title: String
    @Environment(AppModel.self) private var model
    @State private var blocks: [MarkdownBlock]?
    @State private var kind: SourceKind?
    @State private var problem: String?
    @State private var width: CGFloat = 0

    var body: some View {
        // Match SummaryPage column geometry so the title stays aligned when switching modes.
        let page = Page.columns(in: width - 2 * Page.side(width), hasMargin: width >= Page.breakpoint)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 13) {
                MathText(title.keepingCompounds, style: .title).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                if let kind { Text(Self.origin(kind)).type(.caption).foregroundStyle(Theme.muted).padding(.bottom, 6) }
                if let blocks { ForEach(blocks.indices, id: \.self) { MarkdownBlockView(block: blocks[$0]) } }
            }
            .textSelection(.enabled)
            .frame(width: page.column, alignment: .leading)
            .padding(.leading, Page.side(width) + page.x).padding(.top, SummaryPage.top).padding(.bottom, 64)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .overlay { if blocks == nil { ReaderWait(text: "Opening the text", problem: problem, retry: load) } }
        .task { await read() }
    }

    private func load() { Task { await read() } }
    private func read() async {
        problem = nil
        do {
            guard let text = try await model.backend.sourceText(id) else { problem = "There’s no saved text for this yet."; return }
            let parsed = await MarkdownBlock.parsed(text.markdown, under: title)
            kind = text.kind; blocks = parsed
        } catch { problem = (error as? AppFailure)?.message ?? error.localizedDescription }
    }

    private static func origin(_ kind: SourceKind) -> String {
        switch kind {
        case .arxivHTML: "From the web version on arXiv"
        case .ar5iv: "From the web version on ar5iv"
        case .pdfText: "Text taken from the PDF. Formulas and tables may look rough."
        case .article, .webView: "From the web page"
        case .fxTwitter: "From X"
        case .abstractOnly: "Only the abstract was available"
        case .importedFile: "From your file"
        }
    }
}

struct FileText: View {
    let id: ItemID, title: String
    @Environment(AppModel.self) private var model
    @State private var blocks: [MarkdownBlock] = []
    private let limit = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(blocks.prefix(limit).indices, id: \.self) { MarkdownBlockView(block: blocks[$0]) }
            if blocks.count > limit { Button("Read All of It") { model.reader = .text }.buttonStyle(.quiet).padding(.top, Space.s) }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: id) { if let text = try? await model.backend.sourceText(id) { blocks = await MarkdownBlock.parsed(text.markdown, under: title) } }
    }
}

struct ReaderWait<Extra: View>: View {
    let text: String, late: String?, problem: String?, retry: () -> Void
    @ViewBuilder var extra: Extra
    @State private var shown: String?

    init(text: String, late: String? = nil, problem: String?, retry: @escaping () -> Void, @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.text = text; self.late = late; self.problem = problem; self.retry = retry; self.extra = extra()
    }

    var body: some View {
        VStack(spacing: Space.m) {
            if let problem {
                Text(problem).type(.body).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                HStack(spacing: Space.s) { Button("Try Again", action: retry).buttonStyle(.quiet); extra }
            } else if let shown {
                Text(shown).type(.body, weight: .medium).foregroundStyle(Theme.secondary).shimmer().contentTransition(.opacity)
            }
        }
        .frame(maxWidth: 320).padding(Space.xl)
        .task {
            try? await Task.sleep(for: .milliseconds(300)); shown = text
            guard let late else { return }
            try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { withAnimation(Motion.fade) { shown = late } }
        }
    }
}
