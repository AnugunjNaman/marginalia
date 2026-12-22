import SwiftMath
import SwiftUI

/// Renders text containing inline/display LaTeX math, falling back to Unicode on parse failure.
public struct MathText: View {
    let source: String, style: TypeStyle, weight: Font.Weight?
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(_ source: String, style: TypeStyle = .reading, weight: Font.Weight? = nil) {
        self.source = source; self.style = style; self.weight = weight
    }

    public var body: some View {
        let segments = MathSegment.parse(source)
        // Slightly scale down regular-weight math inside bold titles.
        let size = style.pointSize(typeSize) * (weight == nil && style.isBold ? 0.92 : 1)
        let blocks = MathBlock.group(segments, size: size)
        Group {
            if blocks.count <= 1, case .line(let line)? = blocks.first ?? .line([]) {
                text(line, size: size)
            } else {
                VStack(alignment: .leading, spacing: size * 0.7) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        switch block {
                        case .line(let line): text(line, size: size)
                        case .display(let latex): display(latex, size: size)
                        }
                    }
                }
            }
        }
        .type(style, weight: weight)
        .modifier(SpokenMath(source: segments.contains { if case .text = $0 { false } else { true } } ? source : nil))
    }

    @ViewBuilder private func text(_ segments: [MathSegment], size: CGFloat) -> some View {
        let isTall = Self.mayBeTooTall(source.count, size: size)
        let (text, formulas) = joined(segments, size: size, asImages: isTall)
        if formulas.isEmpty || isTall { text } else {
            #if os(iOS)
            // Selectable text ignores TextRenderer on iOS and drops formulas; use a copy context menu instead.
            text.textRenderer(FormulaRenderer(formulas: formulas, reach: size)).textSelection(.disabled).modifier(CopyMenu(source: style == .title ? nil : source))
            #else
            text.textRenderer(FormulaRenderer(formulas: formulas, reach: size))
            #endif
        }
    }

    /// TextRenderer rasterizes into a single image and renders blank above 8192px; fall back to inline images for long/large text.
    nonisolated static func mayBeTooTall(_ characters: Int, size: CGFloat) -> Bool { CGFloat(characters) * size * size > 900_000 }

    private func joined(_ segments: [MathSegment], size: CGFloat, asImages: Bool) -> (Text, [MathGlyphs.Inline]) {
        var followsFormula = false, formulas: [MathGlyphs.Inline] = []
        let text = segments.reduce(Text(verbatim: "")) { result, segment in
            defer { if case .text = segment { followsFormula = false } else { followsFormula = true } }
            switch segment {
            case .text(let prose):
                // Word joiner prevents line breaks immediately after a formula (e.g. "$W$,").
                let joins = followsFormula && prose.first?.isWhitespace == false
                return Text("\(result)\(Text(Self.inlineMarkdown((joins ? "\u{2060}" : "") + prose)))")
            case .inline(let latex), .display(let latex): return Text("\(result)\(formula(latex, size: size, asImages: asImages, drawn: &formulas))")
            }
        }
        return (text, formulas)
    }

    /// Splits long formulas at binary relations so lines can wrap.
    private func formula(_ latex: String, size: CGFloat, asImages: Bool, drawn formulas: inout [MathGlyphs.Inline]) -> Text {
        func place(_ glyphs: MathGlyphs) -> Text { asImages ? glyphs.text : glyphs.gap }
        guard let whole = MathGlyphs.render(latex, size: size) else { return Text(LaTeXText.formula(latex, spoken: false)) }
        let pieces = whole.width > size * 11 ? LaTeXBreaks.split(latex) : [latex]
        let drawn = pieces.compactMap { MathGlyphs.render($0, size: size) }
        guard pieces.count > 1, drawn.count == pieces.count else { formulas.append(whole.inline); return place(whole) }
        formulas += drawn.map(\.inline)
        return drawn.dropFirst().reduce(place(drawn[0])) { Text("\($0) \(place($1))") }
    }

    @ViewBuilder private func display(_ latex: String, size: CGFloat) -> some View {
        if let glyphs = MathGlyphs.render(latex, size: size * 1.05, display: true) {
            ViewThatFits(in: .horizontal) {
                glyphs.image
                ScrollView(.horizontal) { glyphs.image }.scrollIndicators(.hidden)
            }
            .padding(.vertical, size * 0.2)
        } else {
            Text(LaTeXText.formula(latex, spoken: false))
        }
    }

    static func inlineMarkdown(_ source: String) -> AttributedString {
        let text = source.typographic
        guard text.contains(where: { "*_`[".contains($0) }) else { return AttributedString(text) }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

#if os(iOS)
private struct CopyMenu: ViewModifier {
    /// Nil for titles, which provide their own context menu.
    let source: String?
    func body(content: Content) -> some View {
        if let source { content.contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = LaTeXText.plain(source) } } } else { content }
    }
}
#endif

