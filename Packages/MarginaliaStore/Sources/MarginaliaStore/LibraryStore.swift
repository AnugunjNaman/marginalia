import Foundation
import GRDB
import MarginaliaCore
import Synchronization

/// File-backed library store with a local SQLite index. Call `refresh()` after opening.
public final class LibraryStore: LibraryStoring {
    public let folder: URL
    let deviceID: String
    let layout: Layout
    let disk: Disk
    let index: Index
    let meaning: Meaning
    let watcher: Watcher
    let writer = Worker("write"), scanner = Worker("scan")
    let options: Options
    private let settingsFile: URL
    let device: DeviceValues

    struct Options: Sendable {
        var cloud = Cloud()
        var embedder: @Sendable () -> (any Embedder)? = { ContextualEmbedder() }
        var hasPower = Meaning.systemHasPower
        var watches = true
        var settingWait: Duration = .seconds(5)
        #if os(macOS)
        var usesSystemTrash = true
        #else
        var usesSystemTrash = false
        #endif
    }

    struct State {
        var listeners: [UUID: AsyncStream<StoreChange>.Continuation] = [:]
        var folders: [LinkedFolder] = []
        var notes: [ItemID: NotesTrail] = [:]
        var noteSaves = 0
        var fetching: Set<String> = []
        var ticket = 0, scanned = 0
        var checkedConflicts = false
        /// Last known file stamps for brief and brief-hold; 0 = last read failed, 1 = file absent.
        var known: [URL: Int64] = [:]
        var briefTrail: NotesTrail?
        var prompts: Cached<PromptsFile>?
        var digest: Cached<LibraryDigest>?
        var briefHold: Cached<BriefHold>?
        /// Scan counters for testing.
        var scans = (whole: 0, partial: 0)
    }
    let state = Mutex(State())

    public convenience init(folder: URL, indexDirectory: URL, deviceID: String) throws {
        try self.init(folder: folder, indexDirectory: indexDirectory, deviceID: deviceID, options: Options())
    }

    init(folder: URL, indexDirectory: URL, deviceID: String, options: Options) throws {
        self.folder = folder
        self.deviceID = deviceID
        self.options = options
        layout = Layout(root: folder, linked: indexDirectory.appending(path: "Linked", directoryHint: .isDirectory))
        settingsFile = indexDirectory.appending(path: "Linked Folders.json", directoryHint: .notDirectory)
        device = DeviceValues(indexDirectory.appending(path: "Device.json", directoryHint: .notDirectory))
        watcher = Watcher(folder)
        disk = Disk(watcher: watcher, cloud: options.cloud)
        index = try Index(directory: indexDirectory)
        meaning = Meaning(index: index, embedder: options.embedder, hasPower: options.hasPower) { [index, layout, disk] key in
            try? Self.material(key, body: .research, index, layout, disk)?.parts
        }
        let folders = (try? Data(contentsOf: settingsFile)).flatMap { try? Coding.decoder().decode([LinkedFolder].self, from: $0) } ?? []
        state.withLock { $0.folders = folders }
        index.whenReset { [weak self] in
            Task {
                try? await self?.refresh()
                self?.announce(.everything)
            }
        }
        if options.watches { watcher.start { [weak self] paths in self?.changedOutside(paths) } }
        observeSystem()
    }

    deinit {
        watcher.stop()
        pressure.withLock { $0?.cancel() }
        observers.withLock { $0.forEach(NotificationCenter.default.removeObserver) }
        state.withLock { $0.listeners.values.forEach { $0.finish() } }
        index.close()
    }

    // MARK: - Memory and power

    private let pressure = Mutex<(any DispatchSourceMemoryPressure)?>(nil)
    private let observers = Mutex<[any NSObjectProtocol]>([])

