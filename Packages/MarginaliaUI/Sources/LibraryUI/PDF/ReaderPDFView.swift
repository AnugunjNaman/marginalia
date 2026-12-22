import DesignSystem
import PDFKit
import SwiftUI

final class ReaderPDFView: PDFView {
    var addToNotes: (() -> Void)?
    /// True during programmatic jumps (e.g. restoring position) so history changes are ignored.
    private(set) var isMovingItself = false
    /// Undrawn page background color; nil keeps PDFKit's default white.
    var paper: CGColor? { didSet { if paper != oldValue { watchPages(); tintUndrawnPages(); updateMarks() } } }
    private var watcher: CFRunLoopObserver?
    private var overlays: [ObjectIdentifier: PageMarks] = [:]
    private var match: (selection: PDFSelection, page: PDFPage)?
    private var fittedWidth: CGFloat = 0
    private var fit: CGFloat = 1

    func prepare() {
        NotificationCenter.default.addObserver(self, selector: #selector(updateMarks), name: .PDFViewSelectionChanged, object: self)
        pageOverlayViewProvider = self
        #if os(macOS)
        // Disable undocumented PDFKit form/document analysis that runs expensive OCR per page (~100 MB, 1 core).
        for name in ["FormDetectionEnabled", "DocumentAnalysisEnabled"] where responds(to: NSSelectorFromString("set\(name):")) {
            setValue(false, forKey: name.prefix(1).lowercased() + name.dropFirst())
        }
        #endif
        displayMode = .singlePageContinuous
        displaysPageBreaks = true
        #if os(macOS)
        pageBreakMargins = .init(top: 8, left: 12, bottom: 8, right: 12)
        backgroundColor = NSColor(Theme.tray)
        #else
        pageBreakMargins = .init(top: 5, left: 0, bottom: 5, right: 0)
        backgroundColor = UIColor(Theme.tray)
        let zoom = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        zoom.numberOfTapsRequired = 2
        for other in gestureRecognizers ?? [] { if let tap = other as? UITapGestureRecognizer, tap.numberOfTapsRequired == 2 { tap.isEnabled = false } }
        addGestureRecognizer(zoom)
        #endif
    }

    /// Runs before Core Animation's commit (order 2,000,000) to hide PDFKit's white placeholder layers before they paint.
    private func watchPages() {
        if let watcher { CFRunLoopRemoveObserver(CFRunLoopGetMain(), watcher, .commonModes) }
        watcher = nil
        guard paper != nil else { return }
        let new = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true, 1_999_000) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.tintUndrawnPages() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), new, .commonModes)
        watcher = new
    }

    func close() { paper = nil; clearMarker(); document = nil }

    private func tintUndrawnPages() {
        guard paper != nil else { return }
        // Force layout first so newly instantiated page views exist before tinting.
        #if os(macOS)
        layoutSubtreeIfNeeded()
        #else
        layoutIfNeeded()
        #endif
        documentView?.subviews.forEach(tint)
    }

    /// Hides PDFKit's white placeholder sublayer so undrawn pages don't flash white in dark mode.
    fileprivate func tint(_ page: PlatformView) {
        guard let paper, let outer = page.layer as CALayer? else { return }
        // Placeholder layer is 1 level deep on macOS, 2 levels deep on iOS.
        for layer in [outer] + (outer.sublayers ?? []) {
            for sheet in layer.sublayers ?? [] where !sheet.isHidden {
                guard let color = sheet.backgroundColor, color.alpha == 1, color.components?.dropLast().allSatisfy({ $0 > 0.98 }) == true else { continue }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                sheet.isHidden = true
                layer.backgroundColor = paper
                CATransaction.commit()
            }
        }
    }

    /// Custom overlays for selection and active match since PDFKit's multiply blend is invisible on dark pages.
    @objc private func updateMarks() {
        let lines = paper == nil ? [] : currentSelection?.selectionsByLine() ?? []
        for marks in overlays.values {
            guard let page = marks.page else { continue }
            marks.show(selection: lines.prefix(600).filter { $0.pages.contains(page) }.map { $0.bounds(for: page) }, match: match?.page === page ? match?.selection.bounds(for: page) : nil)
        }
    }

    func fitWidth() { autoScales = true; fittedWidth = 0; widthMayHaveChanged() }

    /// Preserves relative zoom across resizes; snaps back to auto-scale when near fit-width.
    private func widthMayHaveChanged() {
        guard document != nil, bounds.width > 0, bounds.width != fittedWidth else { return }
        let place = fittedWidth > 0 ? currentDestination : nil, zoom = fit > 0 && !autoScales ? scaleFactor / fit : 1
        fittedWidth = bounds.width
        fit = scaleFactorForSizeToFit
        guard fit > 0 else { return }
        #if os(macOS)
        minScaleFactor = fit * 0.35
        #else
        minScaleFactor = fit
        #endif
        maxScaleFactor = max(fit * 6, 5)
        if abs(zoom - 1) < 0.02 { autoScales = true } else { scaleFactor = fit * zoom }
        if let place { restore(place) }
    }

    func restore(_ place: PDFDestination) { isMovingItself = true; go(to: place); isMovingItself = false }

    func documentReplaced() { fittedWidth = 0; autoScales = true; widthMayHaveChanged() }

    func reveal(_ selection: PDFSelection) {
        guard let page = selection.pages.first else { return }
        let line = selection.bounds(for: page)
        go(to: line.insetBy(dx: -20, dy: -bounds.height / max(scaleFactor, 0.1) * 0.3), on: page)
        match = (selection, page)
        updateMarks()
    }

    func clearMarker() { match = nil; updateMarks() }

    // MARK: - Column Zoom

    private func column(at point: CGPoint, on page: PDFPage) -> CGRect? {
        let box = page.bounds(for: displayBox)
        var column: CGRect?
        for offset in stride(from: -90.0, through: 90, by: 15) {
            guard let line = page.selectionForLine(at: CGPoint(x: point.x, y: point.y + offset))?.bounds(for: page), line.width > 40, line.minX <= point.x + 8, line.maxX >= point.x - 8 else { continue }
            column = column?.union(line) ?? line
        }
        return column.flatMap { $0.width < box.width * 0.96 ? $0 : nil }
    }

    func toggleColumnZoom(at place: CGPoint) {
        guard fit > 0, let page = page(for: place, nearest: true) else { return }
        if scaleFactor > fit * 1.12 { zoom(to: fit, centeredOn: place, on: page, leading: nil); return }
        let point = convert(place, to: page), column = column(at: point, on: page)
        let target = column.map { bounds.width / ($0.width + 16) } ?? fit * 2
        zoom(to: min(max(target, fit * 1.3), maxScaleFactor), centeredOn: place, on: page, leading: column.map { $0.minX - 8 })
    }

    #if os(macOS)
    override func layout() { super.layout(); widthMayHaveChanged() }
    override func smartMagnify(with event: NSEvent) { toggleColumnZoom(at: convert(event.locationInWindow, from: nil)) }

    private func zoom(to scale: CGFloat, centeredOn place: CGPoint, on page: PDFPage, leading: CGFloat?) {
        let point = convert(place, to: page)
        scaleFactor = scale
        let visible = bounds.height / scale
        go(to: CGRect(x: leading ?? point.x - bounds.width / scale / 2, y: point.y - visible / 2, width: bounds.width / scale, height: visible), on: page)
        if abs(scale - fit) < 0.01 { autoScales = true }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        if currentSelection?.string?.isEmpty == false, let menu {
            let item = NSMenuItem(title: "Add to Notes", action: #selector(addSelectionToNotes), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: min(1, menu.items.count))
        }
        return menu
    }
    #else
    override func layoutSubviews() { super.layoutSubviews(); widthMayHaveChanged() }
    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) { toggleColumnZoom(at: tap.location(in: self)) }

    private func zoom(to scale: CGFloat, centeredOn place: CGPoint, on page: PDFPage, leading: CGFloat?) {
        guard let scroller = subviews.lazy.compactMap({ $0 as? UIScrollView }).first, let content = documentView else { scaleFactor = scale; return }
        let isFit = abs(scale - fit) < 0.01
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale), point = convert(place, to: page)
        let area = CGRect(x: leading ?? point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
        scroller.zoom(to: convert(convert(area, from: page), to: content), animated: !UIAccessibility.isReduceMotionEnabled)
        if isFit { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.autoScales = true } }
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        let add = UIAction(title: "Add to Notes", image: UIImage(systemName: "text.badge.plus")) { [weak self] _ in self?.addToNotes?() }
        builder.insertSibling(UIMenu(options: .displayInline, children: [add]), afterMenu: .standardEdit)
    }
    #endif

    @objc private func addSelectionToNotes() { addToNotes?() }
}

