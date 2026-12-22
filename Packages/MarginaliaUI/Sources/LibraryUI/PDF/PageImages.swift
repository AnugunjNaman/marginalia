import CoreGraphics
import Foundation

/// Renders and caches PDF page thumbnails off the main thread using a separate CGPDFDocument.
actor PageImages {
    private let document: CGPDFDocument?, isDark: Bool
    private let cache = NSCache<NSNumber, CGImage>()

    init(url: URL, isDark: Bool) {
        document = CGPDFDocument(url as CFURL)
        self.isDark = isDark
        cache.countLimit = 80
    }

    func image(_ number: Int, width: CGFloat) -> CGImage? {
        if let image = cache.object(forKey: number as NSNumber) { return image }
        guard !Task.isCancelled, let page = document?.page(at: number) else { return nil }
        let box = page.getBoxRect(.cropBox), size = CGSize(width: width, height: (width * box.height / max(box.width, 1)).rounded())
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        let area = CGRect(origin: .zero, size: size)
        context.setFillColor(gray: 1, alpha: 1); context.fill(area)
        let content: (CGContext) -> Void = { $0.concatenate(page.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true)); $0.drawPDFPage(page) }
        if isDark { DarkInk.draw(in: context, content: content) } else { content(context) }
        guard let image = context.makeImage() else { return nil }
        cache.setObject(image, forKey: number as NSNumber)
        return image
    }
}

/// Computes a uniform ink bounding box across pages to crop white margins on narrow screens.
enum PageTrim {
    /// Returns nil if pages differ in size, are rotated, or have negligible margins.
    @concurrent static func bounds(of url: URL) async -> CGRect? {
        guard let document = CGPDFDocument(url as CFURL), (1...150).contains(document.numberOfPages), let first = document.page(at: 1) else { return nil }
        let box = first.getBoxRect(.cropBox)
        var ink = CGRect.null
        for number in 1...document.numberOfPages {
            guard !Task.isCancelled, let page = document.page(at: number), page.rotationAngle == 0, page.getBoxRect(.cropBox) == box, let found = inkBounds(page, box, isFirst: number == 1) else { return nil }
            ink = ink.union(found)
        }
        guard !ink.isNull else { return nil }
        let trimmed = ink.insetBy(dx: -12, dy: -14).intersection(box)
        return trimmed.width < box.width * 0.92 ? trimmed : nil
    }

    private static func inkBounds(_ page: CGPDFPage, _ box: CGRect, isFirst: Bool) -> CGRect? {
        let scale: CGFloat = 0.14, width = Int(box.width * scale), height = Int(box.height * scale)
        guard width > 8, height > 8, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale); context.translateBy(x: -box.minX, y: -box.minY)
        context.interpolationQuality = .low
        context.drawPDFPage(page)
        guard let data = context.data else { return nil }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var left = width, right = -1, top = height, bottom = -1
        // Skip the left strip on page 1 so the vertical arXiv stamp doesn't prevent margin trimming.
        let start = isFirst ? Int(Double(width) * 0.075) : 0
        for y in 0..<height { for x in start..<width where pixels[y * width + x] < 236 { left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y) } }
        guard right >= left else { return .null }
        return CGRect(x: box.minX + CGFloat(left) / scale, y: box.minY + CGFloat(height - 1 - bottom) / scale, width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale)
    }
}
