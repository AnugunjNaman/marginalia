import AVFoundation
import MarginaliaCore
import Speech

/// On-device `SpeechAnalyzer` transcription (downloads language assets on first use).
enum DeviceTranscriber {
    static let name = "On this device"

    static func transcribe(_ audio: URL, keywords: [String], locale: Locale = .current) async throws -> Transcript {
        do {
            let file = try AVAudioFile(forReading: audio)
            guard file.length > 0 else { throw AppFailure(.unreadable, "The recording is empty.") }
            if SpeechTranscriber.isAvailable, let locale = await supported(locale, SpeechTranscriber.supportedLocale) {
                let module = SpeechTranscriber(locale: locale, preset: .transcription)
                return try await run(module, file, keywords) { try await collect(module.results) { ($0.text, $0.isFinal) } }
            }
            // Fallback for devices without `SpeechTranscriber`.
            guard let locale = await supported(locale, DictationTranscriber.supportedLocale) else {
                throw AppFailure(.other, "This device can't transcribe speech. Add an OpenAI or OpenCode key in Settings to transcribe online.")
            }
            let module = DictationTranscriber(locale: locale, preset: .longDictation)
            return try await run(module, file, keywords) { try await collect(module.results) { ($0.text, $0.isFinal) } }
        } catch let error as AppFailure {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch let error as URLError {
            throw Failure.transport(error, provider: .openAI)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw AppFailure(.unreadable, "The recording couldn't be transcribed on this device. Add an OpenAI or OpenCode key in Settings to try online.")
        }
    }

    private static func supported(_ locale: Locale, _ find: (Locale) async -> Locale?) async -> Locale? {
        if let match = await find(locale) { return match }
        return await find(Locale(identifier: "en-US"))
    }

    private static func run(_ module: any SpeechModule, _ file: AVAudioFile, _ keywords: [String],
                            _ results: @escaping @Sendable () async throws -> String) async throws -> Transcript {
        do {
            try await AssetInventory.assetInstallationRequest(supporting: [module])?.downloadAndInstall()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw AppFailure(.offline, "Speech recognition for your language needs a one-time download. This will continue when you're connected.")
        }
        let context = AnalysisContext()
        context.contextualStrings[.general] = CloudTranscriber.usable(keywords)
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.setContext(context)
        async let text = results()
        do {
            if let end = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: end)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        return Transcript(text: try await text.trimmingCharacters(in: .whitespacesAndNewlines), by: name)
    }

    private static func collect<Results: AsyncSequence>(_ results: Results, _ read: (Results.Element) -> (AttributedString, Bool)) async throws -> String {
        var text = ""
        for try await result in results {
            let (piece, isFinal) = read(result)
            if isFinal { text += String(piece.characters) }
        }
        return text
    }
}
