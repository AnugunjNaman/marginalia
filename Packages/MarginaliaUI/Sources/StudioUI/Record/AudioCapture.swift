import AVFoundation
import Foundation

enum CaptureEvent: Sendable, Equatable {
    case interrupted
    case interruptionEnded(canResume: Bool)
    /// Route change, device disconnect, or media services reset; capture may have stopped.
    case disturbed
}

@MainActor protocol AudioCapturing: AnyObject {
    var onEvent: ((CaptureEvent) -> Void)? { get set }
    /// `nil` if permission has not been requested yet.
    var isAllowed: Bool? { get }
    func askPermission() async -> Bool
    func start(writingTo url: URL) throws
    func pause()
    /// Returns `false` if the current file cannot resume and a new part is needed.
    func resume() -> Bool
    func stop()
    var isCapturing: Bool { get }
    var time: TimeInterval { get }
    func level() -> Float
}

@MainActor final class SystemCapture: NSObject, AudioCapturing {
    var onEvent: ((CaptureEvent) -> Void)?
    private var recorder: AVAudioRecorder?
    private var observers: [Task<Void, Never>] = []

    // 24 kHz / 32 kbps mono AAC (~14 MB/hr), sufficient for speech transcription.
    nonisolated static var settings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
    }

    var isAllowed: Bool? {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .denied: false
        default: nil
        }
    }
    func askPermission() async -> Bool { await AVAudioApplication.requestRecordPermission() }

    var isCapturing: Bool { recorder?.isRecording ?? false }
    var time: TimeInterval { recorder?.currentTime ?? 0 }

    func start(writingTo url: URL) throws {
        try openSession()
        let recorder = try AVAudioRecorder(url: url, settings: Self.settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else { closeSession(); throw CocoaError(.fileWriteUnknown) }
        self.recorder = recorder
        if observers.isEmpty { observe() }
    }
    func pause() { recorder?.pause() }
    func resume() -> Bool {
        guard let recorder, (try? openSession()) != nil else { return false }
        return recorder.record()
    }
    func stop() {
        recorder?.stop()
        recorder = nil
        observers.forEach { $0.cancel() }
        observers = []
        closeSession()
    }

    func level() -> Float {
        guard let recorder, recorder.isRecording else { return 0 }
        recorder.updateMeters()
        // Map typical speech range (-48 to -5 dB) to 0...1 with a gamma curve for readability.
        let decibels = recorder.averagePower(forChannel: 0)
        return pow(min(max((decibels + 48) / 43, 0), 1), 1.4)
    }

    #if os(iOS)
    private func openSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP, .bluetoothHighQualityRecording])
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        try session.setActive(true)
    }
    private func closeSession() { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }

    private func observe() {
        listen(AVAudioSession.interruptionNotification) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
            if type == .began { return .interrupted }
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            return .interruptionEnded(canResume: options.contains(.shouldResume))
        }
        listen(AVAudioSession.routeChangeNotification) { _ in .disturbed }
        listen(AVAudioSession.mediaServicesWereResetNotification) { _ in .disturbed }
    }
    private func listen(_ name: Notification.Name, _ event: @escaping @Sendable (Notification) -> CaptureEvent?) {
        observers.append(Task { [weak self] in
            for await found in NotificationCenter.default.notifications(named: name).map(event) { if let found { self?.onEvent?(found) } }
        })
    }
    #else
    private func openSession() throws {}
    private func closeSession() {}
    private func observe() {
        // AVAudioRecorder stops silently on macOS when the active mic disconnects; probe on device changes.
        for name in [AVCaptureDevice.wasDisconnectedNotification, AVCaptureDevice.wasConnectedNotification] {
            observers.append(Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name).map({ _ in () }) { self?.onEvent?(.disturbed) }
            })
        }
    }
    #endif
}
