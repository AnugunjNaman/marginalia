import Foundation
import MarginaliaCore

extension Coordinator {
    private static func key(_ folderID: String) -> String { "folder:" + folderID }
    private static func itemID(_ folderID: String, _ path: String) -> ItemID { "research-" + Coding.hash(folderID + "/" + path) }

    func linkFolder(_ url: URL, neverSend: Bool) async throws {
        #if os(macOS)
        let root = url.standardizedFileURL, name = root.lastPathComponent
        for place in sequence(first: root, next: { $0.path == "/" ? nil : $0.deletingLastPathComponent() })
        where FileManager.default.fileExists(atPath: place.appending(path: ".marginalia").path) {
            throw AppFailure(.other, "\(name) is part of your Marginalia library already.")
        }
        for folder in await store.linkedFolders() {
            let other = URL(filePath: folder.path).standardizedFileURL.path
            if other == root.path { throw AppFailure(.other, "\(name) is already linked.") }
            if root.path.hasPrefix(other + "/") { throw AppFailure(.other, "\(name) is inside \(folder.name), which is already linked.") }
            if other.hasPrefix(root.path + "/") { throw AppFailure(.other, "\(folder.name) is inside \(name) and already linked. Unlink it first.") }
        }
        guard let scan = await FolderScan.list(root) else { throw AppFailure(.notFound, "\(name) can't be opened. Check that Marginalia may read it.") }
        guard !scan.files.isEmpty else { throw AppFailure(.notFound, "No PDF, Markdown, text, LaTeX or BibTeX files were found in \(name).") }
        // ID is derived from path so re-linking maps to the same item IDs.
        let folder = LinkedFolder(id: Coding.hash(root.path), name: name, path: root.path, neverSend: neverSend, fileCount: min(scan.files.count, FolderScan.maxFiles))
        try await changeFolders { $0.append(folder) }
        await updateHold()
        await submitScan(folder.id)
        await continueWaiting() // brief may have been held due to this folder
        if scan.files.count > FolderScan.maxFiles {
            throw AppFailure(.other, "\(name) has \(scan.files.count.formatted()) readable files. Only the first \(FolderScan.maxFiles.formatted()) are searchable. Link a smaller folder to include the rest.")
        }
        #else
        throw AppFailure(.other, "Folders can only be linked on a Mac.")
        #endif
    }

    func updateFolder(_ folder: LinkedFolder) async throws {
        try await changeFolders { folders in
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
            folders[index].name = folder.name; folders[index].path = folder.path; folders[index].neverSend = folder.neverSend
        }
        await updateHold() // propagate hold marker before cancelling local work
        if folder.neverSend {
            for row in try await rows(in: folder.id) where await scheduler.isBusy(row.id) { await restart(row.id, stages: [], level: .normal) }
            await stopPrivateDigest()
        }
        await continueWaiting()
        await considerDigest()
        await submitScan(folder.id)
    }

    func unlinkFolder(_ id: String) async throws {
        await scheduler.cancel(Self.key(id))
        await turnstile.revoke(Self.key(id))
        try await changeFolders { $0.removeAll { $0.id == id } }
        await updateHold()
        for row in try await rows(in: id) { try await lock.run(row.id) { try await self.remove(row.id) } }
        await stopPrivateDigest()
        await considerDigest()
        hub.everything()
    }

    private func rows(in folderID: String) async throws -> [ItemRow] {
        try await store.rows(.category(.research)).filter { $0.linkedFolderID == folderID }
    }

    private func changeFolders(_ change: @escaping @Sendable (inout [LinkedFolder]) -> Void) async throws {
        try await lock.run("folders") {
            var folders = await self.store.linkedFolders()
            change(&folders)
            try await self.store.setLinkedFolders(folders)
        }
        hub.everything()
    }

    // MARK: - Scanning

    func rescanFolders() async {
        #if os(macOS)
        for folder in await store.linkedFolders() { await submitScan(folder.id) }
        #endif
    }

    func reread(_ item: Item) async {
        rereads.insert(item.id)
        if let folder = item.linkedFolderID { await submitScan(folder) }
    }

    private func submitScan(_ id: String) async {
        await scheduler.submit(Self.key(id), level: .low, date: clock.now()) { await self.scan(id) }
    }

