import Accelerate
import CoreGraphics
import PDFKit
import Synchronization

/// Renders content with hue-preserving luminance inversion via a single vImage matrix pass.
enum DarkInk {
    static func draw(in context: CGContext, photos: [CGRect] = [], content: (CGContext) -> Void) {
        let transform = context.ctm
        // Snap to integral device pixels to avoid resampling blur.
        let place = context.boundingBoxOfClipPath.applying(transform).integral
        let width = Int(place.width), height = Int(place.height)
        guard width > 0, height > 0, width <= 8192, height <= 8192, let plain = bitmap(width, height), let dark = bitmap(width, height),
              let from = plain.data, let to = dark.data else { content(context); return }
        plain.setFillColor(gray: 1, alpha: 1); plain.fill(CGRect(x: 0, y: 0, width: width, height: height))
        plain.translateBy(x: -place.minX, y: -place.minY); plain.concatenate(transform)
        plain.interpolationQuality = context.interpolationQuality
        content(plain)

        var source = vImage_Buffer(data: from, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: plain.bytesPerRow)
        var target = vImage_Buffer(data: to, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: dark.bytesPerRow)
        vImageMatrixMultiply_ARGB8888(&source, &target, matrix, divisor, nil, bias, vImage_Flags(kvImageNoFlags))
        guard let converted = dark.makeImage() else { return }
        context.saveGState()
        context.concatenate(transform.inverted())
        context.interpolationQuality = .none
        context.draw(converted, in: place)
        // Composite original photos back uninverted with slight dimming.
        let visible = photos.map { $0.applying(transform) }.filter(place.intersects)
        if !visible.isEmpty, let original = plain.makeImage() {
            context.clip(to: visible)
            context.draw(original, in: place)
            context.setFillColor(gray: 0, alpha: 0.12); context.fill(visible)
        }
        context.restoreGState()
    }

    static let paperColor = CGColor(srgbRed: paper[1], green: paper[2], blue: paper[3], alpha: 1)

    private static func bitmap(_ width: Int, _ height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    // output = paper + strength * (color + 1 - 2 * luma); avoids pure white/black contrast.
    private static let divisor: Int32 = 4096, strength = 0.82, paper = [0.0, 0.09, 0.09, 0.1], brightness = [0, 0.299, 0.587, 0.114]
    private static let matrix: [Int16] = (0..<4).flatMap { input in (0..<4).map { output in
        input == 0 || output == 0 ? 0 : Int16(((input == output ? 1 : 0) - 2 * brightness[input]) * strength * Double(divisor))
    } }
    private static let bias: [Int32] = paper.map { Int32(($0 + strength) * 255 * Double(divisor)) }
}

final class DarkPage: PDFPage {
    /// Cached per page; PDFKit draws on background threads.
    private let photos = Mutex<[CGRect]?>(nil)

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        let photos = photos.withLock { found in
            if let found { return found }
            let photos = rotation == 0 ? pageRef.map(PagePhotos.find) ?? [] : []
            found = photos
            return photos
        }
        // PDFKit translates the display box origin to (0, 0) before drawing (matters when cropped).
        let corner = bounds(for: box).origin
        DarkInk.draw(in: context, photos: photos.map { $0.offsetBy(dx: -corner.x, dy: -corner.y) }) { super.draw(with: box, to: $0) }
    }
}

final class PageStyle: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { DarkPage.self }
}

/// Detects photographic raster regions; skips white-background charts/diagrams so they invert with the page.
enum PagePhotos {
    static func find(on page: CGPDFPage) -> [CGRect] {
        let box = page.getBoxRect(.cropBox)
        return images(on: page).filter { rect in
            let visible = rect.intersection(box)
            return visible.width * visible.height > box.width * box.height * 0.008 && isPhoto(visible, on: page)
        }
    }

    private static func isPhoto(_ rect: CGRect, on page: CGPDFPage) -> Bool {
        let side = 40
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.scaleBy(x: CGFloat(side) / rect.width, y: CGFloat(side) / rect.height)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        context.interpolationQuality = .low
        context.drawPDFPage(page)
        guard let data = context.data else { return false }
        let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: side * side)
        // Low white share and >= 5 distinct tonal buckets distinguish photos from flat diagrams.
        var shades = [Int](repeating: 0, count: 16)
        for pixel in pixels { shades[Int(pixel) / 16] += 1 }
        return shades[15] < pixels.count * 3 / 10 && shades.filter { $0 > pixels.count / 40 }.count >= 5
    }

    private final class Finder {
        var transform = CGAffineTransform.identity, saved: [CGAffineTransform] = [], rects: [CGRect] = [], depth = 0
        let table: CGPDFOperatorTableRef
        init(table: CGPDFOperatorTableRef) { self.table = table }
    }

    private static func finder(_ info: UnsafeMutableRawPointer?) -> Finder { Unmanaged<Finder>.fromOpaque(info!).takeUnretainedValue() }

    static func images(on page: CGPDFPage) -> [CGRect] {
        guard let table = CGPDFOperatorTableCreate() else { return [] }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in let f = PagePhotos.finder(info); f.saved.append(f.transform) }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in let f = PagePhotos.finder(info); if let last = f.saved.popLast() { f.transform = last } }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            var n = [CGPDFReal](repeating: 0, count: 6)
            for i in (0..<6).reversed() where !CGPDFScannerPopNumber(scanner, &n[i]) { return }
            let f = PagePhotos.finder(info)
            f.transform = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(f.transform)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            let f = PagePhotos.finder(info), content = CGPDFScannerGetContentStream(scanner)
            var name: UnsafePointer<CChar>?, stream: CGPDFStreamRef?, kind: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name, let object = CGPDFContentStreamGetResource(content, "XObject", name),
                  CGPDFObjectGetValue(object, .stream, &stream), let stream, let facts = CGPDFStreamGetDictionary(stream),
                  CGPDFDictionaryGetName(facts, "Subtype", &kind), let kind else { return }
            switch String(cString: kind) {
            case "Image": f.rects.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(f.transform))
            case "Form" where f.depth < 6:
                var resources: CGPDFDictionaryRef?, matrix: CGPDFArrayRef?
                let before = f.transform, saved = f.saved
                if CGPDFDictionaryGetArray(facts, "Matrix", &matrix), let matrix {
                    var n = [CGPDFReal](repeating: 0, count: 6)
                    if (0..<6).allSatisfy({ CGPDFArrayGetNumber(matrix, $0, &n[$0]) }) { f.transform = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(f.transform) }
                }
                guard CGPDFDictionaryGetDictionary(facts, "Resources", &resources), let resources else { f.transform = before; return }
                let inner = CGPDFContentStreamCreateWithStream(stream, resources, content)
                f.depth += 1
                PagePhotos.scan(inner, f)
                f.depth -= 1; f.transform = before; f.saved = saved
                CGPDFContentStreamRelease(inner)
            default: break
            }
        }
        let found = Finder(table: table), content = CGPDFContentStreamCreateWithPage(page)
        scan(content, found)
        CGPDFContentStreamRelease(content)
        return found.rects
    }

    private static func scan(_ content: CGPDFContentStreamRef, _ finder: Finder) {
        let scanner = CGPDFScannerCreate(content, finder.table, Unmanaged.passUnretained(finder).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }
}
