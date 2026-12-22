import Foundation
import MarginaliaCore
import Observation
import SwiftUI

public enum Appearance: String, CaseIterable, Sendable, Identifiable {
    case system, light, dark
    public var id: String { rawValue }
    public var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

extension ItemRow {
    public var canBeCited: Bool { [.arxiv, .blogs, .tweets].contains(category) }
}

public struct Toast: Identifiable, Equatable, Sendable {
    public enum Tone: Sendable { case plain, success, problem }
    public let id = UUID()
    public var text: String
    public var tone: Tone
    public var itemID: ItemID?
}

public enum ReaderMode: String, CaseIterable, Sendable { case summary, pdf, text }

public struct Deletion: Identifiable, Equatable, Sendable {
    public let id: ItemID, title: String
    public init(id: ItemID, title: String) { self.id = id; self.title = title }
}

@MainActor @Observable public final class AppModel {
    @ObservationIgnored public let backend: any LibraryBackend

    public var filter: LibraryFilter = .category(.arxiv) { didSet { if filter != oldValue { selection = nil; reloadRows(debounced: false) } } }
    public private(set) var rows: [ItemRow] = []
    /// Filter `rows` was loaded for; lags `filter` while reloading.
    public private(set) var rowsFilter: LibraryFilter?
    public private(set) var sidebar = SidebarInfo()
    public private(set) var hasLoaded = false
    /// Incremented on `.everything` backend changes so open detail views reload.
    public private(set) var revision = 0

    public var selection: ItemID? { didSet { if selection != oldValue { reader = .summary; reloadDetail(clear: true) } } }
    public private(set) var detail: ItemDetail?
    public var reader = ReaderMode.summary
    public private(set) var partialSummaries: [ItemID: Summary] = [:]
    public private(set) var partialDrafts: [ItemID: IdeaDraft] = [:]

    /// Selected items across lists; nil when not picking.
    public private(set) var picked: Set<ItemID>?
    public var exportsBibTeX = false
    @ObservationIgnored private var pickAnchor: ItemID?

    public var query = "" { didSet { if query != oldValue { runSearch() } } }
    public private(set) var hits: [SearchHit] = []
    public private(set) var isSearching = false

    public var showsAdd = false
    public var showsRecorder = false
    public var showsSearch = false
    public var showsFirstRun = false
    /// iOS/iPadOS only; macOS uses the Settings window.
    public var showsSettings = false
    /// Appends to this idea instead of starting a new one when set.
    public var recordingTarget: ItemID?
    public var toast: Toast?
    public var deletion: Deletion?
    /// App-provided handler to move the library folder; returns an error message on failure.
    @ObservationIgnored public var chooseFolder: (@MainActor (URL) async -> String?)?
    /// False on iPhone so new items stay in the list instead of pushing a detail view.
    @ObservationIgnored public var opensNewItems = true