private struct SpokenMath: ViewModifier {
    /// Nil when there are no formulas, preserving default text accessibility.
    let source: String?
    func body(content: Content) -> some View {
        if let source { content.accessibilityElement(children: .ignore).accessibilityLabel(LaTeXText.spoken(source)).accessibilityAddTraits(.isStaticText) }
        else { content }
    }
}

private enum MathBlock {
    case line([MathSegment]), display(String)

    @MainActor static func group(_ segments: [MathSegment], size: CGFloat) -> [MathBlock] {
        var blocks: [MathBlock] = [], line: [MathSegment] = []
        func flush() {
            if case .text(let last)? = line.last { line[line.count - 1] = .text(String(last.reversed().drop(while: \.isWhitespace).reversed())) }
            if case .text(let first)? = line.first, !blocks.isEmpty { line[0] = .text(String(first.drop(while: \.isWhitespace))) }
            if line.contains(where: { $0 != .text("") }) { blocks.append(.line(line)) }
            line = []
        }
        for segment in segments {
            switch segment {
            case .display(let latex): flush(); blocks.append(.display(latex))
            case .inline(let latex) where latex.count > 40 && (MathGlyphs.render(latex, size: size)?.width ?? 0) > size * 20: flush(); blocks.append(.display(latex))
            case .text(let text):
                // Attach trailing punctuation to the preceding display formula.
                let mark = text.prefix { ",.;:)".contains($0) }
                if line.isEmpty, !mark.isEmpty, case .display(let latex)? = blocks.last { blocks[blocks.count - 1] = .display(latex + "\\text{\(mark)}"); line.append(.text(String(text.dropFirst(mark.count)))) }
                else { line.append(segment) }
            default: line.append(segment)
            }
        }
        if blocks.isEmpty { return [.line(line)] }
        flush()
        return blocks
    }
}

enum LaTeXBreaks {
    private static let relations: Set<String> = ["=", "<", ">", "\\approx", "\\leq", "\\le", "\\geq", "\\ge", "\\neq", "\\equiv", "\\sim", "\\propto", "\\to", "\\rightarrow", "\\Rightarrow", "\\mapsto", "\\in", "+", "-"]

    static func split(_ latex: String) -> [String] {
        // Don't split inside environments or paired \left...\right delimiters.
        if latex.contains("\\begin") || latex.contains("\\left") { return [latex] }
        var pieces: [String] = [], current = "", depth = 0, isInNorm = false, rest = latex[...], previous = ""
        while let c = rest.first {
            var token = String(c)
            if c == "\\" {
                let name = rest.dropFirst().prefix(while: \.isLetter)
                token = "\\" + (name.isEmpty ? String(rest.dropFirst().prefix(1)) : String(name))
            }
            if token == "\\|" || token == "|" { isInNorm.toggle() }
            if "{([".contains(c) { depth += 1 } else if "})]".contains(c) { depth -= 1 }
            let isBinary = !previous.isEmpty && !relations.contains(previous) && !"^_{([,".contains(previous)
            if depth == 0, !isInNorm, relations.contains(token), isBinary, !current.allSatisfy(\.isWhitespace) { pieces.append(current); current = "" }
            current += token
            rest = rest.dropFirst(token.count)
            if token != " " { previous = token }
        }
        if !current.allSatisfy(\.isWhitespace) { pieces.append(current) }
        return pieces.isEmpty ? [latex] : pieces
    }
}

/// Draws formulas into zero-descent placeholder runs so inline math doesn't alter line spacing.
private struct FormulaRenderer: TextRenderer {
    let formulas: [MathGlyphs.Inline], reach: CGFloat
    /// Vertical padding for tall formulas; horizontal must stay 0 or SwiftUI wraps lines early.
    var displayPadding: EdgeInsets { .init(top: reach, leading: 0, bottom: reach, trailing: 0) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        var next = 0
        for line in layout {
            for run in line {
                let place = run.typographicBounds
                // Placeholder images are the only runs with zero descent.
                guard place.descent == 0, next < formulas.count else { context.draw(run); continue }
                let formula = formulas[next]
                next += 1
                var image = context.resolve(formula.image)
                image.shading = .foreground
                context.draw(image, in: CGRect(x: place.origin.x, y: place.origin.y + formula.baseline - formula.size.height, width: formula.size.width, height: formula.size.height))
            }
        }
    }
}

