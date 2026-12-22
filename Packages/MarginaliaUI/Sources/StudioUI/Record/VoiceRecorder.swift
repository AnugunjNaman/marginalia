import Foundation
import MarginaliaCore
import Observation
#if os(iOS)
import UIKit
#endif

struct FinishedRecording: Equatable, Sendable { var url: URL; var duration: TimeInterval }

@MainActor @Observable final class VoiceRecorder {
    enum Phase: Equatable {
        case ready
        case denied
        case recording
        case paused(byUser: Bool)
        case finishing
        case failed(String)
    }
    private(set) var phase = Phase.ready
    /// Rounded to whole seconds to avoid redrawing the timer on every meter tick.
    private(set) var seconds = 0
    let meter = LevelMeter()

    @ObservationIgnored private let capture: any AudioCapturing
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var parts: [URL] = []
    // Duration of closed parts and last known time of the active part (AVAudioRecorder reports 0 once stopped).
    @ObservationIgnored private var earlier: TimeInterval = 0
    @ObservationIgnored private var current: TimeInterval = 0
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var wakefulness: (any NSObjectProtocol)?

    init(capture: (any AudioCapturing)? = nil, folder: URL = VoiceRecorder.defaultFolder) {
        self.capture = capture ?? SystemCapture()
        self.folder = folder
        self.capture.onEvent = { [weak self] in self?.handle($0) }
        if self.capture.isAllowed == false { phase = .denied }
    }

    var duration: TimeInterval { earlier + max(capture.time, current) }
    var isActive: Bool { switch phase { case .recording, .paused: true; default: false } }

    func start() async {
        guard !isActive, phase != .finishing else { return }
        guard await allowed() else { phase = .denied; return }
        parts = []; earlier = 0; current = 0; meter.reset()
        do { try startPart(); enter(.recording) }
        catch { phase = .failed(String(localized: "The microphone didn’t start. Check that one is connected, then try again.")) }
    }

    func recheckPermission() { if phase == .denied, capture.isAllowed != false { phase = .ready } }

    func pause() { if phase == .recording { capture.pause(); enter(.paused(byUser: true)) } }

    func resume() {
        guard case .paused = phase else { return }
        if capture.resume() { enter(.recording); return }
        do { closePart(); try startPart(); enter(.recording) }
        catch { enter(.paused(byUser: false)) }
    }

    func finish() async -> FinishedRecording? {
        guard isActive else { return nil }
        closePart()
        let total = earlier, recorded = parts
        enter(.finishing)
        do {
            let url = try await RecordingFile.join(recorded, in: folder)
            reset()
            return FinishedRecording(url: url, duration: await RecordingFile.duration(url) ?? total)
        } catch {
            phase = .failed(String(localized: "The recording couldn’t be saved just now. It’s kept on this device and will be offered again next time."))
            parts = []
            return nil
        }
    }

    func discard() {
        capture.stop()
        parts.forEach { try? FileManager.default.removeItem(at: $0) }
        reset()
    }

    nonisolated static var defaultFolder: URL { URL.applicationSupportDirectory.appending(path: "Marginalia/Unfinished Recordings", directoryHint: .isDirectory) }

    static func recover(from folder: URL = defaultFolder) async -> FinishedRecording? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        if let done = files.first(where: { $0.pathExtension == "m4a" }), let length = await RecordingFile.duration(done) { return .init(url: done, duration: length) }
        let parts = files.filter { $0.pathExtension == "aac" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !parts.isEmpty, let url = try? await RecordingFile.join(parts, in: folder), let length = await RecordingFile.duration(url) else { return nil }
        if length < 1 { try? FileManager.default.removeItem(at: url); return nil }
        return .init(url: url, duration: length)
    }

    private func allowed() async -> Bool { if let known = capture.isAllowed { known } else { await capture.askPermission() } }

    private func startPart() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Timestamp filename ensures chronological order during recovery.
        let url = folder.appending(path: "\(Int(Date.now.timeIntervalSince1970 * 1000)).aac")
        do { try capture.start(writingTo: url) } catch { try? FileManager.default.removeItem(at: url); throw error }
        parts.append(url)
    }

    private func closePart() { earlier = duration; current = 0; capture.stop() }

    private func reset() { parts = []; earlier = 0; current = 0; enter(.ready) }

    private func enter(_ next: Phase) {
        phase = next
        seconds = Int(duration)
        clock?.cancel()
        if next == .recording {
            clock = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if capture.isCapturing { current = capture.time }
                    checkHealth()
                    let now = Int(duration)
                    if seconds != now { seconds = now }
                    try? await Task.sleep(for: .milliseconds(250), tolerance: .milliseconds(50))
                }
            }
        }
        keepAwake(next == .recording)
    }

    private func handle(_ event: CaptureEvent) {
        switch event {
        case .interrupted: if phase == .recording { capture.pause(); enter(.paused(byUser: false)) }
        case .interruptionEnded(let canResume): if canResume, phase == .paused(byUser: false) { resume() }
        case .disturbed: checkHealth()
        }
    }

    private func checkHealth() {
        guard phase == .recording, !capture.isCapturing else { return }
        // Avoid a restart loop if a newly started part dies immediately.
        let diedAtOnce = max(capture.time, current) < 0.5 && parts.count > 1
        closePart()
        if diedAtOnce { enter(.paused(byUser: false)); return }
        do { try startPart() } catch { enter(.paused(byUser: false)) }
    }

    private func keepAwake(_ awake: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = awake
        #else
        if awake, wakefulness == nil {
            wakefulness = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Recording an idea")
        } else if !awake, let current = wakefulness { ProcessInfo.processInfo.endActivity(current); wakefulness = nil }
        #endif
    }

    func updateMeter() { if phase == .recording { meter.push(capture.level()) } }
}

@MainActor @Observable final class LevelMeter {
    static let capacity = 96
    private(set) var bars: [Float] = []
    /// Slide-in fraction (0...1) for the newest bar.
    private(set) var progress: CGFloat = 1
    @ObservationIgnored private var smoothed: Float = 0
    @ObservationIgnored private var ticks = 0
    private static let ticksPerBar = 3

    func push(_ level: Float) {
        // Fast attack, exponential decay.
        smoothed = level > smoothed ? level : smoothed * 0.78 + level * 0.22
        if ticks % Self.ticksPerBar == 0 || bars.isEmpty {
            bars.append(smoothed)
            if bars.count > Self.capacity { bars.removeFirst(bars.count - Self.capacity) }
        } else { bars[bars.count - 1] = max(bars[bars.count - 1], smoothed) }
        ticks += 1
        progress = CGFloat((ticks - 1) % Self.ticksPerBar + 1) / CGFloat(Self.ticksPerBar)
    }
    func reset() { bars = []; progress = 1; smoothed = 0; ticks = 0 }
}