    public var appearance: Appearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "appearance") }
    }

    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var rowsTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    public init(backend: any LibraryBackend) {
        self.backend = backend
        appearance = UserDefaults.standard.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
    }

    public func start() {
        guard listener == nil else { return }
        reloadRows(debounced: false)
        listener = Task { [weak self, backend] in
            for await change in backend.changes() {
                guard let self else { return }
                self.apply(change)
            }
        }
    }

    private func apply(_ change: LibraryChange) {
        switch change {
        case .items(let ids):
            for id in ids where partialSummaries[id] != nil || partialDrafts[id] != nil {
                partialSummaries[id] = nil; partialDrafts[id] = nil
            }
            reloadRows()
            if let selection, ids.contains(selection) { reloadDetail(clear: false) }
        case .everything:
            revision += 1
            reloadRows(); reloadDetail(clear: false)
        case .partialSummary(let id, let summary): partialSummaries[id] = summary
        case .partialDraft(let id, let draft): partialDrafts[id] = draft
        }
    }

    private func reloadRows(debounced: Bool = true) {
        rowsTask?.cancel()
        rowsTask = Task {
            if debounced { try? await Task.sleep(for: .milliseconds(40)) }
            guard !Task.isCancelled else { return }
            let wanted = filter
            async let newRows = backend.rows(wanted)
            async let newSidebar = backend.sidebar()
            guard let loadedRows = try? await newRows, let loadedSidebar = try? await newSidebar,
                  !Task.isCancelled, wanted == filter else { return }
            if rows != loadedRows { rows = loadedRows }
            if rowsFilter != wanted { rowsFilter = wanted }
            if sidebar != loadedSidebar { sidebar = loadedSidebar }
            if !hasLoaded { hasLoaded = true }
        }
    }

    private func reloadDetail(clear: Bool) {
        detailTask?.cancel()
        guard let id = selection else { detail = nil; return }
        // Delay clearing so rapid keyboard navigation doesn't flicker; clears if loading is slow (e.g. iCloud).
        let clearing = clear && detail?.id != id ? Task { try? await Task.sleep(for: .milliseconds(160)); if !Task.isCancelled { detail = nil } } : nil
        detailTask = Task {
            defer { clearing?.cancel() }
            let loaded = try? await backend.detail(id)
            guard !Task.isCancelled, selection == id else { return }
            if loaded == nil { selection = nil } else if detail != loaded { detail = loaded ?? nil }
        }
    }

    private func runSearch() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { hits = []; isSearching = false; return }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let found = (try? await backend.search(text)) ?? []
            guard !Task.isCancelled else { return }
            hits = found; isSearching = false
        }
    }

    // MARK: - Actions

    @discardableResult public func add(_ input: AddInput) async -> [AddResult] {
        do { return try await tryAdd(input) } catch { report(error); return [] }
    }

    @discardableResult public func tryAdd(_ input: AddInput) async throws -> [AddResult] {
        let results = try await backend.add(input)
        if let first = results.first {
            filter = .category(first.category)
            if opensNewItems || first.existed { selection = first.id }
            if first.existed { show("Already in \(first.category.title)") }
        }
        return results
    }

    public func open(_ id: ItemID, in category: MarginaliaCore.Category) {
        filter = .category(category)
        selection = id
    }

    public func moveSelection(by step: Int) {
        guard !rows.isEmpty else { return }
        guard let index = rows.firstIndex(where: { $0.id == selection }) else { selection = (step > 0 ? rows.first : rows.last)?.id; return }
        let next = index + step
        if rows.indices.contains(next) { selection = rows[next].id }
    }

    // MARK: - Citation Picking

    public func startPicking() {
        guard picked == nil else { return }
        let open = rows.first { $0.id == selection && $0.canBeCited }?.id
        picked = Set([open].compactMap(\.self)); pickAnchor = open
    }
    public func stopPicking() { picked = nil; pickAnchor = nil; exportsBibTeX = false }

    public func pick(_ id: ItemID, throughRun: Bool = false) {
        startPicking()
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].canBeCited else { return }
        if throughRun, let start = rows.firstIndex(where: { $0.id == pickAnchor }) {
            picked?.formUnion(rows[min(start, index)...max(start, index)].filter(\.canBeCited).map(\.id))
        } else if picked?.remove(id) == nil { picked?.insert(id) }
        pickAnchor = id
    }

    public var hasPickedAll: Bool {
        guard let picked else { return false }
        let citable = rows.filter(\.canBeCited)
        return !citable.isEmpty && citable.allSatisfy { picked.contains($0.id) }
    }
    public func pickAll(_ all: Bool) {
        startPicking()
        let ids = rows.filter(\.canBeCited).map(\.id)
        if all { picked?.formUnion(ids) } else { picked?.subtract(ids) }
    }

    public func delete(_ id: ItemID) {
        let wasOpen = selection == id
        picked?.remove(id)
        if wasOpen {
            let index = rows.firstIndex { $0.id == id } ?? 0, left = rows.filter { $0.id != id }
            selection = opensNewItems && !left.isEmpty ? left[min(index, left.count - 1)].id : nil
        }
        Task {
            do { try await backend.delete(id) } catch {
                if wasOpen, opensNewItems { selection = id }
                report(error)
            }
        }
    }

    public func perform(_ work: @escaping @Sendable (any LibraryBackend) async throws -> Void) {
        Task { do { try await work(backend) } catch { report(error) } }
    }

    public func show(_ text: String, tone: Toast.Tone = .plain, itemID: ItemID? = nil) {
        toast = Toast(text: text, tone: tone, itemID: itemID)
    }

    public func report(_ error: any Error) {
        if error is CancellationError { return }
        show((error as? AppFailure)?.message ?? error.localizedDescription, tone: .problem)
    }
}
