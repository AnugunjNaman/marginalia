import AppState
import MarginaliaCore
import PDFKit
import SwiftUI

@MainActor @Observable final class PDFSession: NSObject {
    struct Heading: Identifiable, Equatable { let id: Int, title: String, level: Int, page: Int }
    struct Selection: Equatable { var text: String, page: Int }

    /// Active PDF session for menu bar commands (single-window app).
    @ObservationIgnored private(set) static weak var current: PDFSession?

    let itemID: ItemID
    private(set) var page = 1
    private(set) var pageCount = 0
    private(set) var headings: [Heading] = []
    private(set) var selection: Selection?
    private(set) var canGoBack = false
    var showsContents = false

    var isFinding = false { didSet { if !isFinding, oldValue { endFind() } } }
    var query = "" { didSet { if query != oldValue { find() } } }
    private(set) var matchCount = 0
    private(set) var match = 0
    private(set) var isSearching = false

    @ObservationIgnored private weak var view: ReaderPDFView?
    @ObservationIgnored private var destinations: [PDFDestination] = []
    @ObservationIgnored private var matches: [PDFSelection] = []
    @ObservationIgnored private var findTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(itemID: ItemID) { self.itemID = itemID }

    // MARK: - Lifecycle

    func attach(_ view: ReaderPDFView) {
        self.view = view
        Self.current = self
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: view)
        center.addObserver(self, selector: #selector(selectionChanged), name: .PDFViewSelectionChanged, object: view)
        center.addObserver(self, selector: #selector(historyChanged), name: .PDFViewChangedHistory, object: view)
    }

    func documentChanged() {
        guard let document = view?.document else { return }
        pageCount = document.pageCount
        #if DEBUG
        PDFDebug.lastDocument = document
        #endif
        readOutline(document)
        let center = NotificationCenter.default
        center.removeObserver(self, name: .PDFDocumentDidFindMatch, object: nil)
        center.removeObserver(self, name: .PDFDocumentDidEndFind, object: nil)
        center.addObserver(self, selector: #selector(foundMatch), name: .PDFDocumentDidFindMatch, object: document)
        center.addObserver(self, selector: #selector(findEnded), name: .PDFDocumentDidEndFind, object: document)
        pageChanged()
        if isFinding { find() }
    }

    func close() {
        savePlace()
        findTask?.cancel(); saveTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        view?.document?.cancelFindString()
        view?.close()
        view = nil; destinations = []; matches = []
        if Self.current === self { Self.current = nil }
    }

    // MARK: - Navigation

    func go(to page: Int) { if let target = view?.document?.page(at: page - 1) { view?.go(to: target) } }
    func go(to heading: Heading) { if destinations.indices.contains(heading.id) { view?.go(to: destinations[heading.id]) } }
    func goBack() { view?.goBack(nil) }
    func zoomIn() { view?.zoomIn(nil) }
    func zoomOut() { view?.zoomOut(nil) }
    func fitWidth() { view?.fitWidth() }

    @objc private func pageChanged() {
        guard let view, let document = view.document, let current = view.currentPage else { return }
        let number = document.index(for: current) + 1
        if number != page { page = number }
        saveTask?.cancel()
        saveTask = Task { try? await Task.sleep(for: .seconds(1)); if !Task.isCancelled { savePlace() } }
    }
    @objc private func historyChanged() { if let view, !view.isMovingItself { canGoBack = view.canGoBack } }

    func savePlace() {
        guard let view, let document = view.document, let place = view.currentDestination, let page = place.page else { return }
        ReadingPlaces.save(.init(page: document.index(for: page), y: place.point.y), for: itemID)
    }

    private func readOutline(_ document: PDFDocument) {
        var found: [Heading] = []
        destinations = []
        func walk(_ node: PDFOutline, _ level: Int) {
            for i in 0..<node.numberOfChildren {
                guard let child = node.child(at: i), destinations.count < 600 else { continue }
                if let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination, let page = destination.page, let title = child.label?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                    found.append(Heading(id: destinations.count, title: title, level: level, page: document.index(for: page) + 1))
                    destinations.append(destination)
                }
                if level < 2 { walk(child, level + 1) }
            }
        }
        if let root = document.outlineRoot { walk(root, 0) }
        if headings != found { headings = found }
    }

    // MARK: - Selection

    @objc private func selectionChanged() {
        guard !isFinding, let chosen = view?.currentSelection, let text = chosen.string, let page = chosen.pages.first, let document = page.document else {
            if selection != nil { selection = nil }
            return
        }
        let clean = Self.cleaned(text)
        selection = clean.isEmpty ? nil : Selection(text: clean, page: document.index(for: page) + 1)
    }
    func clearSelection() { view?.clearSelection(); selection = nil }

    /// Rejoins hyphenated line breaks and collapses whitespace from PDF text selection.
    nonisolated static func cleaned(_ text: String) -> String {
        text.replacing(/(\p{Ll})[-\u{AD}]\s*\n\s*(\p{Ll})/) { String($0.1) + String($0.2) }
            .replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Find

    private func find() {
        findTask?.cancel()
        view?.document?.cancelFindString()
        matches = []; matchCount = 0; match = 0
        view?.highlightedSelections = nil
        view?.clearMarker()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { isSearching = false; return }
        isSearching = true
        findTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { view?.document?.beginFindString(text, withOptions: [.caseInsensitive, .diacriticInsensitive]) }
        }
    }

    @objc private func foundMatch(_ note: Notification) {
        guard let found = note.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection, matches.count < 2000 else { return }
        found.color = Self.highlight
        matches.append(found)
        matchCount = matches.count
        // Jump to the first match at or after the current page.
        if match == 0, let page = found.pages.first, let document = page.document, document.index(for: page) + 1 >= self.page { show(matches.count) }
    }

    @objc private func findEnded() {
        isSearching = false
        view?.highlightedSelections = matches.isEmpty ? nil : Array(matches.prefix(600))
        if match == 0, !matches.isEmpty { show(1) }
    }

    func step(_ step: Int) { if matchCount > 0 { show((match - 1 + step + matchCount) % matchCount + 1) } }

    private func show(_ number: Int) {
        guard matches.indices.contains(number - 1) else { return }
        match = number
        view?.reveal(matches[number - 1])
    }

    private func endFind() { query = ""; view?.highlightedSelections = nil; view?.clearMarker() }

    #if os(macOS)
    private static let highlight = NSColor.systemYellow.withAlphaComponent(0.45)
    #else
    private static let highlight = UIColor.systemYellow.withAlphaComponent(0.45)
    #endif
}

enum ReadingPlaces {
    struct Place: Equatable { var page: Int, y: Double }
    private static let key = "pdfPlaces", limit = 400

    static func place(for id: ItemID, in defaults: UserDefaults = .standard) -> Place? {
        guard let saved = defaults.dictionary(forKey: key)?[id] as? [Double], saved.count >= 2, saved[0] >= 0 else { return nil }
        return Place(page: Int(saved[0]), y: saved[1])
    }
    static func save(_ place: Place, for id: ItemID, in defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        all[id] = [Double(place.page), place.y, Date.now.timeIntervalSince1970]
        if all.count > limit, let oldest = all.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) })?.key { all[oldest] = nil }
        defaults.set(all, forKey: key)
    }
}