    private func scan(_ id: String) async {
        let ticket = await turnstile.ticket(for: Self.key(id))
        guard !Task.isCancelled, let folder = await store.linkedFolders().first(where: { $0.id == id }),
              let scan = await FolderScan.list(URL(filePath: folder.path), mainTex: mainTexFiles) else { return }
        mainTexFiles.merge(scan.mainTex) { $1 }
        do {
            let known = Set(try await rows(in: id).map(\.id))
            let present = Set(scan.files.map { Self.itemID(id, $0.path) })
            var hasChanges = false
            var moves = try await self.moves(in: scan, from: id, known: known, present: present, root: URL(filePath: folder.path))
            // Reserve slots for already-indexed files when over FolderScan.maxFiles.
            var room = FolderScan.maxFiles - known.intersection(present).count
            for file in scan.files {
                try Task.checkCancellation()
                let itemID = Self.itemID(id, file.path)
                if !known.contains(itemID) { if room <= 0 { continue }; room -= 1 }
                if try await index(file, as: itemID, isNew: !known.contains(itemID), in: folder, &moves, ticket) { hasChanges = true }
            }
            for gone in moves.gone {
                try Task.checkCancellation()
                try await lock.run(gone) { try await self.remove(gone) }
                hasChanges = true
            }
            await replaceIDs(moves.done)
            let count = min(scan.files.count, FolderScan.maxFiles), now = clock.now()
            // Avoid rewriting synced folder metadata on unchanged launches.
            if hasChanges || folder.fileCount != count || now.timeIntervalSince(folder.lastIndexed ?? .distantPast) > 3600 {
                try await changeFolders { folders in
                    guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
                    folders[index].fileCount = count; folders[index].lastIndexed = now
                }
            }
            if hasChanges { await importFinished() }
        } catch {
            if !(error is CancellationError) { log.error("Indexing a folder stopped: \(error.localizedDescription, privacy: .private)") }
        }
    }

    private func index(_ file: FolderScan.File, as id: ItemID, isNew: Bool, in folder: LinkedFolder, _ moves: inout Moves, _ ticket: Ticket) async throws -> Bool {
        let isForced = rereads.contains(id)
        if !isNew, !isForced {
            if fingerprints[id] == nil, let item = try await store.detail(id)?.item { fingerprints[id] = item.fingerprint }
            if fingerprints[id] == file.fingerprint { return false }
        }
        let text: SourceText?
        do { text = try await limited(300, clock) { [sources] in try await sources.text(ofFile: file.url) } } catch {
            if Task.isCancelled { throw CancellationError() }
            // Retryable errors (e.g. cloud placeholder/busy) defer to next scan; permanent errors index metadata only.
            if AppFailure(wrapping: error).kind.retriesAutomatically { return false }
            text = nil
        }
        let base = file.url.deletingPathExtension().lastPathComponent
        let parent = file.url.deletingLastPathComponent().lastPathComponent
        let isVague = ["main", "paper", "ms", "root", "index", "readme", "notes", "draft"].contains(base.lowercased())
        let placeholder = isVague ? "\(parent): \(base)" : base
        let words = text.flatMap { $0.markdown.isBlank ? nil : $0.wordCount }
        let now = clock.now(), device = device
        try await turnstile.write(ticket) { [store] in
            if await !store.exists(id) {
                try await store.create(Item(id: id, category: .research, url: file.url, title: placeholder, addedAt: now, updatedAt: now,
                                            siteName: folder.name, stages: [.text: StageState(.done, device: device, at: now)], linkedFolderID: folder.id))
            }
            if let text, words != nil { try await store.saveText(id, text) }
        }
        let origin = words == nil ? moves.origins[id] : try await self.origin(of: id, &moves)
        if let origin { moves.done[origin] = id }
        try await turnstile.write(ticket) { [store] in
            if let origin { try await Self.carryOver(from: origin, to: id, in: store) }
            // Write fingerprint last so an interrupted index is retried on the next scan.
            try await store.updateItem(id) { item in
                item.url = file.url
                item.siteName = folder.name
                item.sourceKind = text?.kind
                item.wordCount = words
                // Fall back to placeholder if extractor only returned the bare filename.
                let title = text?.metadata?.title.nonBlank?.trimmed
                item.title = title.flatMap { $0 == base ? nil : $0 } ?? placeholder
                if let authors = text?.metadata?.authors, !authors.isEmpty { item.authors = authors }
                item.stages[.text] = words == nil ? StageState(.skipped, message: "No readable text was found in this file.", at: now)
                    : StageState(.done, device: device, at: now)
                item.fingerprint = file.fingerprint
            }
        }
        fingerprints[id] = file.fingerprint
        rereads.remove(id)
        changed([id])
        return true
    }
}

// MARK: - Renamed and moved files

extension Coordinator {
    // Linked item IDs are path-derived, so renames create new IDs and require carrying over user data.
    struct Moves {
        var gone: Set<ItemID> = []
        // newID -> oldID
        var origins: [ItemID: ItemID] = [:]
        var isNew: Set<ItemID> = []
        // Lazily indexed contentHash -> unmatched gone IDs.
        var byContent: [String: [ItemID]]?
        // oldID -> newID
        var done: [ItemID: ItemID] = [:]
    }

