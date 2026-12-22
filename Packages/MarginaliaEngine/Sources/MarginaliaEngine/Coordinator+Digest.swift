import Foundation
import MarginaliaCore
import Synchronization

extension Coordinator {
    static let digestKey = "digest"
    // Minimum remaining background drain time required to start a digest.
    private static let digestTime: TimeInterval = 120

    func considerDigest() async {
        guard network.isOnline, ai.hasModel(for: .research) else { return }
        await scheduler.submit(Self.digestKey, level: .idle, date: clock.now()) { await self.updateDigest() }
    }

    // Cancel only if the digest or brief became private; otherwise let in-flight paid work finish.
    func stopPrivateDigest() async {
        var isPrivate = await briefUsesPrivateFolder()
        if !isPrivate, let digest = try? await store.digest() { isPrivate = await ai.origin(of: digest) == .spoiled }
        guard isPrivate else { return }
        await scheduler.cancel(Self.digestKey)
        await turnstile.revoke(Self.digestKey)
    }

    struct DigestPlan {
        // Previous digest to extend when cards exceed one batch.
        var base: LibraryDigest?
        var batches: [[LibraryCard]]
        var state: Set<ItemID>
        // Deterministic anchor candidates shared across devices regardless of model context size.
        var oldest: [ItemID]
    }

    func digestPlan() async -> DigestPlan? {
        let access = await ai.access()
        guard access.isKnown, let all = try? await store.cards() else { return nil }
        let saved: LibraryDigest?
        do { saved = try await store.digest() } catch { return nil }
        // Exclude device-local linked files so multiple devices don't fight over the digest.
        let cards = all.filter { access.allowed.contains($0.id) && !access.linked.contains($0.id) }
        let state = Set(cards.map(\.id)), old = Set(saved?.itemIDs ?? [])
        let gone = old.subtracting(state)
        var isSpoiled = !old.isDisjoint(with: access.hidden)
        if let saved, !isSpoiled { isSpoiled = await ai.origin(of: saved) == .spoiled }
        if let saved, !saved.text.isBlank, !isSpoiled {
            guard state.subtracting(old).count + gone.count >= 10 else { return nil }
            // Missing cards whose items still exist indicate an incomplete sync; defer.
            for id in gone where await store.exists(id) { return nil }
        }
        guard await hasEnoughSummaries(cards) else { return nil }
        let budget = ai.contextTokens(for: .research) * 3 / 10
        let fits = cards.reduce(0) { $0 + Self.tokens($1) } < budget
        // Rebuild from scratch if everything fits or >=10 items were removed.
        var base = fits || gone.count >= 10 ? nil : saved
        if let digest = base, await !ai.isUsable(digest, access) { base = nil }
        base?.itemIDs.removeAll(where: gone.contains)
        return DigestPlan(base: base, batches: Self.batches(base == nil ? cards : cards.filter { !old.contains($0.id) }, budget: budget),
                          state: state, oldest: cards.prefix(20).map(\.id))
    }

    private func hasEnoughSummaries(_ cards: [LibraryCard]) async -> Bool {
        guard cards.count >= 8 else { return false }
        // Non-empty keyTerms imply a summary exists, avoiding detail reads.
        var count = cards.count { !$0.keyTerms.isEmpty }
        for card in cards where count < 8 && card.keyTerms.isEmpty {
            if let detail = try? await store.detail(card.id), detail.ai.summary != nil { count += 1 }
        }
        return count >= 8
    }

    static func tokens(_ card: LibraryCard) -> Int {
        let text = card.title.utf8.count + card.gist.utf8.count + card.keyTerms.reduce(0) { $0 + $1.utf8.count + 2 } + card.projects.reduce(0) { $0 + $1.utf8.count + 2 }
        return (text + 30) / 3
    }

    static func batches(_ cards: [LibraryCard], budget: Int) -> [[LibraryCard]] {
        var batches: [[LibraryCard]] = [], room = 0
        for card in cards {
            let size = tokens(card)
            if batches.isEmpty || room < size { batches.append([]); room = budget }
            batches[batches.count - 1].append(card)
            room -= size
        }
        return batches
    }

    private func updateDigest() async {
        let now = clock.now(), failure = await DigestFailure.load(store)
        let earlier = failure?.model == ai.model(for: .research) ? failure : nil
        if let until = earlier?.until, now < until { return }
        if let drainDeadline, drainDeadline.timeIntervalSince(now) < Self.digestTime { return }
        let ticket = await turnstile.ticket(for: Self.digestKey)
        guard !Task.isCancelled, let first = await digestPlan(), earlier?.isStillTrue(of: first.state) != true, let claim = await claimDigest(first, ticket) else { return }
        // Re-check after claiming in case another device finished first.
        if let plan = await digestPlan() { await write(plan, ticket, attempts: earlier?.attempts ?? 0) }
        claim.heartbeat.cancel()
        await claim.heartbeat.value // ensure no heartbeat write lands after release
        // Unstructured so release runs even if this task was cancelled.
        if let anchor = claim.anchor { await Task { await self.releaseDigest(anchor, ticket) }.value }
    }