#if DEBUG
@MainActor public enum PDFDebug {
    public static func find(_ text: String) { PDFSession.current?.isFinding = true; PDFSession.current?.query = text }
    public static func go(to page: Int) { PDFSession.current?.go(to: page) }
    public static func showContents() { PDFSession.current?.showsContents = true }
    public static func zoomToColumn() { PDFSession.current?.debugView?.debugColumnZoom() }
    public static func selectSomething() { PDFSession.current?.debugView?.debugSelect() }
    public static func addSelectionToNotes() { PDFSession.current?.debugView?.addToNotes?() }
    /// Weak ref to verify closed documents are deallocated.
    static weak var lastDocument: PDFDocument?
    public static var status: String { PDFSession.current.map { "page \($0.page)/\($0.pageCount) match \($0.match)/\($0.matchCount) headings \($0.headings.count) selection \($0.selection?.text.prefix(60) ?? "none")" } ?? (lastDocument == nil ? "closed, document freed" : "closed, document STILL IN MEMORY") }
}
extension PDFSession { var debugView: ReaderPDFView? { view } }
extension ReaderPDFView {
    func debugColumnZoom() { toggleColumnZoom(at: CGPoint(x: bounds.width * 0.28, y: bounds.height * 0.6)) }
    func debugSelect() { if let page = currentPage { setCurrentSelection(page.selection(for: CGRect(x: 100, y: 380, width: 400, height: 40)), animate: false) } }
}
#endif
