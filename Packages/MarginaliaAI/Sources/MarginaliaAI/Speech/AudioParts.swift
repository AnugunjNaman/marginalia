import AVFoundation
import MarginaliaCore

/// Splits and transcodes oversized or unsupported audio into AAC parts at quiet boundaries.
enum AudioParts {
    static let accepted: Set = ["flac", "mp3", "mp4", "mpeg", "mpga", "m4a", "ogg", "wav", "webm"]
    private static let sampleRate = 24_000.0, bitRate = 48_000
    /// Capped below OpenAI's 25-minute limit.
    static let longestPart: TimeInterval = 20 * 60

    static func make(from audio: URL, limit: Int, in folder: URL) async throws -> [URL] {
        guard let size = try? FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? Int, size > 0 else {
            throw AppFailure(.unreadable, "The recording is empty or missing.")
        }
        if size <= limit, accepted.contains(audio.pathExtension.lowercased()) {
            // Pass through accepted formats AVAudioFile can't open (e.g., WebM).
            guard let file = try? AVAudioFile(forReading: audio), Double(file.length) / file.processingFormat.sampleRate > longestPart else { return [audio] }
        }
        do {
            // Budget 64 kbit/s (~8 KB/s) to leave headroom for AAC encoder overshoot.
            return try split(audio, longest: min(longestPart, Double(limit) / 8_000), in: folder)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw AppFailure(.unreadable, "The recording couldn't be read as audio.")
        }
    }

    static func split(_ audio: URL, longest: TimeInterval, in folder: URL) throws -> [URL] {
        let cuts = try quietCuts(in: audio, longest: longest)
        let input = try AVAudioFile(forReading: audio)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input.processingFormat, to: format) else { throw CocoaError(.fileReadCorruptFile) }
        converter.downmix = true
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitRate]

        var parts: [URL] = []
        let ends = cuts + [input.length]
        for (index, end) in ends.enumerated() {
            let url = folder.appending(path: "part\(index).m4a")
            let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            converter.reset()
            var finished = false
            while !finished {
                try Task.checkCancellation()
                guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else { throw CocoaError(.fileReadCorruptFile) }
                var failure: NSError?
                let source = PartSource(input: input, end: end)
                let status = converter.convert(to: converted, error: &failure) { count, state in source.next(count, state) }
                if let error = failure ?? source.error { throw error }
                if converted.frameLength > 0 { try output.write(from: converted) }
                finished = status == .endOfStream || (status == .inputRanDry && converted.frameLength == 0)
            }
            output.close()
            parts.append(url)
        }
        return parts
    }

    /// `@unchecked Sendable` is safe because `AVAudioConverter` invokes this callback synchronously.
    private final class PartSource: @unchecked Sendable {
        let input: AVAudioFile, end: AVAudioFramePosition
        var error: (any Error)?
        init(input: AVAudioFile, end: AVAudioFramePosition) { self.input = input; self.end = end }

        func next(_ count: AVAudioPacketCount, _ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            let left = end - input.framePosition
            guard left > 0, let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: min(count, 32_768)) else {
                state.pointee = .endOfStream
                return nil
            }
            do { try input.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), left))) } catch { self.error = error }
            state.pointee = buffer.frameLength > 0 ? .haveData : .endOfStream
            return buffer.frameLength > 0 ? buffer : nil
        }
    }

    /// Returns cut frame positions at the quietest 0.3s window near each part boundary.
    static func quietCuts(in audio: URL, longest: TimeInterval) throws -> [AVAudioFramePosition] {
        let file = try AVAudioFile(forReading: audio)
        let rate = file.processingFormat.sampleRate
        guard Double(file.length) / rate > longest else { return [] }

        let window = AVAudioFrameCount(rate * 0.1)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: window) else { throw CocoaError(.fileReadCorruptFile) }
        var levels: [Float] = []
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: window)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { break }
            var sum: Float = 0
            for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
            levels.append(sum / Float(buffer.frameLength))
        }

        let perPart = max(20, Int(longest * 10))
        let search = min(perPart / 4, 1200)             // up to two minutes back
        var cuts: [AVAudioFramePosition] = []
        var start = 0
        while levels.count - start > perPart {
            let range = (start + perPart - search)..<(start + perPart - 2)
            let quietest = range.min { a, b in levels[a..<a + 3].reduce(0, +) < levels[b..<b + 3].reduce(0, +) } ?? range.upperBound
            cuts.append(AVAudioFramePosition(quietest + 1) * AVAudioFramePosition(window) + AVAudioFramePosition(window / 2))
            start = quietest + 1
        }
        return cuts
    }
}
