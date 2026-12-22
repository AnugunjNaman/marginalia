import Foundation
import MarginaliaCore

extension Coordinator {
    // `key` deduplicates repeated imports of the same shared note.
    func addIdea(_ input: IdeaInput, at date: Date, level: Scheduler.Level, key: String? = nil) async throws -> AddResult {
        let stamp = DateFormatter.fixed("yyyyMMdd-HHmmss").string(from: date)
        let id = "idea-\(stamp)-\(key ?? String(UUID().uuidString.prefix(6)).lowercased())"
        let entryID = key ?? UUID().uuidString
        return try await lock.run(id) {
            let existed = await self.store.exists(id)
            if existed, try await self.store.detail(id)?.idea?.entries.contains(where: { $0.id == entryID }) == true {
                return AddResult(id: id, category: .ideas, existed: true)
            }
            if !existed {
                let pending = StageState(.pending, device: self.device, at: self.clock.now())
                var stages: [Stage: StageState] = [.draft: pending]
                if case .recording = input { stages[.transcript] = pending }
                let title = "Idea, " + DateFormatter.fixed("d MMM h:mm a").string(from: date)
                try await self.store.create(Item(id: id, category: .ideas, title: title, addedAt: date, updatedAt: self.clock.now(), stages: stages))
            }
            do { try await self.save(input, entryID: entryID, in: id, at: date) } catch {
                if !existed { try? await self.store.delete(id) }
                throw error
            }
            await self.changed([id])
            if let item = try await self.store.detail(id)?.item { await self.dispatch(item, level: level) }
            return AddResult(id: id, category: .ideas, existed: false)
        }
    }

    func addToIdea(_ id: ItemID, _ input: IdeaInput) async throws {
        if case .text(let text) = input, text.isBlank { return }
        try await lock.run(id) {
            guard let item = try await self.store.detail(id)?.item else { throw Self.gone }
            guard item.category == .ideas else { throw AppFailure(.other, "You can only add to an idea.") }
            await self.interrupt(id)
            var stages: Set<Stage> = [.draft]
            if case .recording = input { stages.insert(.transcript) }
            // Mark stages pending before saving so a crash still picks up the new entry.
            let device = self.device, now = self.clock.now()
            try await self.store.updateItem(id) { [stages] in for stage in stages { $0.stages[stage] = StageState(.pending, device: device, at: now) } }
            do { try await self.save(input, entryID: UUID().uuidString, in: id, at: now) } catch {
                _ = try? await self.store.updateItem(id) { $0.stages = item.stages }
                throw error
            }
            await self.restart(id, stages: stages, level: .user)
        }
    }

