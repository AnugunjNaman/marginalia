import CryptoKit
import Foundation
import MarginaliaCore

extension Coordinator {
    // MARK: - Files

    func addFiles(_ urls: [URL]) async throws -> [AddResult] {
        var results: [AddResult] = []
        var problem: (any Error)?
        for url in urls {
            do { results.append(try await addFile(url)) } catch { problem = problem ?? error }
        }
        if results.isEmpty, let problem { throw problem }
        return results
    }

    private func addFile(_ url: URL) async throws -> AddResult {
        let copy = try await ImportedFile(copying: url)
        let id = "research-" + copy.hash
        let kind: Attachment.Kind = Self.isPDF(url) ? .pdf : .document
        return try await lock.run(id) {
            defer { Self.discard(copy.folder) }
            let existing = try await self.store.detail(id)?.item
            if let existing, !existing.attachments.isEmpty {
                if existing.stages.values.contains(where: { $0.status == .failed }) { try await self.retryUnlocked(id) }
                return AddResult(id: id, category: .research, existed: true)
            }
            if existing == nil {
                try await self.store.create(Item(id: id, category: .research, title: copy.title, addedAt: self.clock.now(), updatedAt: self.clock.now(),
                                                 stages: [.text: StageState(.pending, device: self.device, at: self.clock.now())]))
            }
            do { _ = try await self.store.attach(copy.file, to: id, as: url.lastPathComponent, kind: kind) } catch {
                try? await self.store.delete(id)
                throw error
            }
            await self.changed([id])
            await self.restart(id, stages: [.text], level: .user)
            return AddResult(id: id, category: .research, existed: false)
        }
    }

    func runResearch(_ ticket: Ticket) async throws {
        try await readFile(ticket)
        try await summarize(ticket)
    }

    private func readFile(_ ticket: Ticket) async throws {
        var item = try await current(ticket).item
        guard item.linkedFolderID == nil else { return } // handled by folder scan
        if item.stages[.text]?.status == .done, isReady(.summary, item), (try? await store.text(item.id)) == nil {
            item = try await update(ticket) { $0.stages[.text] = StageState(.pending) }
        }
        guard isReady(.text, item) else { return }
        let name = item.attachments.first { $0.kind == .pdf || $0.kind == .document }?.fileName
        let placeholder = name.map { ($0 as NSString).deletingPathExtension } ?? item.title
        try await perform(.text, ticket, limit: 600) { [sources, store] in
            guard let name else { throw AppFailure(.notFound, "The file is missing. Add it again.") }
            return try await sources.text(ofFile: try await store.fileURL(ticket.id, name))
        } save: { text in
            guard !text.markdown.isBlank else { throw AppFailure(.unreadable, "No readable text was found in this file.") }
            try await self.write(ticket) { try await $0.saveText(ticket.id, text) }
            let words = text.wordCount
            return { item in
                item.sourceKind = text.kind
                item.wordCount = words
                if let found = text.metadata { item.merge(found, placeholder: placeholder, isBest: false) }
            }
        }
    }

    // MARK: - Brief

    /// Device-local state ensuring automatic brief generation runs at most once.
    struct AutoBrief: Codable {
        static let key = "autoBrief"
        var isDone = false
        var isWanted = false
        var attempts = 0
        // Model that permanently failed; avoids retrying until model changes.
        var failedModel: String?
    }

    private func changeAutoBrief(_ change: (inout AutoBrief) -> Void) async {
        var state = await autoBrief()
        change(&state)
        await store.setDeviceValue((try? Coding.encoder().encode(state)).map { String(decoding: $0, as: UTF8.self) }, for: AutoBrief.key)
    }

    private func autoBrief() async -> AutoBrief {
        guard let text = await store.deviceValue(AutoBrief.key) else { return AutoBrief() }
        return (try? Coding.decoder().decode(AutoBrief.self, from: Data(text.utf8))) ?? AutoBrief()
    }

    func forgetFailedBrief() async {
        if await autoBrief().failedModel != nil { await changeAutoBrief { $0.failedModel = nil; $0.attempts = 0 } }
    }

    func importFinished() async {
        let state = await autoBrief()
        // Unreadable brief (e.g. still syncing) still exists; don't overwrite.
        guard !state.isDone, state.failedModel == nil || state.failedModel != ai.model(for: .research),
              let brief = try? await store.brief(), brief.isBlank else { return }
        await changeAutoBrief { $0.isWanted = true }
        await submitBrief()
    }

    func submitBrief() async {
        guard ai.model(for: .research) != nil, network.isOnline, await autoBrief().isWanted else { return }
        await scheduler.submit("brief", level: .low, date: clock.now()) { await self.writeFirstBrief() }
    }