@MainActor final class MathGlyphs {
    struct Inline: Sendable { let image: Image, size: CGSize, baseline: CGFloat }

    let image: Image
    let inline: Inline
    let gap: Text
    var width: CGFloat { inline.size.width }
    var text: Text { Text(image).baselineOffset(-inline.baseline) }

    private init(image: Image, inline: Inline, size: CGFloat) {
        self.image = image; self.inline = inline
        let extra = inline.size.height - inline.baseline - size * 1.25
        gap = Text(Image(size: CGSize(width: inline.size.width, height: extra > 0 ? size + extra : 1)) { _ in })
    }

    private static let cache: NSCache<NSString, Entry> = { let cache = NSCache<NSString, Entry>(); cache.countLimit = 600; return cache }()
    /// Caches failures as nil so invalid LaTeX is only parsed once.
    private final class Entry { let glyphs: MathGlyphs?; init(_ glyphs: MathGlyphs?) { self.glyphs = glyphs } }

    static func render(_ latex: String, size: CGFloat, display: Bool = false) -> MathGlyphs? {
        let key = "\(display ? "d" : "i")\(size)|\(latex)" as NSString
        if let entry = cache.object(forKey: key) { return entry.glyphs }
        let glyphs = draw(normalized(latex, display: display), size: size, display: display)
        cache.setObject(Entry(glyphs), forKey: key)
        return glyphs
    }

    private static func draw(_ latex: String, size: CGFloat, display: Bool) -> MathGlyphs? {
        // Compensate for Latin Modern's smaller x-height relative to the system font.
        let textSize = size, size = size * 1.1
        var renderer = MathImage(latex: latex, fontSize: size, textColor: .black, labelMode: display ? .display : .text, textAlignment: .left)
        // Right inset prevents italic glyphs from clipping past their advance width.
        renderer.contentInsets = .init(top: 1, left: 0.5, bottom: 1, right: size * 0.02)
        let (error, image, layout) = renderer.asImage()
        guard error == nil, let image, let layout, image.size.width > 1 else { return nil }
        let baseline = (image.size.height - max(layout.ascent + layout.descent, size / 2)) / 2 + layout.descent
        #if os(macOS)
        image.isTemplate = true
        let whole = Image(nsImage: image).renderingMode(.template)
        // TextRenderer requires CGImage-backed images rather than self-drawing NSImages.
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        guard let pixels = pixels(of: image, scale: scale) else { return nil }
        #else
        let whole = Image(uiImage: image).renderingMode(.template), scale = image.scale
        guard let pixels = image.cgImage else { return nil }
        #endif
        let inline = Inline(image: Image(decorative: pixels, scale: scale).renderingMode(.template), size: CGSize(width: CGFloat(pixels.width) / scale, height: CGFloat(pixels.height) / scale), baseline: baseline)
        return MathGlyphs(image: whole, inline: inline, size: textSize)
    }

    #if os(macOS)
    private static func pixels(of image: NSImage, scale: CGFloat) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int((image.size.width * scale).rounded(.up)), height: Int((image.size.height * scale).rounded(.up)), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: image.size))
        return context.makeImage()
    }
    #endif

    /// Maps unsupported LaTeX commands to SwiftMath equivalents.
    private static func normalized(_ latex: String, display: Bool) -> String {
        var latex = latex
        for (from, to) in [("\\boldsymbol", "\\mathbf"), ("\\bm", "\\mathbf"), ("\\dfrac", "\\frac"), ("\\tfrac", "\\frac"), ("\\lVert", "\\|"), ("\\rVert", "\\|"), ("\\lvert", "|"), ("\\rvert", "|"),
                           ("\\mathds", "\\mathbb"), ("\\operatorname*", "\\operatorname"), ("\\nonumber", ""), ("\\argmax", "\\operatorname{argmax}"), ("\\argmin", "\\operatorname{argmin}")] where latex.contains(from) {
            latex = latex.replacing(from, with: to)
        }
        // Keep inline operator limits beside the symbol to preserve line height.
        if !display { latex = latex.replacing(/\\(sum|prod|bigcup|bigcap)(?![a-zA-Z])(?!\s*\\(no)?limits)/) { "\\\($0.1)\\nolimits" } }
        return latex.replacing(/\\(label|tag)\{[^}]*\}/, with: "")
    }
}
