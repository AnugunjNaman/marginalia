#if DEBUG
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MarginaliaCore
import UniformTypeIdentifiers

/// Synthetic files and text for `SampleBackend`.
extension SampleBackend {
    static let sampleText = """
    ## Abstract

    \(paperAbstract)

    ## 1 Introduction

    This text is a stand-in for the source, written for previews. It explains low-rank adapters: a small set of weights that is trained beside a large model, while the model itself stays as it is. What has to change for a new task is often simpler than the model, so it fits in a few *thin* matrices.

    - Changing tasks means loading another adapter, not another model.
    - Once merged into the weights, an adapter adds no time to an answer.

    ### 1.1 Method

    Start from a weight matrix $W_0 \\in \\mathbb{R}^{d \\times k}$. Its change $\\Delta W = BA$ is the product of two thin matrices, $B \\in \\mathbb{R}^{d \\times r}$ and $A \\in \\mathbb{R}^{r \\times k}$, with a rank $r \\leq \\min(d, k)$. A layer then computes

    $$h = W_0 x + \\Delta W x = W_0 x + B A x$$

    The change is scaled by $\\frac{\\alpha}{r}$ with a fixed $\\alpha$, and both factors are trained together:

    $$\\min_{A, B} \\sum_{i=1}^{n} \\mathcal{L}\\left(f(x_i; W_0 + BA), y_i\\right)$$

    > The sample text above is shortened for previews.

    1. Freeze the large model.
    2. Train $A$ and $B$ on the new task.

    | Method | Trainable parameters |
    | Everything | 65,000M |
    | Adapter | 250M |

    ## 2 Results

    \(paperAbstract) Prices such as $5 and $10 stay as they are.
    """

    /// Optional folder of real PDFs named by arXiv ID (`--sample-files`).
    nonisolated(unsafe) public static var filesFolder: URL?

    static func realPapers(besides known: Set<ItemID>) -> [ItemDetail] {
        let files = filesFolder.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        return files.filter { $0.pathExtension == "pdf" && !known.contains("arxiv-" + $0.deletingPathExtension().lastPathComponent) }.map { file in
            let name = file.deletingPathExtension().lastPathComponent
            return ItemDetail(item: Item(id: "arxiv-" + name, category: .arxiv, url: URL(string: "https://arxiv.org/abs/" + name), title: "Paper " + name, addedAt: .now.addingTimeInterval(-700_000),
                                         attachments: [.init(kind: .pdf, fileName: name + ".pdf", bytes: 0)], stages: [.summary: .init(.done)], sourceKind: .pdfText))
        }
    }

    static func sampleFile(_ name: String, for id: ItemID = "") throws -> URL {
        if let filesFolder, name.hasSuffix(".pdf") {
            let real = filesFolder.appending(path: id.replacing("arxiv-", with: "") + ".pdf")
            if FileManager.default.fileExists(atPath: real.path) { return real }
        }
        let folder = URL.temporaryDirectory.appending(path: "MarginaliaSamples")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        switch url.pathExtension {
        case "pdf": drawPDF(url)
        case "png": drawImage(url, hue: name.contains("2") ? 0.08 : 0.55)
        default: throw AppFailure(.notFound, "This sample item doesn't have that file.")
        }
        return url
    }

    private static func drawPDF(_ url: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
        for page in 1...3 {
            context.beginPDFPage(nil)
            func draw(_ text: String, _ rect: CGRect, size: CGFloat, bold: Bool = false) {
                let font = CTFontCreateWithName((bold ? "Times-Bold" : "Times-Roman") as CFString, size, nil)
                let string = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
                let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(string), CFRange(), CGPath(rect: rect, transform: nil), nil)
                CTFrameDraw(frame, context)
            }
            if page == 1 {
                draw("QLoRA: Efficient Finetuning of Quantized LLMs", CGRect(x: 72, y: 640, width: 468, height: 60), size: 18, bold: true)
                draw("Sample page for previews", CGRect(x: 72, y: 610, width: 468, height: 24), size: 11)
            }
            for column in 0..<2 {
                draw(String(repeating: paperAbstract + "\n\n", count: 4), CGRect(x: 72 + CGFloat(column) * 240, y: 250, width: 228, height: page == 1 ? 340 : 470), size: 10)
            }
            // Colored bars for testing dark-mode rendering.
            for (i, height) in [40.0, 75, 60, 110, 95, 130].enumerated() {
                context.setFillColor(i.isMultiple(of: 2) ? CGColor(red: 0.8, green: 0.2, blue: 0.15, alpha: 1) : CGColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1))
                context.fill(CGRect(x: 110 + Double(i) * 66, y: 90, width: 40, height: height))
            }
            context.endPDFPage()
        }
        context.closePDF()
    }

    private static func drawImage(_ url: URL, hue: Double) {
        let width = 1200, height = 760
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 0.97, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (line, slope) in [0.9, 0.35].enumerated() {
            let path = CGMutablePath()
            for step in 0...100 {
                let x = Double(step) / 100, y = (1 - exp(-x * 4 * slope)) * 0.78 + sin(x * 21) * 0.012
                let point = CGPoint(x: 90 + x * 1020, y: 90 + y * 600)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.setStrokeColor(line == 0 ? CGColor(red: hue < 0.3 ? 0.75 : 0.05, green: 0.4, blue: hue < 0.3 ? 0.1 : 0.7, alpha: 1) : CGColor(gray: 0.55, alpha: 1))
            context.setLineWidth(9); context.setLineCap(.round); context.setLineJoin(.round); context.addPath(path); context.strokePath()
        }
        context.setStrokeColor(CGColor(gray: 0.2, alpha: 1)); context.setLineWidth(3)
        context.strokeLineSegments(between: [CGPoint(x: 90, y: 90), CGPoint(x: 90, y: 700), CGPoint(x: 90, y: 90), CGPoint(x: 1110, y: 90)])
        guard let image = context.makeImage(), let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil); CGImageDestinationFinalize(destination)
    }
}
#endif