    private func observeSystem() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [meaning, index] in
            index.releaseMemory()
            Task { await meaning.releaseEverything() }
        }
        source.activate()
        pressure.withLock { $0 = source }
        let names: [Notification.Name] = [.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
        observers.withLock {
            $0 = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [meaning] _ in Task { await meaning.update() } }
            }
        }
    }

    // MARK: - Changes

    public func changes() -> AsyncStream<StoreChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: StoreChange.self)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) } }
        state.withLock { $0.listeners[id] = continuation }
        return stream
    }

    func announce(_ change: StoreChange) {
        if case .items(let ids) = change, ids.isEmpty { return }
        for listener in state.withLock({ Array($0.listeners.values) }) { listener.yield(change) }
    }

    // MARK: - Reading

    func find(_ id: ItemID) throws -> Spot? {
        guard Layout.isValid(id) else { return nil }
        let guess = try? index.known([id])[id]?.spot
        let spots = [guess].compactMap { $0 } + Category.allCases.map { Spot(id: id, category: $0) } + [Spot(id: id, category: .research, linked: true)]
        return spots.first { disk.exists(layout.file($0, .item)) }
    }
    private func need(_ id: ItemID) throws -> Spot {
        try Layout.check(id)
        guard let spot = try find(id) else { throw AppFailure.notInLibrary }
        return spot
    }

    public func exists(_ id: ItemID) async -> Bool { (try? await offPool { try self.find(id) }) != nil }

    public func detail(_ id: ItemID) async throws -> ItemDetail? {
        guard let spot = try await offPool({ try self.find(id) }) else { return nil }
        do {
            let urls = ItemFile.small.map { layout.file(spot, $0) }
            try await disk.download(urls)
            let saves = state.withLock { $0.noteSaves }
            let data = try await disk.read(urls, coordinated: !spot.linked)
            guard data[0] != nil else { return nil }
            let detail = Self.detail(spot, data, title: nil, added: .now).detail
            state.withLock { if $0.noteSaves == saves { $0.notes[id, default: NotesTrail(detail.notes)].read(detail.notes) } }
            return detail
        } catch { throw AppFailure.from(error) }
    }

    /// Assembles an item from disk bytes, falling back for corrupt files instead of failing.
    static func detail(_ spot: Spot, _ data: [Data?], title: String?, added: Date) -> (detail: ItemDetail, isReadOnly: Bool) {
        let file = Item.decode(data[0], in: spot)
        let item = file.value ?? .recovered(spot, title: title, addedAt: added)
        let user = Decoded<UserFile>(data[2]).value?.fields ?? UserFields(updatedAt: item.addedAt)
        return (ItemDetail(item: item, user: user, ai: Decoded<AIOutput>(data[1]).value ?? AIOutput(), idea: Decoded<Idea>(data[3]).value,
                           notes: data[4].map { String(decoding: $0, as: UTF8.self) } ?? ""), file.isNewer)
    }

    public func text(_ id: ItemID) async throws -> SourceText? {
        guard let spot = try await offPool({ try self.find(id) }) else { return nil }
        do {
            let urls = [layout.file(spot, .source), layout.file(spot, .item)]
            try await disk.download(urls)
            let data = try await disk.read(urls, coordinated: !spot.linked)
            guard let source = data[0] else { return nil }
            let (markdown, bibliography) = SourceFile.parse(String(decoding: source, as: UTF8.self))
            return SourceText(markdown: markdown, kind: Item.decode(data[1], in: spot).value?.sourceKind ?? .importedFile, bibliography: bibliography)
        } catch { throw AppFailure.from(error) }
    }

    public func fileURL(_ id: ItemID, _ fileName: String) async throws -> URL {
        try Layout.check(id)
        guard Layout.isSafe(fileName: fileName) else { throw AppFailure(.notFound, "This file isn't part of the item.") }
        let spot = try await offPool { try self.need(id) }
        let url = layout.folder(spot).appending(path: fileName, directoryHint: .notDirectory)
        guard disk.exists(url) else { throw AppFailure(.notFound, "“\(fileName)” is no longer in the item's folder.") }
        do { try await disk.download([url]) } catch { throw AppFailure.from(error) }
        try? await index.markOpened(id, fileName)
        return url
    }

    // MARK: - Writing

    /// Downloads only `files`, executes `work` on `writer`, and reindexes before announcing.
    private func change<T: Sendable>(_ id: ItemID, _ files: [ItemFile], _ work: @Sendable (Spot) throws -> (T, changed: Bool)) async throws -> T {
        do {
            let spot = try await offPool { try self.need(id) }
            try await disk.download(files.map { layout.file(spot, $0) })
            let (result, changed, missing) = try await writer.run {
                // Re-resolve spot; it may have moved or been deleted while downloading.
                let (result, changed) = try work(try need(id))
                return (result, changed, changed ? reindex(id) : [])
            }
            fetch(missing)
            if changed { announce(.items([id])); await meaning.update() }
            return result
        } catch { throw AppFailure.from(error) }
    }

    private func edit<T: Document>(_ spot: Spot, _ file: ItemFile, or empty: () -> T, decode: (Data?) -> Decoded<T> = { Decoded($0) },
                                   _ change: (inout T) -> Void) throws -> (T, changed: Bool) {
        var result: T?
        let changed = try disk.update(layout.file(spot, file), coordinated: !spot.linked) { data in
            // Guard against recreating files in an item folder that was deleted.
            guard disk.exists(layout.file(spot, .item)) else { throw AppFailure.notInLibrary }
            let old = decode(data)
            guard !old.isNewer else { throw AppFailure.newerVersion }
            let before = old.value ?? empty()
            var after = before
            change(&after)
            result = after
            guard after != before else { return data }
            if old.isDamaged, let data { try keepDamaged(data, spot, file) }
            return try after.data
        }
        return (result!, changed)
    }

    private func checkVersion(_ spot: Spot) throws {
        if Item.decode(try? Data(contentsOf: layout.file(spot, .item)), in: spot).isNewer { throw AppFailure.newerVersion }
    }

    /// Preserves damaged bytes or overwritten user text beside the merged file.
    func keepLosers(_ versions: [Data], of url: URL, against merged: Data, _ file: ItemFile, _ spot: Spot) throws {
        for data in versions where data != merged {
            let reason = Merge.isDamaged(file, data, in: spot) ? "damaged" : Merge.dropsWords(file, of: data, in: merged) ? "replaced" : nil
            if let reason { try setAside(data, url.lastPathComponent, in: url.deletingLastPathComponent(), as: reason) }
        }
    }

    func keepDamaged(_ data: Data, _ spot: Spot, _ file: ItemFile) throws {
        try setAside(data, file.rawValue, in: layout.folder(spot))
    }
    /// Writes a content-hashed backup copy beside the target file.
    func setAside(_ data: Data, _ name: String, in folder: URL, as reason: String = "damaged") throws {
        let mark = Coding.hash(data.base64EncodedString()).prefix(8)
        try data.write(to: folder.appending(path: name.replacingOccurrences(of: ".", with: " (\(reason) \(mark)).")), options: .atomic)
    }

    public func create(_ item: Item) async throws {
        try Layout.check(item.id)
        do {
            if let spot = try await offPool({ try self.find(item.id) }) { try await disk.download([layout.file(spot, .item)]) }
            let isNew = try await writer.run {
                if let spot = try find(item.id) {
                    let data = try Data(contentsOf: layout.file(spot, .item))
                    guard Item.decode(data, in: spot).isDamaged else { return false }
                    try keepDamaged(data, spot, .item)
                }
                let spot = Spot(id: item.id, category: item.linkedFolderID == nil ? item.category : .research, linked: item.linkedFolderID != nil)
                guard spot.linked || disk.exists(folder) else { throw AppFailure.folderMissing }
                try FileManager.default.createDirectory(at: layout.folder(spot), withIntermediateDirectories: true)
                // Re-check inside coordination in case another device created it concurrently.
                try disk.update(layout.file(spot, .item), coordinated: !spot.linked) { data in
                    if let data, !Item.decode(data, in: spot).isDamaged { data } else { try item.data }
                }
                _ = reindex(item.id)
                return true
            }
            if isNew { announce(.items([item.id])); await meaning.update() }
        } catch { throw AppFailure.from(error) }
    }

    @discardableResult
    public func updateItem(_ id: ItemID, _ change: @Sendable (inout Item) -> Void) async throws -> Item {
        try await self.change(id, [.item]) { spot in try editItem(spot, change) }
    }

    private func editItem(_ spot: Spot, _ change: (inout Item) -> Void) throws -> (Item, changed: Bool) {
        let info = disk.info(layout.file(spot, .item).path)
        let (item, changed) = try edit(spot, .item, or: {
            .recovered(spot, title: (try? index.known([spot.id]))?[spot.id]?.title, addedAt: info?.modified ?? .now)
        }, decode: { Item.decode($0, in: spot) }) { item in
            let before = item
            change(&item)
            let stamp = item.updatedAt
            item.updatedAt = before.updatedAt
            // Skip write if only `updatedAt` changed.
            if item != before { item.updatedAt = max(stamp, .now) }
        }
        if changed, item.category != spot.category, !spot.linked {
            let target = Spot(id: spot.id, category: item.category)
            try FileManager.default.createDirectory(at: layout.folder(item.category), withIntermediateDirectories: true)
            try disk.move(layout.folder(spot), to: layout.folder(target))
        }
        return (item, changed)
    }

    public func updateUser(_ id: ItemID, _ change: @Sendable (inout UserFields) -> Void) async throws {
        try await self.change(id, [.user]) { spot in
            let (_, changed) = try edit(spot, .user, or: { UserFile(UserFields(updatedAt: .distantPast)) }) { file in
                let before = file.fields
                change(&file.fields)
                file.fields.updatedAt = before.updatedAt
                if file.fields != before { file.fields.updatedAt = .now }
            }
            return ((), changed)
        }
    }

    public func updateAI(_ id: ItemID, _ change: @Sendable (inout AIOutput) -> Void) async throws {
        try await self.change(id, [.ai]) { spot in
            let (_, changed) = try edit(spot, .ai, or: { AIOutput() }, change)
            if changed { writeSummary(spot) }
            return ((), changed)
        }
    }

    private func writeSummary(_ spot: Spot) {
        let files = ItemFile.small.map { layout.file(spot, $0) }
        guard !spot.linked, files.allSatisfy({ disk.info($0.path)?.isLocal != false }) else { return }
        let data = files.map { try? Data(contentsOf: $0) }
        let detail = Self.detail(spot, data, title: nil, added: .now).detail
        guard let text = SummaryFile.render(detail) else { return }
        try? writeGenerated(text, to: layout.folder(spot).appending(path: ItemFile.summary, directoryHint: .notDirectory))
    }

    /// Updates or removes a generated file, trashing the previous copy if externally edited or still in iCloud.
    func writeGenerated(_ text: String?, to url: URL) throws {
        let new = text.map(GeneratedFile.data), info = disk.info(url.path), old = info?.isLocal == true ? try? Data(contentsOf: url) : nil
        if let old, old == new { return }
        if info != nil, old.map(GeneratedFile.isEdited) ?? true { try discard(url) }
        if let new { try disk.write(url) { try new.write(to: $0, options: .atomic) } } else if disk.exists(url) { try disk.remove(url) }
    }

    public func updateIdea(_ id: ItemID, _ change: @Sendable (inout Idea) -> Void) async throws {
        try await self.change(id, [.idea]) { spot in
            let (_, changed) = try edit(spot, .idea, or: { Idea() }, change)
            return ((), changed)
        }
    }

    public func saveNotes(_ id: ItemID, _ text: String, basedOn: String? = nil) async throws {
        try await change(id, [.notes]) { spot in
            var trail = state.withLock { $0.notes[id] }
            let changed = try disk.update(layout.file(spot, .notes), coordinated: !spot.linked) { data in
                guard disk.exists(layout.file(spot, .item)) else { throw AppFailure.notInLibrary }
                let old = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let saved = NotesTrail.save(text, over: old, basedOn: basedOn, &trail)
                if let data, Data(saved.utf8) != data, Merge.isDamaged(.notes, data, in: spot) { try keepDamaged(data, spot, .notes) }
                return data == nil && saved.isEmpty ? nil : Data(saved.utf8)
            }
            state.withLock { $0.notes[id] = trail; $0.noteSaves += 1 }
            return ((), changed)
        }
    }

    public func saveText(_ id: ItemID, _ text: SourceText) async throws {
        let data = Data(SourceFile.render(text).utf8), words = text.wordCount
        try await change(id, [.source, .item]) { spot in
            try checkVersion(spot)
            let saved = try disk.update(layout.file(spot, .source), coordinated: !spot.linked) { _ in
                guard disk.exists(layout.file(spot, .item)) else { throw AppFailure.notInLibrary }
                return data
            }
            let (_, changed) = try editItem(spot) { $0.sourceKind = text.kind; $0.wordCount = words }
            return ((), saved || changed)
        }
    }

    public func attach(_ file: URL, to id: ItemID, as name: String, kind: Attachment.Kind) async throws -> Attachment {
        let name = Layout.fileName(name)
        return try await change(id, [.item]) { spot in
            guard let info = disk.info(file.path) else { throw AppFailure(.notFound, "The file to add is gone. Add it again.") }
            let attachment = Attachment(kind: kind, fileName: name, bytes: info.size)
            try checkVersion(spot)
            try disk.moveIn(file, to: layout.folder(spot).appending(path: name, directoryHint: .notDirectory), coordinated: !spot.linked) {
                // Trash replaced attachment in case it contains external annotations.
                try discard($0, linked: spot.linked)
            }
            _ = try editItem(spot) { item in
                if let i = item.attachments.firstIndex(where: { $0.fileName == name }) { item.attachments[i] = attachment } else { item.attachments.append(attachment) }
            }
            return (attachment, true)
        }
    }

    public func delete(_ id: ItemID) async throws {
        try Layout.check(id)
        do {
            try await writer.run {
                if let spot = try find(id) { try discardItem(spot) }
                try index.remove([id])
                state.withLock { $0.notes[id] = nil }
            }
            announce(.items([id]))
        } catch { throw AppFailure.from(error) }
    }

    /// Removes linked items directly unless they contain user-authored data, which goes to trash.
    private func discardItem(_ spot: Spot) throws {
        if spot.linked, !hasUserContent(spot) { try disk.remove(layout.folder(spot), coordinated: false) } else { try discard(layout.folder(spot), linked: spot.linked) }
    }

    /// Conservative check: unreadable or newer-schema files count as user content.
    private func hasUserContent(_ spot: Spot) -> Bool {
        if let notes = try? Data(contentsOf: layout.file(spot, .notes)) { if !String(decoding: notes, as: UTF8.self).isBlank { return true } } else if disk.exists(layout.file(spot, .notes)) { return true }
        if disk.exists(layout.file(spot, .idea)) || disk.names(in: layout.folder(spot).path)?.contains(where: { $0.contains(" (damaged ") || $0.contains(" (replaced ") }) != false { return true }
        switch Decoded<UserFile>(try? Data(contentsOf: layout.file(spot, .user))) {
        case .missing: return disk.exists(layout.file(spot, .user))
        case .current(let file): return file.fields.titleOverride != nil || file.fields.tags != nil || !file.fields.projects.isEmpty
        case .newer, .damaged: return true
        }
    }

    func discard(_ url: URL, linked: Bool = false) throws {
        #if os(macOS)
        if options.usesSystemTrash, (try? disk.write(url, .forDeleting) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) != nil { return }
        #endif
        let trash = linked ? layout.linkedTrash : layout.trash
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let day = Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        try disk.move(url, to: trash.appending(path: "\(day) \(UUID().uuidString.prefix(8)) \(url.lastPathComponent)", directoryHint: .isDirectory))
    }

    // MARK: - Lists

    public func rows(_ filter: LibraryFilter) async throws -> [ItemRow] { try await index.rows(filter) }
    public func sidebar() async throws -> SidebarInfo { try await index.sidebar() }
    public func keyTerms(limit: Int) async throws -> [String] { try await index.keyTerms(limit, folders: sendableFolders) }

    public func unfinished() async throws -> [Item] {
        let open = try await index.open()
        return try await offPool { [layout, disk, deviceID] in
            open.compactMap { spot in
                let file = layout.file(spot, .item)
                guard disk.info(file.path)?.isLocal == true, case .current(let item) = Item.decode(try? Data(contentsOf: file), in: spot) else { return nil }
                return item.needsWork(on: deviceID) ? item : nil
            }
        }
    }

    // MARK: - Linked folders

    public func linkedFolders() async -> [LinkedFolder] { state.withLock { $0.folders } }
    var sendableFolders: [String] { state.withLock { $0.folders.filter { !$0.neverSend }.map(\.id) } }

    /// Removes local copies for dropped linked folders (trashing any with user content); never modifies the linked folders themselves.
    public func setLinkedFolders(_ folders: [LinkedFolder]) async throws {
        do {
            let gone = try await writer.run {
                let dropped = Set(state.withLock { $0.folders }.map(\.id)).subtracting(folders.map(\.id))
                let ids = try dropped.isEmpty ? [] : index.readNow { db in
                    try String.fetchAll(db, sql: "SELECT id FROM item WHERE folder IN (\(databaseQuestionMarks(count: dropped.count)))", arguments: StatementArguments(Array(dropped)))
                }
                // Persist updated list last so failed removals can be retried.
                for id in ids {
                    let spot = Spot(id: id, category: .research, linked: true)
                    if disk.exists(layout.folder(spot)) { try discardItem(spot) }
                }
                try index.remove(ids)
                try Coding.encoder().encode(folders).write(to: settingsFile, options: .atomic)
                state.withLock { $0.folders = folders }
                return ids
            }
            if !gone.isEmpty { announce(.everything) }
        } catch { throw AppFailure.from(error) }
    }

    // MARK: - Storage

    private static let evictable: Set<String> = ["pdf", "m4a", "mp3", "wav", "caf", "aac", "aiff", "mp4", "flac"]

    public func storage() async -> StorageInfo {
        let info = try? await offPool { [layout, disk, folder] in
            var info = StorageInfo(folder: folder.path, isInICloud: disk.cloud.isInCloud(folder))
            for category in Category.allCases {
                let path = layout.folder(category).path
                for name in disk.names(in: path) ?? [] where Layout.isValid(name) {
                    info.itemCount += 1
                    for file in disk.names(in: path + "/" + name) ?? [] {
                        guard let size = disk.info("\(path)/\(name)/\(file)") else { continue }
                        info.totalBytes += size.size
                        info.onDeviceBytes += size.isLocal ? size.onDisk : 0
                    }
                }
            }
            return info
        }
        return info ?? StorageInfo(folder: folder.path)
    }

    public func evict(unopenedFor days: Int) async throws -> Int64 {
        let opened = try await index.opened()
        return try await offPool { [layout, disk, folder] in
            guard disk.cloud.isInCloud(folder) else { return 0 }
            let limit = Date.now.addingTimeInterval(-Double(days) * 86_400)
            var freed: Int64 = 0
            for category in Category.allCases {
                let path = layout.folder(category).path
                for id in disk.names(in: path) ?? [] where Layout.isValid(id) {
                    for name in disk.names(in: path + "/" + id) ?? [] where Self.evictable.contains((name as NSString).pathExtension.lowercased()) {
                        let url = URL(filePath: "\(path)/\(id)/\(name)", directoryHint: .notDirectory)
                        guard let info = disk.info(url.path), info.isLocal, max(opened["\(id)/\(name)"] ?? .distantPast, info.modified) <= limit,
                              disk.cloud.isUploaded(url), (try? disk.cloud.evict(url)) != nil else { continue }
                        freed += info.onDisk
                    }
                }
            }
            return freed
        }
    }
}