    private func moves(in scan: FolderScan, from folder: String, known: Set<ItemID>, present: Set<ItemID>, root: URL) async throws -> Moves {
        var moves = Moves(), old: [FolderScan.Place] = [], new: [FolderScan.Place] = []
        for id in known.subtracting(present) {
            let item = try await store.detail(id)?.item
            guard scan.isComplete || item?.url.map({ FolderScan.isGone($0, in: root) }) == true else { continue }
            moves.gone.insert(id)
            if let url = item?.url, let fingerprint = item?.fingerprint { old.append(.init(id: id, path: url.path, fingerprint: fingerprint)) }
        }
        guard !moves.gone.isEmpty else { return moves }
        for file in scan.files {
            let id = Self.itemID(folder, file.path)
            // Missing fingerprint means a prior scan was interrupted; still treat as new.
            if known.contains(id) {
                if fingerprints[id] == nil { fingerprints[id] = try await store.detail(id)?.item.fingerprint }
                if fingerprints[id] != nil { continue }
            }
            moves.isNew.insert(id)
            new.append(.init(id: id, path: file.url.path, fingerprint: file.fingerprint))
        }
        moves.origins = FolderScan.pairs(old, new)
        return moves
    }

    // Match by fingerprint first, then content hash; copies don't match since originals aren't gone.
    private func origin(of id: ItemID, _ moves: inout Moves) async throws -> ItemID? {
        if let origin = moves.origins[id] { return origin }
        guard moves.isNew.contains(id), !moves.gone.isEmpty else { return nil }
        if moves.byContent == nil {
            var byContent: [String: [ItemID]] = [:]
            for old in moves.gone.subtracting(moves.origins.values).sorted() {
                if let text = try await store.text(old)?.markdown.nonBlank { byContent[Coding.hash(text), default: []].append(old) }
            }
            moves.byContent = byContent
        }
        guard moves.byContent?.isEmpty == false, let text = try await store.text(id)?.markdown else { return nil }
        let hash = Coding.hash(text)
        guard var found = moves.byContent?[hash], !found.isEmpty else { return nil }
        let origin = found.removeFirst()
        moves.byContent?[hash] = found
        return origin
    }

    // Preserve user data and existing summary across a rename.
    private static func carryOver(from old: ItemID, to new: ItemID, in store: any LibraryStoring) async throws {
        try await store.carryOver(from: old, to: new)
        guard let before = try await store.detail(old) else { return }
        if before.ai.summary != nil { try await store.updateAI(new) { if $0.summary == nil { $0 = before.ai } } }
        try await store.updateItem(new) { item in
            item.addedAt = before.item.addedAt
            item.linkedItemIDs = before.item.linkedItemIDs
            if let state = before.item.stages[.summary], item.stages[.summary] == nil { item.stages[.summary] = state }
        }
    }

    private func replaceIDs(_ moved: [ItemID: ItemID]) async {
        guard !moved.isEmpty, let rows = try? await store.rows(.all) else { return }
        for row in rows {
            guard !Task.isCancelled, let detail = try? await store.detail(row.id) else { continue }
            if let relevance = detail.ai.relevance, relevance.uses.contains(where: { $0.relatedItemIDs.contains { moved[$0] != nil } }) {
                try? await store.updateAI(row.id) { output in
                    guard var relevance = output.relevance else { return }
                    for i in relevance.uses.indices { relevance.uses[i].relatedItemIDs = relevance.uses[i].relatedItemIDs.map { moved[$0] ?? $0 } }
                    output.relevance = relevance
                }
            }
            if detail.idea?.drafts.contains(where: { $0.references.contains { moved[$0.id] != nil } }) == true {
                try? await store.updateIdea(row.id) { idea in for i in idea.drafts.indices { idea.drafts[i] = idea.drafts[i].replacing(moved) } }
            }
            if detail.item.linkedItemIDs.contains(where: { moved[$0] != nil }) {
                _ = try? await store.updateItem(row.id) { $0.linkedItemIDs = $0.linkedItemIDs.map { moved[$0] ?? $0 } }
            }
        }
    }
}

private extension IdeaDraft {
    func replacing(_ ids: [ItemID: ItemID]) -> IdeaDraft {
        func new(_ id: ItemID) -> ItemID { ids[id] ?? id }
        func points(_ points: [Point]) -> [Point] { points.map { Point(text: $0.text, origin: $0.origin, referenceIDs: $0.referenceIDs.map(new)) } }
        var draft = self
        draft.problem = points(problem); draft.approach = points(approach); draft.experiments = points(experiments); draft.openQuestions = points(openQuestions)
        draft.priorWork = priorWork.map { PriorWork(referenceID: new($0.referenceID), relation: $0.relation, difference: $0.difference) }
        draft.references = references.map { Reference(id: new($0.id), title: $0.title, authors: $0.authors, year: $0.year, url: $0.url) }
        return draft
    }
}

extension Item {
    // Encodes linked file size/mtime in attachments[0] and publishedAt (no local copy is stored).
    var fingerprint: Fingerprint? {
        get {
            guard linkedFolderID != nil, let file = attachments.first, let publishedAt else { return nil }
            return Fingerprint(bytes: file.bytes, seconds: Int(publishedAt.timeIntervalSince1970.rounded(.down)))
        }
        set {
            guard let newValue, let url else { return }
            attachments = [Attachment(kind: url.pathExtension.lowercased() == "pdf" ? .pdf : .document, fileName: url.lastPathComponent, bytes: newValue.bytes)]
            publishedAt = newValue.date
        }
    }
}