    private func save(_ input: IdeaInput, entryID: String, in id: ItemID, at date: Date) async throws {
        switch input {
        case .text(let text):
            try await store.updateIdea(id) { $0.entries.append(.init(id: entryID, createdAt: date, text: text.trimmed)) }
        case .recording(let file, let duration):
            let taken = Set(try await store.detail(id)?.item.attachments.map(\.fileName) ?? [])
            let base = "Recording " + DateFormatter.fixed("yyyy-MM-dd HH.mm.ss").string(from: date)
            let type = file.pathExtension.isEmpty ? "m4a" : file.pathExtension
            let name = (1...).lazy.map { $0 == 1 ? "\(base).\(type)" : "\(base) \($0).\(type)" }.first { !taken.contains($0) }!
            let audio = try await store.attach(file, to: id, as: name, kind: .audio)
            do {
                try await store.updateIdea(id) { idea in
                    guard !idea.entries.contains(where: { $0.audioFile == audio.fileName }) else { return }
                    idea.entries.append(.init(id: entryID, createdAt: date, audioFile: audio.fileName, duration: duration))
                }
            } catch {
                // Audio is already attached; `adoptRecordings` will register the entry on next run.
                log.error("Couldn't list a recording: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func runIdea(_ ticket: Ticket) async throws {
        try await adoptRecordings(ticket)
        try await transcribe(ticket)
        try await draft(ticket)
    }

    // Recover audio attachments whose idea entry wasn't saved before a crash.
    private func adoptRecordings(_ ticket: Ticket) async throws {
        let detail = try await current(ticket)
        let listed = Set(detail.idea?.entries.compactMap(\.audioFile) ?? [])
        let lost = detail.item.attachments.filter { $0.kind == .audio && !listed.contains($0.fileName) }.map(\.fileName)
        guard !lost.isEmpty else { return }
        let now = clock.now()
        try await write(ticket) {
            try await $0.updateIdea(ticket.id) { idea in
                for name in lost where !idea.entries.contains(where: { $0.audioFile == name }) { idea.entries.append(.init(createdAt: now, audioFile: name)) }
            }
        }
        try await update(ticket) { [device] in $0.stages[.transcript] = StageState(.pending, device: device, at: now) }
    }

    private func transcribe(_ ticket: Ticket) async throws {
        let detail = try await current(ticket)
        guard isReady(.transcript, detail.item) else { return }
        let entries = detail.idea?.entries ?? []
        try await perform(.transcript, ticket, limit: 1800) { [ai, store] in
            var silent: [String] = []
            var hasWords = entries.contains { !$0.text.isBlank }
            for entry in entries where entry.transcribedBy == nil {
                guard let name = entry.audioFile else { continue }
                let transcript = try await ai.transcribe(try await store.fileURL(ticket.id, name))
                if transcript.text.isBlank { silent.append(entry.id); continue }
                hasWords = true
                try await self.write(ticket) {
                    try await $0.updateIdea(ticket.id) { idea in
                        guard let index = idea.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                        idea.entries[index].text = transcript.text.trimmed
                        idea.entries[index].transcribedBy = transcript.by
                    }
                }
            }
            guard hasWords else { throw AppFailure(.unreadable, "No speech was heard. The recording is kept.") }
            guard !silent.isEmpty else { return }
            try await self.write(ticket) { [silent] in
                try await $0.updateIdea(ticket.id) { idea in
                    for i in idea.entries.indices where silent.contains(idea.entries[i].id) { idea.entries[i].transcribedBy = "No speech" }
                }
            }
        } save: { _ in { _ in } }
    }

    private func draft(_ ticket: Ticket) async throws {
        let detail = try await current(ticket)
        guard isReady(.draft, detail.item) else { return }
        let entries = (detail.idea?.entries ?? []).filter { !$0.text.isBlank }
        let entryIDs = entries.map(\.id), last = detail.idea?.drafts.last
        let coversAll = last.map { Set(entryIDs).isSubset(of: $0.entryIDs) } ?? false
        // Revise the last draft when new entries were added; regenerate from scratch on explicit redo.
        let previous = coversAll ? nil : last
        let gate = PartialGate(hub, ticket.id)
        defer { gate.close() }
        let isSaved = { (start: Date) in coversAll && last.map { $0.createdAt.timeIntervalSince(start) > -1 } == true }
        try await perform(.draft, ticket, limit: 3600, isSaved: isSaved) { [ai, contexts] in
            guard !entries.isEmpty else { throw AppFailure(.unreadable, "There is nothing in this idea yet.") }
            let brief = try await self.readBrief().text // AIGate strips held briefs
            let words = String(entries.map(\.text).joined(separator: "\n\n").prefix(2000))
            async let library = contexts.idea(detail, words: words, brief: brief)
            async let papers = self.searchPapers(for: entries, brief: brief)
            let found = try await papers
            let (context, own) = await library
            var seen: Set<ItemID> = []
            let request = IdeaRequest(entries: entries, previous: previous, context: context,
                                      candidates: (found + (previous?.references ?? []) + own).filter { seen.insert($0.id).inserted })
            var draft = try await ai.ideaDraft(request) { gate.send(.partialDraft(ticket.id, $0)) }
            draft.references = await contexts.completed(draft.references)
            return draft
        } save: { new in
            gate.close()
            var draft = new
            draft.createdAt = self.clock.now()
            draft.entryIDs = entryIDs
            if detail.idea?.drafts.contains(where: { $0.id == new.id }) == true { draft.id = UUID().uuidString }
            try await self.write(ticket) { [draft] in try await $0.updateIdea(ticket.id) { $0.drafts.append(draft) } }
            return { [title = draft.title.trimmed] in if !title.isEmpty { $0.title = title } }
        }
    }

    // Propagate missing-key errors (draft would fail anyway); swallow other search failures.
    private func searchPapers(for entries: [Idea.Entry], brief: String) async throws -> [Reference] {
        let queries: [String]
        do { queries = try await limited(600, clock) { [ai] in try await ai.searchQueries(for: entries, brief: brief) } } catch {
            if AppFailure(wrapping: error).kind.waitsForKey { throw error }
            return []
        }
        return await concurrently(queries.filter { !$0.isBlank }.prefix(4)) { [sources, clock] query in
            ((try? await limited(60, clock) { try await sources.searchArxiv(query, limit: 5) }) ?? []).prefix(5)
        }.flatMap(\.self)
    }

    func addReference(_ reference: Reference) async throws -> AddResult {
        // Fall back to deriving the arXiv ID from item ID (doesn't cover legacy IDs with slashes).
        let text = reference.url?.absoluteString ?? (reference.id.hasPrefix("arxiv-") ? String(reference.id.dropFirst(6)) : "")
        let result: AddResult
        if let item = try? await store.detail(reference.id)?.item {
            result = AddResult(id: item.id, category: item.category, existed: true)
        } else {
            guard let link = Link(text) else { throw AppFailure(.other, "This reference has no link to add.") }
            result = try await file(link, at: clock.now(), level: .user, title: reference.title, authors: reference.authors)
        }
        for row in (try? await store.rows(.category(.ideas))) ?? [] {
            guard let idea = try? await store.detail(row.id)?.idea,
                  idea.drafts.contains(where: { $0.references.contains { $0.id == reference.id } }) else { continue }
            try? await connect(row.id, to: result.id)
            try? await connect(result.id, to: row.id)
        }
        return result
    }
}

extension DateFormatter {
    static func fixed(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }
}
