import CoreGraphics
import CoreText
import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaSources

@Suite final class FileTests {
    let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "marginalia-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "paper/sections"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func makePDF(_ name: String, _ pages: [[String]]) throws -> URL {
        let url = folder.appending(path: name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for (index, lines) in pages.enumerated() {
            context.beginPDFPage(nil)
            for (n, line) in lines.enumerated() {
                let font = CTFontCreateWithName("Times-Roman" as CFString, index == 0 && n == 0 ? 20 : 10, nil)
                let text = NSAttributedString(string: line, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 60, y: 730 - Double(n) * 16)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    @Test func pdf() async throws {
        let line = "This line of running text is about as wide as every other line in the paragraph"
        let pages = [
            ["A Careful Study of Small Things", "Abstract", line + " and repre-", "sentation matters for self-", "attention in every model we tried.", "1 Introduction", line, line + ".", "1"],
            ["Journal of Small Things", "We use self-attention everywhere and it works very well in all of the many cases", "that we have looked at so far.", line, "2"],
            ["Journal of Small Things", "2 Method", line, line + ".", "3"],
            ["Journal of Small Things", line, "References", "[1] A. Author. A first paper about things. 2020.", "[2] B. Author. A second paper that has a title so long that it needs", "two lines. 2021.", "[3] C. Author. A third paper. 2022.", "4"],
        ]
        let text = try await SourceReader().text(ofFile: try makePDF("study.pdf", pages))
        let md = text.markdown
        #expect(text.kind == .importedFile && text.metadata?.title == "A Careful Study of Small Things")
        #expect(md.hasPrefix("## Abstract"))
        #expect(md.contains("representation matters for self-attention in every model"))
        #expect(md.contains("\n\n## 1 Introduction\n\n") && md.contains("## 2 Method"))
        #expect(!md.contains("Journal of Small Things") && !md.contains("[1] A. Author"))
        #expect(text.bibliography.count == 3)
        #expect(text.bibliography[1] == "[2] B. Author. A second paper that has a title so long that it needs two lines. 2021.")
    }

    @Test func pdfWithoutText() async throws {
        for url in [try makePDF("scan.pdf", [[], [], []]), try write("broken.pdf", "%PDF-1.4 nothing here")] {
            let failure = await #expect(throws: AppFailure.self) { try await SourceReader().text(ofFile: url) }
            #expect(failure?.kind == .unreadable)
        }
    }

    @Test func linkedPDF() async throws {
        let line = "This line of running text is about as wide as every other line in the paragraph."
        let body = try Data(contentsOf: try makePDF("linked.pdf", [["The Linked Paper Title", line, line, line, line]]))
        let (reader, _) = reader(["https://example.com/p.pdf": .init(headers: ["Content-Type": "application/octet-stream"], body: body), "https://example.com/fake.pdf": .html("<p>Log in</p>")])
        let link = Link("https://example.com/p.pdf")!
        #expect(try await reader.metadata(for: link).title == "The Linked Paper Title")
        let text = try await reader.text(for: link)
        let file = try #require(text.pdf)
        #expect(text.kind == .pdfText && file.pathExtension == "pdf")
        #expect(try Data(contentsOf: file) == body)
        try FileManager.default.removeItem(at: file)
        let again = try await reader.pdf(for: link)
        #expect(try Data(contentsOf: again) == body)
        try FileManager.default.removeItem(at: again)
        let failure = await #expect(throws: AppFailure.self) { try await reader.pdf(for: Link("https://example.com/fake.pdf")!) }
        #expect(failure?.kind == .unreadable)
    }

    @Test func latexProject() async throws {
        _ = try write("secret.tex", "TOP SECRET")
        _ = try write("paper/sections/intro.tex", "\\section{Introduction}\nWe present \\method{}, which costs \\$5 and is 50\\% faster~\\cite{vaswani2017, other}. % a comment\nMore text.\n\n\\input{sections/deep}")
        _ = try write("paper/sections/deep.tex", "Deep text with $x^2$ and \\emph{style}. \\input{main}")
        _ = try write("paper/refs.bib", "@article{vaswani2017, title={Attention Is All You Need}, author={Vaswani, Ashish and Shazeer, Noam}, year=2017, journal=\"NeurIPS\"}\n@misc{unused, title={Never cited}}")
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "paper/link.tex"), withDestinationURL: folder.appending(path: "secret.tex"))
        let main = try write("paper/main.tex", """
        \\documentclass{article}
        \\usepackage{amsmath} % packages
        \\newcommand{\\method}{\\textsc{FooNet}\\xspace}
        \\title{A \\method{} Paper}
        \\author{Ada Example\\thanks{Funded.} \\and Bo Sample \\\\ University of Somewhere}
        \\begin{document}
        \\maketitle
        \\begin{abstract}We study things.\\end{abstract}
        % \\input{sections/never}
        \\input{sections/intro}
        \\input{../secret}
        \\input{link}
        \\input{/etc/hosts}
        \\section*{Method}\\label{sec:method}
        \\begin{align}
          a &= b \\label{eq:a} \\\\
          c &= d
        \\end{align}
        \\begin{itemize}
          \\item One
          \\item Two \\begin{enumerate}\\item Inner\\end{enumerate}
        \\end{itemize}
        \\begin{table}\\caption{Results}\\begin{tabular}{lc}\\toprule Model & Score \\\\ \\midrule \\method & \\textbf{9.1} \\\\ \\bottomrule\\end{tabular}\\end{table}
        \\bibliography{refs}
        \\end{document}
        """)
        let text = try await SourceReader().text(ofFile: main)
        let md = text.markdown
        #expect(text.metadata?.title == "A FooNet Paper")
        #expect(text.metadata?.authors == ["Ada Example", "Bo Sample"])
        #expect(text.metadata?.abstract == "We study things.")
        #expect(md.hasPrefix("## Abstract\n\nWe study things.\n\n## Introduction\n\nWe present FooNet, which costs \\$5 and is 50% faster [vaswani2017, other]. More text."))
        #expect(md.contains("Deep text with $x^2$ and *style*."))
        #expect(md.contains("## Method\n\n$$\\begin{aligned} a &= b \\\\ c &= d \\end{aligned}$$"))
        #expect(md.contains("- One\n- Two\n  1. Inner"))
        #expect(md.contains("Caption: Results\n\n| Model | Score |\n| --- | --- |\n| FooNet | 9.1 |"))
        for junk in ["SECRET", "comment", "amsmath", "localhost", "sec:method", "eq:a", "maketitle", "Never"] { #expect(!md.contains(junk), "\(junk)") }
        #expect(text.bibliography == ["Vaswani, Ashish; Shazeer, Noam (2017). Attention Is All You Need. NeurIPS. [vaswani2017]"])
    }

    @Test func bibliographyFile() async throws {
        let url = try write("refs.bib", """
        @string{nips = "NeurIPS"}
        % a comment with an @ sign
        @inproceedings{hu2022, author = {Hu, Edward J. and Shen, Yelong and others}, title = "{LoRA}: Low-Rank Adaptation", booktitle = nips # " 2022", year = {2022}, url={https://arxiv.org/abs/2106.09685}}
        @article{godel, author={Kurt G{\\"o}del}, title={On Undecidable Things}, journal={Monatshefte}, year=1931, doi={10.1007/x}}
        """)
        let text = try await SourceReader().text(ofFile: url)
        #expect(text.markdown == """
        - Hu, Edward J.; Shen, Yelong; et al. (2022). LoRA: Low-Rank Adaptation. NeurIPS 2022. https://arxiv.org/abs/2106.09685 [hu2022]
        - Kurt Gödel (1931). On Undecidable Things. Monatshefte. https://doi.org/10.1007/x [godel]
        """)
    }

    @Test func markdownAndText() async throws {
        let note = try await SourceReader().text(ofFile: try write("note.md", "---\ntitle: \"My note\"\ntags: [a]\n---\n\n# Heading\n\nBody"))
        #expect(note.metadata?.title == "My note" && note.markdown == "# Heading\n\nBody")
        #expect(try await SourceReader().text(ofFile: try write("plain.txt", "Just text")).metadata?.title == "plain")
        for (name, text) in [("empty.md", " \n"), ("picture.png", "x"), ("binary.txt", "a\0b")] {
            let url = try write(name, text)
            let failure = await #expect(throws: AppFailure.self) { try await SourceReader().text(ofFile: url) }
            #expect(failure?.kind == .unreadable)
        }
        let missing = await #expect(throws: AppFailure.self) { try await SourceReader().text(ofFile: folder.appending(path: "gone.md")) }
        #expect(missing?.kind == .notFound)
    }
}
