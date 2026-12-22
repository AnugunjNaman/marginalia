import AVFoundation
import Foundation
@testable import StudioUI

/// Generates synthetic ADTS AAC audio matching `SystemCapture.settings` without using a microphone.
enum Synthetic {
    static func adts(_ url: URL, seconds: Double) throws {
        let rate = 24_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw CocoaError(.featureUnsupported) }
        let file = try AVAudioFile(forWriting: url, settings: SystemCapture.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var left = Int(seconds * rate), clock = 0
        while left > 0 {
            let count = min(left, 4096)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            buffer.frameLength = AVAudioFrameCount(count)
            for i in 0..<count { buffer.floatChannelData![0][i] = Float(sin(Double(clock + i) * 2 * .pi * 220 / rate) * 0.4 * abs(sin(Double(clock + i) / rate * 3))) }
            try file.write(from: buffer)
            clock += count; left -= count
        }
    }
}

@MainActor final class FakeCapture: AudioCapturing {
    var onEvent: ((CaptureEvent) -> Void)?
    var isAllowed: Bool?
    var answer = true
    var isCapturing = false
    var resumes = true
    var starts = 0
    var diesAtOnce = false
    var time: TimeInterval { base + (isCapturing ? Date.now.timeIntervalSince(began) : 0) }
    var base: TimeInterval = 0
    var began = Date.now
    var firstPartLength: TimeInterval
    var secondsPerFile: Double
    init(allowed: Bool? = true, head: TimeInterval = 0, secondsPerFile: Double = 1) { isAllowed = allowed; firstPartLength = head; self.secondsPerFile = secondsPerFile }
    func askPermission() async -> Bool { isAllowed = answer; return answer }
    func start(writingTo url: URL) throws {
        try Synthetic.adts(url, seconds: secondsPerFile)
        base = firstPartLength; firstPartLength = 0; began = .now; isCapturing = !diesAtOnce; starts += 1
    }
    func pause() { base = time; isCapturing = false }
    func resume() -> Bool { if resumes { began = .now; isCapturing = true }; return resumes }
    func stop() { base = 0; isCapturing = false }
    private var phase = 0.0
    func level() -> Float {
        phase += 0.034
        let words = max(0, sin(phase * 2.1) + 0.35 * sin(phase * 5.3))
        return Float(min(1, words * (0.55 + 0.45 * abs(sin(phase * 13.7))) * 0.85))
    }
}