extension ReaderPDFView: @preconcurrency PDFPageOverlayViewProvider {
    #if os(macOS)
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? { overlay(for: page) }
    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlayView: NSView, for page: PDFPage) { overlays[ObjectIdentifier(page)] = nil }
    #else
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? { overlay(for: page) }
    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) { overlays[ObjectIdentifier(page)] = nil }
    #endif

    private func overlay(for page: PDFPage) -> PageMarks {
        if let marks = overlays[ObjectIdentifier(page)] { return marks }
        let marks = PageMarks(page: page, box: displayBox)
        // Tint page as soon as the overlay attaches, before first paint.
        marks.attached = { [weak self] page in self?.tint(page) }
        overlays[ObjectIdentifier(page)] = marks
        updateMarks()
        return marks
    }
}

#if os(macOS)
typealias PlatformView = NSView
#else
typealias PlatformView = UIView
#endif

final class PageMarks: PlatformView {
    weak var page: PDFPage?
    var attached: ((PlatformView) -> Void)?
    private let box: PDFDisplayBox
    private var selection: [CGRect] = [], match: CGRect?
    private let selectionLayer = CAShapeLayer(), matchLayer = CAShapeLayer()

    init(page: PDFPage, box: PDFDisplayBox) {
        self.page = page; self.box = box
        super.init(frame: .zero)
        selectionLayer.fillColor = CGColor(srgbRed: 0.36, green: 0.55, blue: 1, alpha: 0.38)
        matchLayer.fillColor = CGColor(srgbRed: 1, green: 0.78, blue: 0.1, alpha: 0.28)
        matchLayer.strokeColor = CGColor(srgbRed: 1, green: 0.72, blue: 0, alpha: 1)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(selectionLayer); layer?.addSublayer(matchLayer)
        #else
        isUserInteractionEnabled = false
        layer.addSublayer(selectionLayer); layer.addSublayer(matchLayer)
        #endif
    }
    required init?(coder: NSCoder) { nil }

