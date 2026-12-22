#if os(iOS)
import BackgroundTasks
import OSLog
import UIKit

@MainActor enum BackgroundWork {
    static let identifier = (Bundle.main.bundleIdentifier ?? "") + ".finish"
    private static let log = Logger(subsystem: "me.anugunj.marginalia", category: "background")
    private static var leaving: Task<Void, Never>?
    private static var token = UIBackgroundTaskIdentifier.invalid

    static func register(_ backend: LiveBackend) {
        let isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            nonisolated(unsafe) let task = task
            MainActor.assumeIsolated {
                let work = Task {
                    if backend.isOpen { await backend.wake() } else { _ = await backend.openSaved() }
                    let isDone = await backend.finish(by: .now.addingTimeInterval(8 * 60))
                    if !isDone { schedule() }
                    task.setTaskCompleted(success: isDone)
                }
                task.expirationHandler = { MainActor.assumeIsolated { work.cancel(); if UIApplication.shared.applicationState == .background { backend.pause() } } }
            }
        }
        if !isRegistered { log.fault("Background work isn't set up: check BGTaskSchedulerPermittedIdentifiers.") }
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = .now.addingTimeInterval(60)
        do { try BGTaskScheduler.shared.submit(request) } catch { log.error("Couldn't schedule background work: \(error)") }
    }

    static func leave(_ backend: LiveBackend) {
        comeBack()
        token = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { leaving?.cancel(); backend.pause(); schedule(); endTask() } }
        guard token != .invalid else { backend.pause(); schedule(); return }
        leaving = Task {
            let deadline = Date.now.addingTimeInterval(min(25, max(0, UIApplication.shared.backgroundTimeRemaining - 5)))
            let isDone = await backend.finish(by: deadline)
            guard !Task.isCancelled else { return }
            if !isDone { schedule() }
            endTask()
        }
    }

    static func comeBack() {
        leaving?.cancel()
        leaving = nil
        endTask()
    }

    private static func endTask() {
        guard token != .invalid else { return }
        UIApplication.shared.endBackgroundTask(token)
        token = .invalid
    }
}
#endif
