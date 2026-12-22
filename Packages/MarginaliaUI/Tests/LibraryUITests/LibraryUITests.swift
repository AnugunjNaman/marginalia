import AppState
import Foundation
import MarginaliaCore
import PDFKit
import Testing
@testable import DesignSystem
@testable import LibraryUI

@Suite struct MathTests {
    @Test func splitsProseAndFormulas() {
        #expect(MathSegment.parse("learns $W + BA$, where") == [.text("learns "), .inline("W + BA"), .text(", where")])
        #expect(MathSegment.parse("so $$x = 1$$ holds") == [.text("so "), .display("x = 1"), .text(" holds")])
        #expect(MathSegment.parse(#"\(a\) and \[b\]"#) == [.inline("a"), .text(" and "), .display("b")])
    }

    @Test(arguments: ["costs $5 and $10 a month", "a lone $ sign", "$ x$", "ends with $", "$5", "US$20-US$30"])
    func leavesPricesAlone(_ text: String) { #expect(MathSegment.parse(text) == [.text(text)]) }

    @Test func plainText() {
        #expect(LaTeXText.plain(#"a $\Delta W = BA$ update"#) == "a ΔW = BA update")
        #expect(LaTeXText.plain(#"$W \in \mathbb{R}^{d \times k}$"#) == "W ∈ ℝ^(d × k)")
        #expect(LaTeXText.plain(#"$x_1^2$ and $\frac{a}{b}$"#) == "x₁² and a/b")
        #expect(LaTeXText.plain(#"$\mathrm{softmax}(QK^T/\sqrt{d_k})V$"#) == "softmax(QKᵀ/√(dₖ))V")
        #expect(LaTeXText.plain(#"$\sqrt{d}\log T$"#) == "√d log T")
        #expect(LaTeXText.plain(#"$r \leq \min(d, k)$"#) == "r ≤ min(d, k)")
        #expect(LaTeXText.plain("no maths here") == "no maths here")
    }

    @Test func spokenText() {
        #expect(LaTeXText.spoken(#"$\sqrt{d_k}$"#) == "square root of d sub k")
        #expect(LaTeXText.spoken(#"$x^2 \leq y$"#) == "x squared is at most y")
    }

    // Truncated formulas arrive during streaming.
    @Test(arguments: [#"$\frac{a}{$"#, #"$\sqrt$"#, "$^$", #"$\left($"#, #"$\begin{x}$"#, #"text $\"#, "$_{$", #"\("#])
    func survivesBrokenInput(_ text: String) { _ = LaTeXText.plain(text); _ = LaTeXText.spoken(text) }

    @Test func breaksLongFormulasAtRelations() {
        #expect(LaTeXBreaks.split("a = b + c") == ["a ", "= b ", "+ c"])
        #expect(LaTeXBreaks.split(#"f(x + y) = \frac{a+b}{c}"#) == ["f(x + y) ", #"= \frac{a+b}{c}"#])
        #expect(LaTeXBreaks.split(#"\| a - b \| + c"#) == [#"\| a - b \| "#, "+ c"])
        #expect(LaTeXBreaks.split("x^{-1}") == ["x^{-1}"])
        #expect(LaTeXBreaks.split("= -1") == ["= -1"])
    }

    @MainActor @Test func drawsFormulasAndFallsBack() {
        #expect((MathGlyphs.render(#"\mathrm{softmax}(QK^T/\sqrt{d_k})V"#, size: 15)?.width ?? 0) > 60)
        #expect(MathGlyphs.render(#"\notacommand{x}"#, size: 15) == nil)
    }
}

@Suite struct TypographyTests {
    @Test func curlsQuotesButNotCode() {
        #expect("the model's \"solution strategy\" (\"x\")".typographic == "the model’s “solution strategy” (“x”)")
        #expect("run `it's`".typographic == "run `it's`")
    }

    @Test func keepsCompoundsTogether() {
        #expect("Zero-Shot".keepingCompounds == "Zero-\u{2060}Shot")
        #expect("a - b".keepingCompounds == "a - b")
    }

    // Rendered math views clip above 8192 px, so tall paragraphs must take the fallback path.
    @MainActor @Test func tallParagraphsKeepTheirFormulasInTheText() {
        #expect(!MathText.mayBeTooTall(900, size: 17))
        #expect(MathText.mayBeTooTall(900, size: 53))
        #expect(MathText.mayBeTooTall(4000, size: 17))
    }

    @Test func pageColumnsFillTheWidth() {
        let page = Page.columns(in: 668, hasMargin: true)
        #expect(page.x + page.column + Page.gutter + page.margin <= 668 && page.margin >= 204)
        #expect(Page.columns(in: 340, hasMargin: false) == .init(x: 0, column: 340, margin: 0))
        #expect(Page.columns(in: 2000, hasMargin: false).column == Space.measure)
    }
}

@Suite struct DetailTests {
    @Test func linksEachItemOnce() {
        #expect(UseSection.firstMentions([["a", "b"], ["a"], ["b", "c"]]) == [["a", "b"], [], ["c"]])
    }

    @Test func footnotes() {
        #expect(MarkdownBlock.parse("Shown[^12] here.\n\n[^12]: See the code.") == [.paragraph("Shown¹² here."), .footnote("See the code.", marker: "12")])
    }
}

@Suite struct CitationTests {
    @Test func arxivPaper() {
        let date = DateComponents(calendar: .init(identifier: .gregorian), year: 2021, month: 6, day: 17).date
        let item = Item(id: "arxiv-2106.09685", category: .arxiv, url: URL(string: "https://arxiv.org/abs/2106.09685"), title: "LoRA: Low-Rank Adaptation", authors: ["Edward J. Hu", "Ludwig van Beethoven"],
                        publishedAt: date, arxiv: ArxivInfo(id: "2106.09685", primaryCategory: "cs.CL"))
        #expect(Citation.bibTeX(item) == """
        @misc{hu2021lora,
          title         = {{LoRA: Low-Rank Adaptation}},
          author        = {Hu, Edward J. and van Beethoven, Ludwig},
          year          = {2021},
          eprint        = {2106.09685},
          archivePrefix = {arXiv},
          primaryClass  = {cs.CL},
          url           = {https://arxiv.org/abs/2106.09685}
        }
        """)
    }

    @Test func keysAreSafe() {
        #expect(Citation.key(authors: ["Sofía Núñez"], year: 2024, title: "On the Edge: \"R&D\"") == "nunez2024edge")
        #expect(Citation.key(authors: [], year: nil, title: "") == "item")
    }

    @Test func escapesPlainTitlesOnly() {
        #expect(Citation.bibTeX(Item(id: "b", category: .blogs, title: "R&D at 100%")).contains(#"R\&D at 100\%"#))
        #expect(Citation.bibTeX(Item(id: "b", category: .blogs, title: "$x_1$ & co")).contains("$x_1$ & co"))
    }
}

@Suite struct BibFileTests {
    private func paper(_ id: String, _ title: String, _ authors: [String], stage: StageState.Status = .done, day: Double = 0) -> ItemDetail {
        ItemDetail(item: Item(id: id, category: .arxiv, url: URL(string: "https://arxiv.org/abs/" + id), title: title, authors: authors,
                              publishedAt: authors.isEmpty ? nil : Date(timeIntervalSince1970: 1_623_900_000 + day * 86_400), arxiv: ArxivInfo(id: id, primaryCategory: "cs.CL"), stages: [.metadata: .init(stage)]))
    }

    @Test func sortsAndKeepsKeysApart() {
        let file = Citation.file([paper("3", "Zebra", ["Ann Zed"]), paper("2", "LoRA Again", ["Edward Hu"]), paper("1", "LoRA", ["Edward Hu"]), paper("4", "LoRA Once More", ["Edward Hu"])])
        #expect(file.count == 4)
        #expect(file.text.matches(of: /@misc\{([^,]+),/).map { String($0.1) } == ["hu2021lora", "hu2021lorab", "hu2021lorac", "zed2021zebra"])
        #expect(file.text.hasSuffix("}\n") && file.text.contains("}\n\n@misc{"))
    }

    @Test func leavesOutWhatHasNotBeenRead() {
        let file = Citation.file([paper("1", "LoRA", ["Edward Hu"]), paper("2501.1", "arXiv 2501.1", [], stage: .failed), ItemDetail(item: Item(id: "i", category: .ideas, title: "An idea"))])
        #expect(file.count == 1 && !file.text.contains("2501.1"))
        #expect(Citation.file([]).text.isEmpty)
        // Failed re-fetch still keeps previously fetched metadata.
        #expect(Citation.file([paper("1", "LoRA", ["Edward Hu"], stage: .failed)]).count == 1)
    }

    @Test func oneOddTitleCannotBreakTheFile() {
        let file = Citation.file([paper("1", "Sets {a, b", ["Edward Hu"]), paper("2", "Closing } first", ["Ann Zed"]), paper("3", "Fine {BERT}", ["Research and Development Team"])]).text
        #expect(file.count { $0 == "{" } == file.count { $0 == "}" })
        #expect(file.contains("{{Fine {BERT}}}") && file.contains("{{Research and Development Team}}"))
    }

    // Optional export for external LaTeX testing: MARGINALIA_BIB=/path/file.bib swift test
    @Test func writesASampleFile() async throws {
        let backend = SampleBackend()
        var details: [ItemDetail] = []
        for row in try await backend.rows(.all) where row.canBeCited { if let detail = try await backend.detail(row.id) { details.append(detail) } }
        details += [paper("9", "Sets {a, b & 100% of c_d #1", ["Sofía Núñez", "Research and Development Team"]), paper("8", "LoRA Again", ["Edward J. Hu"])]
        let file = Citation.file(details)
        #expect(file.count >= 8)
        if let path = ProcessInfo.processInfo.environment["MARGINALIA_BIB"] { try file.text.write(toFile: path, atomically: true, encoding: .utf8) }
    }
}

@MainActor @Suite struct PickingTests {
    private func loaded(_ filter: LibraryFilter = .category(.arxiv)) async throws -> AppModel {
        let model = AppModel(backend: SampleBackend())
        model.filter = filter; model.start()
        for _ in 0..<200 where model.rowsFilter != filter { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.rowsFilter == filter && model.rows.count > 2)
        return model
    }

    @Test func ticksOneRowOrARun() async throws {
        let model = try await loaded(), ids = model.rows.map(\.id)
        model.selection = ids[0]
        model.startPicking()
        #expect(model.picked == [ids[0]], "the open item comes along")
        model.pick(ids[2], throughRun: true)
        #expect(model.picked == Set(ids[0...2]))
        model.pick(ids[1])
        #expect(model.picked == [ids[0], ids[2]])
        model.stopPicking()
        #expect(model.picked == nil)
    }

    @Test func ticksStayWhenTheListChanges() async throws {
        let model = try await loaded(), first = model.rows[0].id
        model.pick(first)
        model.filter = .category(.blogs)
        for _ in 0..<200 where model.rowsFilter != model.filter { try await Task.sleep(for: .milliseconds(10)) }
        model.pickAll(true)
        #expect(model.hasPickedAll && model.picked == Set(model.rows.map(\.id) + [first]))
        model.pickAll(false)
        #expect(model.picked == [first], "other lists keep their ticks")
    }

    @Test func ideasAndFilesCannotBeTicked() async throws {
        let model = try await loaded(.all)
        for row in model.rows where !row.canBeCited { model.pick(row.id) }
        #expect(model.picked == [])
        model.pickAll(true)
        #expect(model.hasPickedAll && model.picked == Set(model.rows.filter(\.canBeCited).map(\.id)))
        let gone = try #require(model.picked?.first)
        model.delete(gone)
        #expect(model.picked?.contains(gone) == false)
    }
}

@Suite struct ListTests {
    @Test func groupsByTime() {
        let calendar = Calendar(identifier: .gregorian), now = DateComponents(calendar: calendar, year: 2026, month: 12, day: 22, hour: 9).date!
        let rows = [1.0, 8, 10, 100, 150, 200].map { ItemRow(id: "\($0)", category: .arxiv, title: "", addedAt: now.addingTimeInterval(-$0 * 3600)) }
        let sections = RowSection.group(rows, now: now, calendar: calendar)
        #expect(sections.map(\.period) == [.today, .week, .earlier])
        #expect(sections.map(\.rows.count) == [2, 3, 1])
        #expect(RowSection.group([], now: now).isEmpty)
    }

    @Test func markdownBlocks() {
        let blocks = MarkdownBlock.parse("# Title\n\nOne\ntwo\n\n- a\n1. b\n> q\n\n$$\nx = 1\n\ny\n$$\n\n```\ncode\n\nmore\n```\n| a | b |\n| 1 | 2 |")
        #expect(blocks == [.heading(1, "Title"), .paragraph("One two"), .bullet("a", marker: nil), .bullet("b", marker: "1."), .quote("q"),
                           .paragraph("$$ x = 1 y $$"), .code("code\n\nmore"), .code("| a | b |\n| 1 | 2 |")])
    }

    @MainActor @Test func excerptStartsNearTheMatch() {
        let text = String(SearchRow.excerpt(String(repeating: "padding ", count: 20) + "the **match** here").characters)
        #expect(text.hasPrefix("…") && text.contains("match here") && text.count < 60)
        #expect(String(SearchRow.excerpt("**adap**ters forget").characters) == "adapters forget")
    }
}

private func samplePDF(pages: Int = 1, stamp: Bool = false) throws -> Data {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 600, height: 800)
    let pdf = try #require(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
    let noise = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let pixels = try #require(noise.data).assumingMemoryBound(to: UInt8.self)
    // Non-white blue noise image to exercise photo detection.
    for i in 0..<64 * 64 { pixels[i * 4] = UInt8(i % 90); pixels[i * 4 + 1] = UInt8(i / 26); pixels[i * 4 + 2] = UInt8(80 + (i * 7) % 150) }
    for page in 0..<pages {
        pdf.beginPDFPage(nil)
        if stamp, page == 0 { pdf.fill(CGRect(x: 14, y: 300, width: 16, height: 200)) }
        pdf.setFillColor(gray: 0, alpha: 1); pdf.fill(CGRect(x: 100, y: 600, width: 100, height: 100))
        pdf.setFillColor(red: 0.7, green: 0.1, blue: 0.1, alpha: 1); pdf.fill(CGRect(x: 250, y: 600, width: 100, height: 100))
        pdf.draw(noise.makeImage()!, in: CGRect(x: 100, y: 200, width: 400, height: 300))
        pdf.endPDFPage()
    }
    pdf.closePDF()
    return data as Data
}

@Suite struct PDFTests {
    private func colors(at points: [CGPoint], crop: CGRect? = nil) throws -> [(r: Int, g: Int, b: Int)] {
        let style = PageStyle(), document = try #require(PDFDocument(data: samplePDF()))
        document.delegate = style
        let page = try #require(document.page(at: 0) as? DarkPage)
        if let crop { page.setBounds(crop, for: .cropBox) }
        let box = page.bounds(for: .cropBox), width = Int(box.width / 2), height = Int(box.height / 2)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: 0.5, y: 0.5)
        page.draw(with: .cropBox, to: context)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return points.map { let i = (height - 1 - Int(($0.y - box.minY) / 2)) * width * 4 + Int(($0.x - box.minX) / 2) * 4; return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2])) }
    }

    @Test(arguments: [nil, CGRect(x: 60, y: 150, width: 480, height: 600)]) func darkPages(crop: CGRect?) throws {
        let found = try colors(at: [CGPoint(x: 400, y: 560), CGPoint(x: 150, y: 650), CGPoint(x: 300, y: 650), CGPoint(x: 300, y: 350), CGPoint(x: 110, y: 210), CGPoint(x: 490, y: 490)], crop: crop)
        let (paper, ink, red) = (found[0], found[1], found[2])
        #expect(paper.r < 40 && paper.g < 40 && paper.b < 40)
        #expect(ink.r > 200 && ink.g > 200 && ink.b > 200)
        #expect(red.r > 150 && red.r > red.g + 50 && red.r > red.b + 50)
        // Photo regions retain original colors across interior and corners regardless of crop.
        for photo in found[3...] { #expect(photo.b > photo.r && photo.r < 100) }
    }

    @Test func findsPhotosOnly() throws {
        let document = try #require(CGPDFDocument(CGDataProvider(data: samplePDF() as CFData)!)), page = try #require(document.page(at: 1))
        #expect(PagePhotos.find(on: page) == [CGRect(x: 100, y: 200, width: 400, height: 300)])
    }

    @Test func trimsMarginsButNotContent() async throws {
        let url = URL.temporaryDirectory.appending(path: "trim-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try samplePDF(pages: 3, stamp: true).write(to: url)
        let trim = try #require(await PageTrim.bounds(of: url))
        // Page 1 left-edge stamp is excluded; main content bounds are preserved.
        #expect(trim.minX > 70 && trim.minX <= 100 && trim.maxX >= 500 && trim.maxX < 540)
        #expect(trim.minY <= 200 && trim.maxY >= 700)
        #expect(await PageTrim.bounds(of: URL(filePath: "/nowhere.pdf")) == nil)
    }

    @Test func hidesLinkBoxesAndKeepsLinks() throws {
        let document = try #require(PDFDocument(data: samplePDF())), page = try #require(document.page(at: 0))
        let link = PDFAnnotation(bounds: CGRect(x: 100, y: 100, width: 50, height: 12), forType: .link, withProperties: nil), box = PDFBorder()
        box.lineWidth = 1; link.border = box; link.color = .red; link.url = URL(string: "https://arxiv.org")
        page.addAnnotation(link)
        document.hideLinkBoxes()
        let found = try #require(page.annotations.first { $0.type == "Link" })
        #expect(found.border?.lineWidth == 0)
        #expect(found.url?.host() == "arxiv.org")
    }

    @Test func selectedTextReadsAsSentences() {
        #expect(PDFSession.cleaned("We propose a trans-\nformer that is\nself-attentive.\n") == "We propose a transformer that is self-attentive.")
        #expect(PDFSession.cleaned("GPT-\n3 and  BERT") == "GPT- 3 and BERT")
    }

    @Test func remembersPlaces() throws {
        let name = "places-\(UUID())", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(ReadingPlaces.place(for: "a", in: defaults) == nil)
        for i in 0..<405 { ReadingPlaces.save(.init(page: i, y: 12.5), for: "item-\(i)", in: defaults) }
        #expect(ReadingPlaces.place(for: "item-404", in: defaults) == .init(page: 404, y: 12.5))
        #expect(ReadingPlaces.place(for: "item-0", in: defaults) == nil)
    }

    @MainActor @Test func closingReleasesTheDocument() async throws {
        weak var closed: PDFDocument?
        weak var gone: ReaderPDFView?
        do {
            let session = PDFSession(itemID: "test"), view = ReaderPDFView(frame: CGRect(x: 0, y: 0, width: 400, height: 500))
            let document = try #require(PDFDocument(data: samplePDF(pages: 3)))
            view.prepare(); session.attach(view)
            view.paper = DarkInk.paperColor
            view.document = document
            view.documentReplaced(); session.documentChanged()
            #expect(session.pageCount == 3 && PDFSession.current === session)
            closed = document; gone = view
            session.close()
            #expect(PDFSession.current == nil && view.document == nil)
        }
        // PDFKit releases page references asynchronously on internal queues.
        for _ in 0..<100 where closed != nil || gone != nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(closed == nil)
        #expect(gone == nil)
    }
}