    func show(selection: [CGRect], match: CGRect?) {
        if self.selection == selection, self.match == match { return }
        self.selection = selection; self.match = match
        redraw()
    }

    /// Converts bottom-left PDF page coordinates to view coordinates.
    private func place(_ rect: CGRect, in page: CGRect) -> CGRect {
        let x = bounds.width / page.width, y = bounds.height / page.height
        #if os(macOS)
        let top = isFlipped
        #else
        let top = true
        #endif
        return CGRect(x: (rect.minX - page.minX) * x, y: (top ? page.maxY - rect.maxY : rect.minY - page.minY) * y, width: rect.width * x, height: rect.height * y)
    }

    private func joined() {
        var parent = superview
        for _ in 0..<3 { if let view = parent { attached?(view); parent = view.superview } }
    }

    private func redraw() {
        guard let area = page?.bounds(for: box), area.width > 0, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let lines = CGMutablePath()
        for line in selection { lines.addRect(place(line, in: area)) }
        selectionLayer.path = lines
        let scale = bounds.width / area.width
        matchLayer.path = match.map { let frame = place($0.insetBy(dx: -2.5, dy: -1.5), in: area), corner = min(3 * scale, frame.height / 2); return CGPath(roundedRect: frame, cornerWidth: corner, cornerHeight: corner, transform: nil) }
        matchLayer.lineWidth = 1.2 * scale
        CATransaction.commit()
    }

    #if os(macOS)
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); joined() }
    override func layout() { super.layout(); joined(); redraw() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #else
    override func didMoveToSuperview() { super.didMoveToSuperview(); joined() }
    override func layoutSubviews() { super.layoutSubviews(); joined(); redraw() }
    #endif
}

extension PDFDocument {
    /// Strips visible link/citation border boxes emitted by LaTeX while keeping links active.
    func hideLinkBoxes() {
        let none = PDFBorder()
        none.lineWidth = 0
        for i in 0..<pageCount { for link in page(at: i)?.annotations ?? [] where link.type == "Link" && link.border?.lineWidth != 0 { link.border = none } }
    }
}

@MainActor struct PDFPages {
    let url: URL, isDark: Bool, trim: CGRect?, session: PDFSession, addToNotes: () -> Void

    final class Coordinator {
        let style = PageStyle(), session: PDFSession
        var isDark: Bool?
        init(session: PDFSession) { self.session = session }
    }
    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    private func make() -> ReaderPDFView {
        let view = ReaderPDFView()
        view.prepare()
        session.attach(view)
        return view
    }

    private func update(_ view: ReaderPDFView, _ coordinator: Coordinator) {
        view.addToNotes = addToNotes
        guard coordinator.isDark != isDark else { return }
        let isFirst = coordinator.isDark == nil
        coordinator.isDark = isDark
        if !isFirst { session.savePlace() }
        guard let document = PDFDocument(url: url) else { return }
        if isDark { document.delegate = coordinator.style }
        document.hideLinkBoxes()
        if let trim { for i in 0..<document.pageCount { document.page(at: i)?.setBounds(trim, for: .cropBox) } }
        #if os(iOS)
        view.pageShadowsEnabled = false
        #else
        view.pageShadowsEnabled = !isDark
        #endif
        view.paper = isDark ? DarkInk.paperColor : nil
        view.document = document
        view.documentReplaced()
        session.documentChanged()
        let place = ReadingPlaces.place(for: session.itemID)
        // Defer scroll restoration until PDFKit finishes laying out pages.
        DispatchQueue.main.async {
            if let place, place.page > 0 || !isFirst, let page = document.page(at: min(place.page, document.pageCount - 1)) {
                view.restore(PDFDestination(page: page, at: CGPoint(x: kPDFDestinationUnspecifiedValue, y: place.y)))
            }
            #if os(macOS)
            if isFirst { view.window?.makeFirstResponder(view) }
            #endif
        }
    }
}

#if os(macOS)
extension PDFPages: NSViewRepresentable {
    func makeNSView(context: Context) -> ReaderPDFView { make() }
    func updateNSView(_ view: ReaderPDFView, context: Context) { update(view, context.coordinator) }
    static func dismantleNSView(_ view: ReaderPDFView, coordinator: Coordinator) { coordinator.session.close() }
}
#else
extension PDFPages: UIViewRepresentable {
    func makeUIView(context: Context) -> ReaderPDFView { make() }
    func updateUIView(_ view: ReaderPDFView, context: Context) { update(view, context.coordinator) }
    static func dismantleUIView(_ view: ReaderPDFView, coordinator: Coordinator) { coordinator.session.close() }
}
#endif
