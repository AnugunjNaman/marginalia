import Foundation
import MarginaliaCore
import OSLog
import Synchronization

/// Orchestrates per-item processing pipelines, scheduling, and cross-device claims.
actor Coordinator {
    let store: any LibraryStoring
    let sources: any SourceReading
    let ai: AIGate
    let contexts: ContextBuilder
    let device: String
    let clock: EngineClock
    let hub: ChangeHub
    let scheduler: Scheduler
    let lock = KeyedLock()
    let turnstile = Turnstile()
    let log = Logger(subsystem: "me.anugunj.marginalia", category: "engine")

    private(set) var network = NetworkState()
    private var retryAt: [ItemID: [Stage: Date]] = [:]
    private var parked: [ItemID: Readiness] = [:]
    var parkedIDs: Set<ItemID> { Set(parked.keys) }
    private var wake: (date: Date, task: Task<Void, Never>)?
    // Incremented on resume() so a late background pause can't stop foreground work.
    private var visit = 0
    private var drains: [UUID: Task<Bool, Never>] = [:]

    // Research
    var pendingImports: Set<ItemID> = []
    var briefEdits = 0
    var refreshing: Task<Void, any Error>?
    enum Judgement { case noSummary, never, against(String) }
    // Cached per-item brief hashes to avoid re-reading ai.json.
    var judgements: [ItemID: Judgement] = [:]
    var edits = 0

    // Library digest
    var drainDeadline: Date?

    // Linked folders
    var fingerprints: [ItemID: Fingerprint] = [:]
    var mainTexFiles: [String: (Fingerprint, Bool)] = [:]
    var rereads: Set<ItemID> = []

    init(store: any LibraryStoring, sources: any SourceReading, ai: any AIWriting, device: String,
         clock: EngineClock, hub: ChangeHub, limit: Int) {
        self.store = store; self.sources = sources; self.ai = AIGate(ai, store); contexts = ContextBuilder(ai: self.ai, store: store); self.device = device
        self.clock = clock; self.hub = hub; scheduler = Scheduler(limit: limit)
    }

    // MARK: - Dispatch

    func rules(_ id: ItemID) -> StageRules {
        StageRules(now: clock.now(), network: network, device: device, retryAt: retryAt[id] ?? [:])
    }

    func isReady(_ stage: Stage, _ item: Item) -> Bool { rules(item.id).readiness(stage, item) == .ready }

    func dispatch(_ item: Item, level: Scheduler.Level) async {
        let id = item.id
        switch rules(id).disposition(item) {
        case .ready:
            parked[id] = nil
            if item.category == .research, isReady(.text, item) { pendingImports.insert(id) }
            await scheduler.submit(id, level: level, date: item.addedAt) { await self.run(id) }
        case .user, .blocked, .settled: parked[id] = nil
        case let reason: parked[id] = reason
        }
        armWake()
    }

    private func dispatch(_ id: ItemID, level: Scheduler.Level) async {
        if let item = try? await store.detail(id)?.item { await dispatch(item, level: level) } else { parked[id] = nil }
    }

    private func run(_ id: ItemID) async {
        parked[id] = nil
        let ticket = await turnstile.ticket(for: id)
        var before: [Stage: StageState]?
        do {
            try Task.checkCancellation()
            guard let item = try await store.detail(id)?.item else { return }
            if rules(id).disposition(item) == .ready { before = item.stages }
            switch item.category {
            case .arxiv, .blogs, .tweets: try await runLink(item, ticket)
            case .ideas: try await runIdea(ticket)
            case .research: try await runResearch(ticket)
            }
        } catch is CancellationError {
            return await release(ticket)
        } catch {
            // Avoid tight retry loops on storage errors; wait for next resume or manual retry.
            log.error("Work on an item stopped: \(error.localizedDescription, privacy: .private)")
            return await release(ticket)
        }
        await settle(id, before)
    }

    private func settle(_ id: ItemID, _ before: [Stage: StageState]?) async {
        let found = try? await store.detail(id)?.item
        guard !Task.isCancelled else { return } // superseded by a newer run
        guard let item = found else { parked[id] = nil; retryAt[id] = nil; return }
        if rules(id).disposition(item) == .ready {
            // Re-check in 5s only if stages progressed; otherwise avoid spinning.
            parked[id] = item.stages == before ? nil : .until(clock.now().addingTimeInterval(5))
            armWake()
        } else {
            await dispatch(item, level: .normal)
        }
        if item.category == .research, pendingImports.remove(id) != nil, pendingImports.isEmpty { await importFinished() }
        if item.stages[.summary]?.status == .done { await considerDigest() }
    }

    // MARK: - Waking & Events

    private func armWake() {
        let dates = parked.values.compactMap { if case .until(let date) = $0 { date } else { nil } }
        guard let first = dates.min() else { wake?.task.cancel(); wake = nil; return }
        if let wake, wake.date == first { return }
        wake?.task.cancel()
        let delay = first.timeIntervalSince(clock.now())
        wake = (first, Task { [clock, weak self] in
            guard (try? await clock.sleep(delay)) != nil, !Task.isCancelled else { return }
            await self?.wakeDue()
        })
    }

    private func wakeDue() async {
        wake = nil
        let now = clock.now()
        for (id, reason) in parked { if case .until(let date) = reason, date <= now { await dispatch(id, level: .normal) } }
        armWake()
    }

    func networkChanged(_ new: NetworkState) async {
        let old = network
        network = new
        let isBack = new.isOnline && !old.isOnline
        guard isBack || (old.isConstrained && !new.isConstrained) else { return }
        for id in Array(parked.keys) {
            guard let item = try? await store.detail(id)?.item else { parked[id] = nil; continue }
            if isBack { forgiveOffline(item) }
            await dispatch(item, level: .normal)
        }
        if isBack { await submitBrief(); await considerDigest() }
    }

    private func forgiveOffline(_ item: Item) {
        for (stage, state) in item.stages where state.status == .failed && state.failure == .offline {
            retryAt[item.id, default: [:]][stage] = .distantPast
        }
    }

    func storeChanged(_ change: StoreChange) async {
        switch change {
        case .items(let ids):
            changed(ids)
            for id in ids where parked[id] != nil { await dispatch(id, level: .normal) }
        case .everything:
            judgements = [:]
            edits += 1
            hub.everything()
            for id in Array(parked.keys) { await dispatch(id, level: .normal) }
            await continueWaiting() // brief may have changed or been unheld remotely
        }
    }

    func changed(_ ids: Set<ItemID>) {
        edits += 1
        for id in ids { judgements[id] = nil }
        hub.items(ids)
    }

    // MARK: - Lifecycle

    // Foreground entry: cancels active background drains.
    func resume() async {
        visit += 1
        drains.values.forEach { $0.cancel() }
        drainDeadline = nil
        await takeUpWork()
    }

    private func takeUpWork() async {
        await scheduler.unpause(for: visit)
        do { try await store.refresh() } catch { log.error("Refresh failed: \(error.localizedDescription, privacy: .private)") }
        await updateHold()
        for item in await unfinished() {
            forgiveOffline(item)
            // Retry needsKey failures if a model is now configured.
            let answered = item.stages.filter { stage, state in
                state.status == .failed && state.failure == .needsKey && Self.task(of: stage).map(ai.hasModel) == true
            }
            if answered.isEmpty { await dispatch(item, level: .normal) }
            else { await restartLocked(item.id, stages: Set(answered.keys)) }
        }
        await rescanFolders()
        await submitBrief()
        await continueWaiting()
        await considerDigest()
    }

    // Include busy rows because the store cannot distinguish this device's abandoned claims from live ones.
    private func unfinished() async -> [Item] {
        var items = Dictionary(((try? await store.unfinished()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for row in (try? await store.rows(.all)) ?? [] where items[row.id] == nil {
            switch row.activity {
            case .working, .waiting: items[row.id] = try? await store.detail(row.id)?.item
            case .idle, .failed: continue
            }
        }
        return items.values.sorted { $0.addedAt > $1.addedAt }
    }

    func pause() async { await pause(during: visit) }

    private func pause(during visit: Int) async {
        guard visit == self.visit else { return }
        wake?.task.cancel(); wake = nil
        await scheduler.pause(during: visit)
    }

    /// Runs pending work until idle or `deadline`; cancellation or `resume()` stops waiting without cancelling in-flight work.
    func drain(deadline: Date) async -> Bool {
        let key = UUID(), visit = visit
        let work = Task { await drain(deadline: deadline, during: visit) }
        drains[key] = work
        defer { drains[key] = nil }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private func drain(deadline: Date, during visit: Int) async -> Bool {
        let time = deadline.timeIntervalSince(clock.now())
        if visit == self.visit { drainDeadline = deadline }
        defer { if drainDeadline == deadline { drainDeadline = nil } }
        guard time > 0, let isDone = try? await limited(time, clock, { await self.finishAll(before: deadline) }) else {
            if !Task.isCancelled { await pause(during: visit) }
            return false
        }
        // Let an idle digest use leftover drain time without affecting the return value.
        if await scheduler.isBusy(Self.digestKey) {
            _ = try? await limited(max(0, deadline.timeIntervalSince(clock.now())), clock) { await self.scheduler.finished(Self.digestKey) }
            if await scheduler.isBusy(Self.digestKey), !Task.isCancelled { await pause(during: visit) }
        }
        return isDone
    }

    private func finishAll(before deadline: Date) async -> Bool {
        await takeUpWork()
        while !Task.isCancelled {
            await scheduler.idle()
            var next: Date?
            for case .until(let date) in parked.values { next = min(next ?? date, date) }
            guard let next, next < deadline else { break }
            guard (try? await clock.sleep(next.timeIntervalSince(clock.now()))) != nil else { break }
            await wakeDue()
        }
        return !parked.values.contains { $0 != .key }
    }

    // MARK: - Stage Execution

    func current(_ ticket: Ticket) async throws -> ItemDetail {
        try Task.checkCancellation()
        guard let detail = try await store.detail(ticket.id) else { throw CancellationError() }
        return detail
    }

    /// Guards writes with `turnstile` and runs unstructured so pausing doesn't discard paid work.
    @discardableResult
    func write<T: Sendable>(_ ticket: Ticket, _ body: @escaping @Sendable (any LibraryStoring) async throws -> T) async throws -> T {
        let result = try await Task { [turnstile, store] in
            try await turnstile.write(ticket) {
                guard await store.exists(ticket.id) else { throw CancellationError() }
                return try await body(store)
            }
        }.value
        changed([ticket.id])
        return result
    }

    @discardableResult
    func update(_ ticket: Ticket, _ change: @escaping @Sendable (inout Item) -> Void) async throws -> Item {
        try await write(ticket) { try await $0.updateItem(ticket.id, change) }
    }

    /// Claims and runs `stage` with heartbeat and timeout; skips work if `isSaved` indicates an interrupted run already persisted its output.
    func perform<T: Sendable>(
        _ stage: Stage, _ ticket: Ticket, limit: TimeInterval, isSaved: (Date) -> Bool = { _ in false },
        discard: (@Sendable (T) -> Void)? = nil, work: @escaping @Sendable () async throws -> T,
        save: (T) async throws -> (@Sendable (inout Item) -> Void)
    ) async throws {
        guard let prior = try await claim(stage, ticket) else { return }
        let device = device, now = clock.now
        if prior.status == .running, let start = prior.at, isSaved(start) {
            try await update(ticket) { $0.stages[stage] = StageState(.done, device: device, at: now()) }
            return
        }
        let heartbeat = heartbeat(stage, ticket)
        defer { heartbeat.cancel() }
        do {
            let change = try await save(try await limited(limit, clock, discard: discard, work))
            try await update(ticket) {
                change(&$0)
                $0.stages[stage] = StageState(.done, device: device, at: now())
            }
            retryAt[ticket.id]?[stage] = nil
        } catch {
            if Task.isCancelled { throw CancellationError() }
            try await fail(stage, ticket, AppFailure(wrapping: error), attempts: prior.attempts)
        }
    }

    private func claim(_ stage: Stage, _ ticket: Ticket) async throws -> StageState? {
        try Task.checkCancellation()
        let now = clock.now(), device = device
        let prior = Mutex<StageState?>(nil)
        try await update(ticket) { item in
            guard let state = item.stages[stage], state.status != .done, state.status != .skipped,
                  StageRules.otherDeviceUntil(item, device: device, now: now) == nil else { return prior.withLock { $0 = nil } }
            prior.withLock { $0 = state }
            item.stages[stage] = StageState(.running, attempts: state.attempts, device: device, at: now)
        }
        return prior.withLock { $0 }
    }

    private func heartbeat(_ stage: Stage, _ ticket: Ticket) -> Task<Void, Never> {
        Task { [clock, device] in
            while (try? await clock.sleep(StageRules.claimLife / 3)) != nil, !Task.isCancelled {
                _ = try? await update(ticket) {
                    if $0.stages[stage]?.status == .running, $0.stages[stage]?.device == device { $0.stages[stage]?.at = clock.now() }
                }
            }
        }
    }

    func fail(_ stage: Stage, _ ticket: Ticket, _ failure: AppFailure, attempts: Int) async throws {
        // Count .offline against maxAttempts only when the OS reports online.
        let counts = failure.kind == .temporary || (failure.kind == .offline && network.isOnline)
        let attempts = attempts + (counts ? 1 : 0), now = clock.now(), device = device
        if counts, attempts < StageRules.maxAttempts {
            let wait = max(StageRules.backoff(attempts) * .random(in: 0.8...1.25), failure.retryAfter ?? 0)
            retryAt[ticket.id, default: [:]][stage] = now.addingTimeInterval(wait)
        } else {
            retryAt[ticket.id]?[stage] = nil
        }
        try await update(ticket) {
            $0.stages[stage] = StageState(.failed, message: failure.message, failure: failure.kind, attempts: attempts, device: device, at: now)
        }
    }

    func skip(_ stage: Stage, _ ticket: Ticket, _ message: String) async throws {
        try await update(ticket) { [now = clock.now()] in $0.stages[stage] = StageState(.skipped, message: message, at: now) }
    }

    // Release this device's running claims back to pending.
    private func release(_ ticket: Ticket) async {
        _ = try? await update(ticket) { [device, clock] item in
            guard item.stages.values.contains(where: { $0.status == .running && $0.device == device }) else { return }
            for (stage, state) in item.stages where state.device == device {
                item.stages[stage]?.device = nil
                if state.status == .running { item.stages[stage] = StageState(.pending, attempts: state.attempts, at: clock.now()) }
            }
        }
    }

    // MARK: - Restart & Deletion

    // Cancels work and revokes write ticket so no in-flight write can land afterward.
    func interrupt(_ id: ItemID) async {
        await scheduler.cancel(id)
        await turnstile.revoke(id)
        parked[id] = nil; retryAt[id] = nil
        pendingImports.remove(id)
        armWake()
    }

    func restart(_ id: ItemID, stages: Set<Stage>, level: Scheduler.Level, interrupting: Bool = true) async {
        if interrupting { await interrupt(id) }
        let device = device, now = clock.now()
        do {
            let item = try await update(turnstile.ticket(for: id)) { item in
                if interrupting {
                    // Clear prior device claims when interrupting.
                    for stage in item.stages.keys {
                        item.stages[stage]?.device = nil
                        if item.stages[stage]?.status == .running { item.stages[stage]?.status = .pending }
                    }
                }
                for stage in stages { item.stages[stage] = StageState(.pending, device: device, at: now) }
            }
            await dispatch(item, level: level)
        } catch { log.error("Couldn't restart an item: \(error.localizedDescription, privacy: .private)") }
    }

    private func restartLocked(_ id: ItemID, stages: Set<Stage>) async {
        try? await lock.run(id) { await self.restart(id, stages: stages, level: .normal) }
    }

    func retry(_ id: ItemID) async throws {
        try await lock.run(id) { try await self.retryUnlocked(id) }
    }

    func retryUnlocked(_ id: ItemID) async throws {
        guard let item = try await store.detail(id)?.item else { throw Self.gone }
        let isBriefEmpty = (try? await store.brief())?.isBlank ?? false
        let stuck = item.stages.filter { $0.value.status == .failed || ($0.key == .relevance && $0.value.status == .skipped && !isBriefEmpty) }
        if stuck.isEmpty { return await dispatch(item, level: .user) }
        await restart(id, stages: Set(stuck.keys), level: .user, interrupting: !(await scheduler.isBusy(id)))
    }

    func redo(_ id: ItemID, from stage: Stage) async throws {
        try await lock.run(id) {
            guard let detail = try await self.store.detail(id) else { throw Self.gone }
            let item = detail.item
            let order: [Stage] = switch item.category {
            case .arxiv, .blogs, .tweets: [.metadata, .text, .pdf, .summary, .relevance].filter { $0 != .pdf || item.stages[.pdf] != nil }
            case .ideas: [.transcript, .draft].filter { $0 == .draft || detail.idea?.entries.contains { $0.audioFile != nil } == true }
            case .research: [.text, .summary]
            }
            guard let index = order.firstIndex(of: stage) else { throw AppFailure(.other, "This item doesn't have that step.") }
            if stage == .summary, await !self.ai.maySend(item) { throw AIGate.refusal }
            if item.linkedFolderID != nil, stage == .text { return await self.reread(item) }
            var stages = Set(order[index...])
            // Research items are summarized only on explicit request.
            if item.category == .research, stage == .text, item.stages[.summary] == nil { stages.remove(.summary) }
            for earlier in order[..<index] where item.stages[earlier]?.status == .failed { stages.insert(earlier) }
            if stage == .transcript {
                // Keep existing transcript text until re-transcription succeeds.
                await self.interrupt(id)
                try await self.store.updateIdea(id) { idea in
                    for i in idea.entries.indices where idea.entries[i].audioFile != nil { idea.entries[i].transcribedBy = nil }
                }
            }
            await self.restart(id, stages: stages, level: .user)
        }
    }

    func delete(_ id: ItemID) async throws {
        try await lock.run(id) {
            if try await self.store.detail(id)?.item.linkedFolderID != nil {
                throw AppFailure(.other, "This file is in a linked folder. Remove it there, or unlink the folder.")
            }
            try await self.remove(id)
        }
    }

    func remove(_ id: ItemID) async throws {
        await interrupt(id)
        try await store.delete(id)
        fingerprints[id] = nil
        changed([id])
        await considerDigest()
    }

    // MARK: - Keys

    static func task(of stage: Stage) -> AITask? {
        switch stage {
        case .summary: .reading
        case .relevance: .research
        case .draft: .ideas
        case .transcript: .transcription
        case .metadata, .text, .pdf: nil
        }
    }

    // Re-queues work waiting on keys/models; nil task retries all.
    func keyChanged(for task: AITask?) async {
        var ids = Set(parked.filter { $0.value == .key }.keys)
        for row in (try? await store.rows(.all)) ?? [] {
            switch row.activity {
            case .waiting, .failed: ids.insert(row.id)
            case .idle, .working: continue
            }
        }
        for id in ids {
            guard let item = try? await store.detail(id)?.item else { continue }
            let stages = item.stages.filter { stage, state in
                state.status == .failed && state.failure?.waitsForKey == true && (task == nil || Self.task(of: stage) == task)
            }
            if !stages.isEmpty { await restartLocked(id, stages: Set(stages.keys)) }
        }
        if task == nil || task == .research {
            await store.setDeviceValue(nil, for: DigestFailure.key)
            await forgetFailedBrief()
            await considerDigest()
        }
        if task == nil || task == .research, ((try? await store.rows(.category(.research))) ?? []).isEmpty == false { await importFinished() }
    }

    static let gone = AppFailure(.notFound, "This item is no longer in the library.")
}
