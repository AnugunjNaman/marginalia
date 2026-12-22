import Foundation
import Synchronization
#if canImport(UIKit)
import UIKit
#endif

/// Debounced `NSFilePresenter` that coalesces external filesystem changes.
final class Watcher: NSObject, NSFilePresenter, Sendable {
    typealias Handler = @Sendable (_ paths: Set<String>?) -> Void

    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private struct State {
        var paths: Set<String> = []
        var everything = false
        var first: ContinuousClock.Instant?
        var last = ContinuousClock.now
        var active = false
        var handler: Handler?
    }
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "marginalia.watch", qos: .utility)
    private let quiet: Duration = .milliseconds(500), longest: Duration = .seconds(2)

    init(_ folder: URL) {
        presentedItemURL = folder
        presentedItemOperationQueue = OperationQueue()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        super.init()
    }

    func start(_ handler: @escaping Handler) {
        state.withLock { $0.handler = handler }
        resume()
        #if canImport(UIKit)
        // iOS kills a suspended app that still presents a file another process wants to write.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(pause), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }

    /// Must be called before deinit; `NSFileCoordinator` retains active presenters.
    func stop() {
        state.withLock { $0.handler = nil }
        NotificationCenter.default.removeObserver(self)
        pause()
    }

    private func resume() {
        if state.withLock({ let start = !$0.active; $0.active = true; return start }) { NSFileCoordinator.addFilePresenter(self) }
    }
    @objc private func pause() {
        if state.withLock({ let stop = $0.active; $0.active = false; return stop }) { NSFileCoordinator.removeFilePresenter(self) }
    }
    @objc private func wake() { resume(); note(nil) }

    func note(_ url: URL?) {
        let schedule = state.withLock { state in
            if let url { state.paths.insert(url.path) } else { state.everything = true }
            state.last = .now
            defer { state.first = state.first ?? .now }
            return state.first == nil
        }
        if schedule { check(after: quiet) }
    }

    private func check(after delay: Duration) {
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay / .nanoseconds(1)))) { [weak self] in
            guard let self else { return }
            let (wait, paths, handler): (Duration?, Set<String>?, Handler?) = state.withLock { state in
                let now = ContinuousClock.now
                let due = min(state.last + quiet, (state.first ?? now) + longest)
                if now < due { return (due - now, nil, nil) }
                defer { state.paths = []; state.everything = false; state.first = nil }
                return (nil, state.everything ? nil : state.paths, state.handler)
            }
            if let wait { check(after: wait) } else { handler?(paths) }
        }
    }

    func presentedItemDidChange() { note(presentedItemURL) }
    func presentedItemDidMove(to newURL: URL) { note(nil) }
    func presentedSubitemDidChange(at url: URL) { note(url) }
    func presentedSubitemDidAppear(at url: URL) { note(url) }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { note(oldURL); note(newURL) }
    func presentedSubitem(at url: URL, didGain version: NSFileVersion) { note(url) }
    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable (Error?) -> Void) {
        note(url); completionHandler(nil)
    }
}
