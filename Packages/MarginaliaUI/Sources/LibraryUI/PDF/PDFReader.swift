import AppState
import DesignSystem
import MarginaliaCore
import SwiftUI

struct PDFReader: View {
    let item: Item, fileName: String, notes: NotesDraft
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("pdfOriginalColors") private var usesOriginalColors = false
    @State private var session: PDFSession
    @State private var opened: Opened?
    @State private var problem: String?
    @State private var width: CGFloat = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    private struct Opened: Equatable { let url: URL, trim: CGRect? }

    init(item: Item, fileName: String, notes: NotesDraft) {
        self.item = item; self.fileName = fileName; self.notes = notes
        _session = State(initialValue: PDFSession(itemID: item.id))
    }

    private var isDark: Bool { scheme == .dark && !usesOriginalColors }
    private var isNarrow: Bool {
        #if os(iOS)
        width < 600
        #else
        false
        #endif
    }
    private var isPhone: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    var body: some View {
        let pushes = width >= 760
        ZStack(alignment: .leading) {
            Theme.tray.ignoresSafeArea()
            if let opened {
                PDFPages(url: opened.url, isDark: isDark, trim: opened.trim, session: session, addToNotes: addToNotes)
                    .ignoresSafeArea(edges: .bottom)
                    .padding(.leading, showsPanel && pushes ? PDFContents.width : 0)
                    .transition(.opacity)
                if showsPanel {
                    PDFContents(session: session, url: opened.url, isDark: isDark)
                        .frame(width: PDFContents.width).background(Theme.app)
                        .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1) }
                        .shadow(color: .black.opacity(pushes ? 0 : 0.18), radius: 18)
                        .transition(reduceMotion ? .opacity : .move(edge: .leading))
                }
            } else { wait }
        }
        .overlay(alignment: .bottom) {
            if opened != nil { PDFBar(session: session, addToNotes: addToNotes).padding(.leading, showsPanel ? PDFContents.width : 0) }
        }
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: showsPanel)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        #if os(iOS)
        .sheet(isPresented: Binding { isPhone && session.showsContents } set: { session.showsContents = $0 }) {
            if let opened { PDFContents(session: session, url: opened.url, isDark: isDark).presentationDetents([.medium, .large]).presentationBackground(Theme.app).presentationDragIndicator(.visible) }
        }
        #endif
        .task { await open() }
    }

    private var showsPanel: Bool { session.showsContents && !isPhone }

    @ViewBuilder private var wait: some View {
        ReaderWait(text: "Opening the PDF", late: "Still getting it from iCloud", problem: problem, retry: { Task { await open() } }) {
            if problem != nil, item.category == .arxiv {
                Button("Download Again") { ItemActions(model: model).redo(item.id, from: .pdf); model.show("Downloading the PDF again"); model.reader = .summary }.buttonStyle(.quiet)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open() async {
        problem = nil
        do {
            let url = try await model.backend.fileURL(item.id, fileName)
            switch await Self.check(url) {
            case .missing: problem = "The PDF isn’t in its folder anymore."
            case .damaged: problem = "This PDF is damaged and can’t be opened."
            case .locked: problem = "This PDF needs a password. Open it in Preview to read it."
            case .fine:
                let trim = isNarrow ? await PageTrim.bounds(of: url) : nil
                guard !Task.isCancelled else { return }
                withAnimation(Motion.fade) { opened = Opened(url: url, trim: trim) }
            }
        } catch is CancellationError {
        } catch { problem = (error as? AppFailure)?.message ?? error.localizedDescription }
    }

    private enum Condition { case fine, missing, damaged, locked }
    /// Validates the PDF off the main thread without decoding page contents.
    @concurrent private static func check(_ url: URL) async -> Condition {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let document = CGPDFDocument(url as CFURL) else { return .damaged }
        if !document.isUnlocked { return .locked }
        return document.numberOfPages > 0 ? .fine : .damaged
    }

    private func addToNotes() {
        guard let chosen = session.selection else { return }
        let quote = "“\(chosen.text)” (p. \(chosen.page))"
        notes.text = notes.text.isEmpty ? quote : notes.text.trimmingCharacters(in: .newlines) + "\n\n" + quote
        notes.save(using: model)
        session.clearSelection()
        model.show("Added to your notes", tone: .success)
    }
}

private struct PDFBar: View {
    @Bindable var session: PDFSession
    let addToNotes: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool

    private enum Mode: Equatable { case pages, selection, find }
    private var mode: Mode { session.isFinding ? .find : session.selection != nil ? .selection : .pages }

    var body: some View {
        HStack(spacing: 2) {
            switch mode {
            case .pages: pages.transition(swap)
            case .selection: selection.transition(swap)
            case .find: find.transition(swap)
            }
        }
        .padding(4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 16).padding(.bottom, Self.inset)
        .animation(Motion.respecting(reduceMotion, Motion.soft), value: mode)
        .onChange(of: session.isFinding) { isFocused = session.isFinding }
    }

    private var swap: AnyTransition { reduceMotion ? .opacity : AnyTransition(.blurReplace) }

    @ViewBuilder private var pages: some View {
        Button("Contents", systemImage: "list.bullet") { session.showsContents.toggle() }.buttonStyle(.icon).labelStyle(.iconOnly).help("Contents (⌥⌘T)")
        if session.canGoBack {
            Button("Back", systemImage: "arrow.uturn.backward", action: session.goBack).buttonStyle(.icon).labelStyle(.iconOnly).help("Back to Where You Were").transition(swap)
        }
        Text("\(session.page) of \(session.pageCount)")
            .type(.body, weight: .medium).monospacedDigit().foregroundStyle(Theme.text)
            .contentTransition(.numericText(value: Double(session.page)))
            .animation(Motion.respecting(reduceMotion, Motion.fade), value: session.page)
            .frame(minWidth: 62).padding(.horizontal, 4)
            .accessibilityLabel("Page \(session.page) of \(session.pageCount)")
        Button("Find in PDF", systemImage: "magnifyingglass") { session.isFinding = true }.buttonStyle(.icon).labelStyle(.iconOnly).help("Find in PDF (⌘F)")
    }

    @ViewBuilder private var selection: some View {
        Button { if let text = session.selection?.text { Pasteboard.copy(text); session.clearSelection() } } label: { Label("Copy", systemImage: "doc.on.doc") }.buttonStyle(BarButtonStyle())
        Button(action: addToNotes) { Label("Add to Notes", systemImage: "text.badge.plus") }.buttonStyle(BarButtonStyle())
    }

    @ViewBuilder private var find: some View {
        TextField("Find in PDF", text: $session.query, prompt: Text("Find in this PDF").foregroundStyle(Theme.muted))
            .textFieldStyle(.plain).type(.body).foregroundStyle(Theme.text).tint(Theme.signal)
            .focused($isFocused).autocorrectionDisabled().submitLabel(.search)
            .onSubmit { session.step(1); isFocused = true }
            .frame(maxWidth: 230).padding(.leading, 14)
            #if os(macOS)
            .onExitCommand { session.isFinding = false }
            #endif
        if !session.query.isEmpty {
            Text(session.matchCount > 0 ? "\(session.match) of \(session.matchCount)" : session.isSearching ? "…" : "None")
                .type(.caption).monospacedDigit().foregroundStyle(Theme.muted).fixedSize()
                .accessibilityLabel(session.matchCount > 0 ? "Match \(session.match) of \(session.matchCount)" : "No matches")
        }
        Button("Previous Match", systemImage: "chevron.up") { session.step(-1) }.buttonStyle(.icon).labelStyle(.iconOnly).disabled(session.matchCount == 0)
        Button("Next Match", systemImage: "chevron.down") { session.step(1) }.buttonStyle(.icon).labelStyle(.iconOnly).disabled(session.matchCount == 0)
        Button("Close Find", systemImage: "xmark") { session.isFinding = false }.buttonStyle(.icon).labelStyle(.iconOnly)
    }

    private static var inset: CGFloat {
        #if os(macOS)
        18
        #else
        8
        #endif
    }
}

private struct BarButtonStyle: ButtonStyle {
    @State private var isHovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .type(.body, weight: .medium).foregroundStyle(Theme.text)
            .padding(.horizontal, 12).frame(minHeight: Metrics.control)
            .background(configuration.isPressed ? Theme.pressed : isHovering ? Theme.hover : .clear, in: .capsule)
            .contentShape(.capsule).onHover { isHovering = $0 }
    }
}