    private func write(_ plan: DigestPlan, _ ticket: Ticket, attempts: Int) async {
        let model = ai.model(for: .research) ?? ""
        do {
            // Defer if the brief is temporarily unreadable; AIGate strips held briefs.
            guard let (brief, isHeld) = try? await readBrief() else { return }
            var digest = plan.base, sources: Set<String> = []
            if !isHeld, !brief.isBlank { sources = await (ai.writtenFrom.sources(of: brief, .brief) ?? []).union([WrittenFrom.brief(Coding.hash(brief))]) }
            if let base = digest { sources.formUnion(await ai.writtenFrom.sources(of: base.text, .digest) ?? [WrittenFrom.unknown]) }
            for batch in plan.batches {
                let covered = (digest?.itemIDs ?? []) + batch.map(\.id)
                var next = try await limited(3600, clock) { [ai, digest] in try await ai.libraryDigest(batch, brief: brief, current: digest) }
                guard !next.text.isBlank else { throw AppFailure(.temporary, "The model returned an empty digest.") }
                next.itemIDs = covered
                next.at = clock.now()
                await ai.writtenFrom.remember(sources, behind: next.text, keeping: (try? await store.digest())?.text, .digest)
                // Save after each batch via unstructured task so pausing doesn't discard paid work.
                try await Task { [turnstile, store, next] in try await turnstile.write(ticket) { try await store.saveDigest(next) } }.value
                try Task.checkCancellation()
                digest = next
                hub.everything()
            }
            await store.setDeviceValue(nil, for: DigestFailure.key)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            let failure = AppFailure(wrapping: error)
            log.error("The library digest wasn't written: \(failure.message, privacy: .private)")
            // No timer scheduled; retried on the next change or launch after `until`.
            let now = clock.now()
            var note = DigestFailure(model: model, attempts: attempts + 1)
            if failure.kind.waitsForKey { note.until = now.addingTimeInterval(24 * 3600) } // cleared when key/model changes
            else if failure.kind.retriesAutomatically, note.attempts < StageRules.maxAttempts {
                note.until = now.addingTimeInterval(max(60 * StageRules.backoff(note.attempts), failure.retryAfter ?? 0))
            } else { note.items = DigestFailure.short(plan.state) }
            await note.save(store)
        }
    }

    // Lease the digest by stamping a finished stage on the oldest shared item; returns nil if another device holds it.
    private func claimDigest(_ plan: DigestPlan, _ ticket: Ticket) async -> (anchor: Ticket?, heartbeat: Task<Void, Never>)? {
        for id in plan.oldest {
            guard let stages = try? await store.detail(id)?.item.stages, !stages.isEmpty else { continue }
            let anchor = await turnstile.ticket(for: id), isMine = Mutex(false)
            _ = try? await update(anchor) { [device, now = clock.now()] item in
                let isFree = StageRules.otherDeviceUntil(item, device: device, now: now) == nil
                isMine.withLock { $0 = isFree }
                if isFree { Self.stamp(&item, device, now) }
            }
            guard isMine.withLock({ $0 }) else { return nil }
            return (anchor, Task { [clock, device] in
                while (try? await clock.sleep(StageRules.claimLife / 3)) != nil, !Task.isCancelled {
                    _ = try? await turnstile.write(ticket) { try await self.update(anchor) { Self.stamp(&$0, device, clock.now()) } }
                }
            })
        }
        return (nil, Task {})
    }

    private func releaseDigest(_ anchor: Ticket, _ ticket: Ticket) async {
        // Skip release if a newer ticket revoked this run.
        _ = try? await turnstile.write(ticket) { [device] in
            try await self.update(anchor) { item in for (stage, state) in item.stages where state.device == device && state.status == .done { item.stages[stage]?.device = nil } }
        }
    }

    private static func stamp(_ item: inout Item, _ device: String, _ now: Date) {
        guard let stage = item.stages.keys.min(by: { $0.rawValue < $1.rawValue }) else { return }
        item.stages[stage]?.device = device
        item.stages[stage]?.at = now
    }
}

/// Device-local backoff record to avoid retrying failed digests on every launch.
struct DigestFailure: Codable {
    static let key = "digestFailure"
    var model: String
    var attempts: Int
    var until: Date?
    // Compact fingerprint of item IDs that permanently failed.
    var items: String?

    func isStillTrue(of state: Set<ItemID>) -> Bool {
        guard let items else { return false }
        return Self.split(items).symmetricDifference(Self.split(Self.short(state))).count < 10
    }

    // 6-char hash prefix per item to keep device storage compact.
    static func short(_ ids: Set<ItemID>) -> String { ids.map { String(Coding.hash($0).prefix(6)) }.sorted().joined() }

    private static func split(_ text: String) -> Set<Substring> {
        var parts: Set<Substring> = [], rest = text[...]
        while !rest.isEmpty { parts.insert(rest.prefix(6)); rest = rest.dropFirst(6) }
        return parts
    }

    static func load(_ store: any LibraryStoring) async -> DigestFailure? {
        guard let text = await store.deviceValue(key) else { return nil }
        return try? Coding.decoder().decode(DigestFailure.self, from: Data(text.utf8))
    }

    func save(_ store: any LibraryStoring) async {
        await store.setDeviceValue((try? Coding.encoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }, for: Self.key)
    }
}
