import Foundation

/// Bounded-concurrency job queue prioritized by level, then date descending; deduplicates by key.
actor Scheduler {
    enum Level: Int, Sendable, Comparable {
        // Runs only when no other jobs are active; excluded from `isIdle`.
        case idle
        case low, normal, user
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }
    private struct Job {
        var level: Level
        var date: Date
        var order: Int
        var work: @Sendable () async -> Void
        func isBefore(_ other: Job) -> Bool {
            if level != other.level { return level > other.level }
            if date != other.date { return date > other.date }
            return order < other.order
        }
    }

    private let limit: Int
    private var waiting: [String: Job] = [:]
    private var running: [String: (token: Int, level: Level, task: Task<Void, Never>)] = [:]
    // Pending re-run requested while key is active.
    private var again: [String: Job] = [:]
    private var isPaused = false
    // Monotonic foreground generation; stale `pause(during:)` calls are ignored.
    private var visit = 0
    private var counter = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var doneWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(limit: Int) { self.limit = limit }

    var isIdle: Bool { waiting.values.allSatisfy { $0.level == .idle } && running.values.allSatisfy { $0.level == .idle } }
    func isBusy(_ key: String) -> Bool { running[key] != nil || waiting[key] != nil }
    func isRunning(_ key: String) -> Bool { running[key] != nil }

    func submit(_ key: String, level: Level, date: Date, _ work: @escaping @Sendable () async -> Void) {
        counter += 1
        let job = Job(level: level, date: date, order: counter, work: work)
        if running[key] != nil {
            if again[key].map({ $0.level < level }) ?? true { again[key] = job }
        } else {
            if waiting[key].map({ $0.level < level }) ?? true { waiting[key] = job }
            startNext()
        }
    }

    func finished(_ key: String) async {
        while isBusy(key) { await withCheckedContinuation { doneWaiters[key, default: []].append($0) } }
    }

    func idle() async {
        while !isIdle { await withCheckedContinuation { idleWaiters.append($0) } }
    }

    // Removes key immediately so a cancelled job frees its concurrency slot right away.
    func cancel(_ key: String) {
        waiting[key] = nil; again[key] = nil
        running.removeValue(forKey: key)?.task.cancel()
        wakeWaiters(key)
        startNext()
    }

    // Cancels running tasks and awaits cleanup while preserving queued jobs.
    func pause(during visit: Int) async {
        guard visit >= self.visit else { return }
        isPaused = true
        let tasks = running.values.map(\.task)
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    func unpause(for visit: Int? = nil) {
        self.visit = max(self.visit, visit ?? 0)
        isPaused = false
        startNext()
    }

    private func startNext() {
        while !isPaused, running.count < limit, let (key, job) = waiting.min(by: { $0.value.isBefore($1.value) }) {
            if job.level == .idle, !running.isEmpty { return }
            waiting[key] = nil
            counter += 1
            let token = counter
            let task = Task(priority: job.level <= .low ? .utility : .userInitiated) {
                await job.work()
                self.ended(key, token)
            }
            running[key] = (token, job.level, task)
        }
    }

    private func ended(_ key: String, _ token: Int) {
        guard running[key]?.token == token else { return }
        running[key] = nil
        if let job = again.removeValue(forKey: key) { waiting[key] = job }
        startNext()
        wakeWaiters(key)
    }

    private func wakeWaiters(_ key: String) {
        if !isBusy(key) { doneWaiters.removeValue(forKey: key)?.forEach { $0.resume() } }
        if isIdle { let all = idleWaiters; idleWaiters = []; all.forEach { $0.resume() } }
    }
}