    private func writeFirstBrief() async {
        let state = await autoBrief(), model = ai.model(for: .research)
        guard state.isWanted, !state.isDone, let current = try? await store.brief() else { return }
        guard current.isBlank else { return await changeAutoBrief { $0.isWanted = false } }
        let edits = briefEdits
        do {
            let new = try await limited(3600, clock) { try await self.composeBrief(current: nil) }
            try await replaceBrief(current, with: new.text, from: new.folders, edits: edits)
            await changeAutoBrief { $0 = AutoBrief(isDone: true) }
        } catch {
            if Task.isCancelled { return }
            let failure = AppFailure(wrapping: error)
            await changeAutoBrief {
                $0.attempts += 1
                // Retry transient failures on next launch/reconnect; record permanent model failures.
                $0.isWanted = failure.kind.retriesAutomatically && $0.attempts < StageRules.maxAttempts
                if !$0.isWanted, !failure.kind.waitsForKey, failure != AIGate.nothingToRead { $0.failedModel = model }
            }
        }
    }

    func rewriteBrief() async throws -> String {
        let edits = briefEdits, current = try await store.brief()
        let new = try await limited(3600, clock) { try await self.composeBrief(current: current.nonBlank) }
        let result = try await replaceBrief(current, with: new.text, from: new.folders, edits: edits)
        await changeAutoBrief { $0 = AutoBrief(isDone: true) }
        return result
    }

    // Saves `new` only if the brief wasn't edited concurrently; returns the resulting brief.
    @discardableResult
    private func replaceBrief(_ old: String, with new: String, from folders: Set<String>, edits: Int) async throws -> String {
        let result = try await lock.run("brief") {
            let now = try await self.store.brief()
            guard await self.briefEdits == edits, now.trimmed == old.trimmed else { return now }
            // Record provenance before saving so a private brief is never persisted unattributed.
            await self.ai.writtenFrom.remember(folders, behind: new, keeping: old, .brief)
            try await self.store.saveBrief(new, basedOn: old)
            let saved = try await self.store.brief()
            await self.ai.writtenFrom.remember(folders, behind: saved, .brief)
            return saved
        }
        await briefChanged(from: old)
        return result
    }

    func saveBrief(_ text: String, basedOn: String?) async throws {
        briefEdits += 1
        let old = try await lock.run("brief") {
            let old = try? await self.store.brief()
            try await self.store.saveBrief(text, basedOn: basedOn)
            return old
        }
        await changeAutoBrief { $0 = AutoBrief(isDone: true) }
        await briefChanged(from: old)
    }

    private func briefChanged(from old: String?) async {
        // Only update/clear the hold marker if it matches the replaced brief; another hash may belong to a pending sync.
        if let old, let new = try? await store.brief(), new != old, (try? await store.heldBrief()) == Coding.hash(old) {
            // Whitespace-only edits keep the hold marker.
            try? await store.holdBrief(new.trimmed == old.trimmed ? Coding.hash(new) : nil)
        }
        await updateHold()
        hub.everything()
        await continueWaiting()
    }

    // Syncs the held-brief hash to other devices that don't have local linked-folder metadata.
    func updateHold() async {
        guard let brief = try? await store.brief(), !brief.isBlank, let sources = await ai.writtenFrom.sources(of: brief, .brief), !sources.isEmpty else { return }
        let hash = Coding.hash(brief), held = try? await store.heldBrief()
        do {
            if await ai.isFromPrivateFolder(brief) {
                guard held != hash else { return }
                // Attribute unknown-origin digests to these folders before a later edit can clear the hold marker.
                if let digest = try? await store.digest(), await ai.origin(of: digest) == .unknown {
                    await ai.writtenFrom.remember(sources, behind: digest.text, .digest)
                }
                try await store.holdBrief(hash)
            } else {
                guard held == hash else { return }
                try await store.holdBrief(nil)
            }
            hub.everything()
        } catch { log.error("The brief couldn't be marked for other devices yet: \(error.localizedDescription, privacy: .private)") }
    }

    // Treats unreadable brief or hold marker as .offline so stages retry automatically instead of seeing an empty brief.
    func readBrief() async throws -> (text: String, isHeld: Bool) {
        do {
            let brief = try await store.brief()
            return (brief, try await ai.isHeld(brief))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw AppFailure(.offline, (error as? AppFailure)?.message ?? "Your research brief can't be read yet.")
        }
    }

    func briefUsesPrivateFolder() async -> Bool {
        guard let brief = try? await store.brief() else { return false }
        return (try? await ai.isHeld(brief)) ?? true
    }

    private static let waitingKey = "waitingForBrief"

    func waitForBrief(_ ticket: Ticket) async throws {
        await store.setDeviceValue("yes", for: Self.waitingKey)
        try await skip(.relevance, ticket, AIGate.privateBrief.message)
    }

    func continueWaiting() async {
        guard await store.deviceValue(Self.waitingKey) != nil, let brief = try? await store.brief(), !brief.isBlank,
              (try? await ai.isHeld(brief)) == false, let rows = try? await store.rows(.all) else { return }
        for row in rows where row.category != .ideas && row.category != .research {
            guard let state = try? await store.detail(row.id)?.item.stages[.relevance],
                  state.status == .skipped, state.message == AIGate.privateBrief.message else { continue }
            try? await lock.run(row.id) { await self.restart(row.id, stages: [.relevance], level: .normal) }
        }
        await store.setDeviceValue(nil, for: Self.waitingKey)
    }

    private func composeBrief(current: String?) async throws -> (text: String, folders: Set<String>) {
        let sendable = await ai.sendableFolders()
        let rows = try await store.rows(.category(.research)).filter { $0.linkedFolderID.map(sendable.contains) ?? true }
        let folderOf = Dictionary(rows.compactMap { row in row.linkedFolderID.map { (row.id, $0) } }) { first, _ in first }
        let chosen = (rows.filter { $0.linkedFolderID == nil } + rows.filter { $0.linkedFolderID != nil }).prefix(80)
        var passages: [Passage] = []
        for row in chosen {
            try Task.checkCancellation()
            guard let text = try? await store.text(row.id)?.markdown, !text.isBlank else { continue }
            passages.append(Passage(itemID: row.id, title: row.title, category: .research, text: String(text.prefix(9000))))
        }
        let query = String((chosen.map(\.title) + [current ?? ""]).joined(separator: " ").prefix(1000))
        passages += (try? await store.passages(for: query, in: [.research], excluding: [], limit: 60)) ?? []
        let text = try await ai.researchBrief(from: passages, current: current)
        guard !text.isBlank else { throw AppFailure(.temporary, "The model returned an empty brief. Try again.") }
        // Carry forward linked-folder provenance from the previous brief.
        let earlier = if let current { (await ai.writtenFrom.sources(of: current, .brief) ?? []).intersection(sendable) } else { Set<String>() }
        return (text, earlier.union(passages.compactMap { folderOf[$0.itemID] }))
    }

    // MARK: - Outdated Relevance

    func outdated() async throws -> [ItemID] {
        guard let brief = try await store.brief().nonBlank else { return [] }
        let hash = Coding.hash(brief)
        var ids: [ItemID] = []
        for row in try await store.rows(.all) where row.category != .ideas && row.category != .research {
            switch try await judgement(row.id) {
            case .noSummary: continue
            case .against(let old) where old == hash: continue
            case .against, .never: ids.append(row.id)
            }
        }
        return ids
    }

    private func judgement(_ id: ItemID) async throws -> Judgement {
        if let known = judgements[id] { return known }
        let before = edits
        guard let detail = try await store.detail(id), detail.ai.summary != nil else { return .noSummary }
        if let state = detail.item.stages[.relevance]?.status, state == .pending || state == .running { return .noSummary }
        let result = detail.ai.relevance.map { Judgement.against($0.briefHash) } ?? .never
        if edits == before { judgements[id] = result }
        return result
    }

    func refreshOutdated() async throws {
        if let refreshing { return try await refreshing.value }
        let task = Task { try await refreshAll() }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private func refreshAll() async throws {
        guard network.isOnline else { throw AppFailure(.offline, "You're offline. Try again when you're connected.") }
        guard try await !ai.isHeld(store.brief()) else { throw AIGate.privateBrief }
        for id in try await outdated() {
            await scheduler.finished(id)
            try await lock.run(id) { await self.restart(id, stages: [.relevance], level: .low) }
            await scheduler.finished(id)
            guard let detail = try await store.detail(id), let state = detail.item.stages[.relevance],
                  state.status == .failed, let kind = state.failure, kind.waitsForKey else { continue }
            // Stop on key/quota errors and restore stage status so existing relevance remains visible.
            let hasOld = detail.ai.relevance != nil, now = clock.now()
            try await lock.run(id) {
                await self.interrupt(id)
                try await self.store.updateItem(id) {
                    $0.stages[.relevance] = hasOld ? StageState(.done, at: now) : StageState(.skipped, message: state.message, at: now)
                }
            }
            changed([id])
            throw AppFailure(kind, state.message ?? "The AI provider refused the request.")
        }
    }
}

/// Temporary local copy used while hashing and importing a file.
private struct ImportedFile: Sendable {
    let folder: URL
    let file: URL
    let hash: String
    var title: String { file.deletingPathExtension().lastPathComponent }

    init(copying url: URL) async throws {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        guard FolderScan.types.contains(url.pathExtension.lowercased()) else {
            throw AppFailure(.unreadable, "\(url.lastPathComponent) can't be read. Add a PDF, Markdown, text, LaTeX or BibTeX file.")
        }
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        file = folder.appending(path: url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: file)
            hash = try Self.hash(file)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func hash(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            hasher.update(data: data)
            return true
        }) {}
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
