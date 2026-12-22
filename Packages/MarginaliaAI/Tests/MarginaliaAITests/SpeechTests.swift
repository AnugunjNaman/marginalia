import AVFoundation
import MarginaliaCore
import Testing
@testable import MarginaliaAI

@Suite struct SpeechTests {
    private static func say(_ text: String, _ type: String = "m4a") async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "marginalia-say-\(UUID().uuidString).\(type)")
        let say = Process()
        say.executableURL = URL(filePath: "/usr/bin/say")
        say.arguments = ["-o", url.path] + (type == "wav" ? ["--data-format=LEI16@22050"] : []) + [text]
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            say.terminationHandler = { _ in done.resume() }
            do { try say.run() } catch { say.terminationHandler = nil; done.resume(throwing: error) }
        }
        #expect(say.terminationStatus == 0)
        return url
    }
    private static func length(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        return Double(file.length) / file.processingFormat.sampleRate
    }
    private static func words(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0 == " " } }

    @Test func onDevice() async throws {
        let audio = try await Self.say("I want to prune attention heads while the model is still training.")
        defer { try? FileManager.default.removeItem(at: audio) }
        let result = try await DeviceTranscriber.transcribe(audio, keywords: ["attention heads", "<bad>"], locale: Locale(identifier: "en_US"))
        #expect(result.by == "On this device")
        #expect(Self.words(result.text).contains("prune attention heads while the model is still training"), "\(result.text)")
        await #expect { try await DeviceTranscriber.transcribe(URL(filePath: "/nowhere.m4a"), keywords: []) } throws: { ($0 as? AppFailure)?.kind == .unreadable }
    }

    private struct Part { var name: String, file: String?, type: String?, content: Data }
    private static func parts(_ call: FakeAPI.Call) throws -> [Part] {
        let type = try #require(call.header("content-type"))
        #expect(type.hasPrefix("multipart/form-data; boundary="))
        let boundary = Data("--\(type.components(separatedBy: "boundary=")[1])".utf8)
        var parts: [Part] = [], at = call.body.startIndex
        #expect(call.body.suffix(boundary.count + 4) == boundary + Data("--\r\n".utf8))
        while let open = call.body.range(of: boundary, in: at..<call.body.endIndex), let close = call.body.range(of: boundary, in: open.upperBound..<call.body.endIndex) {
            let piece = call.body[(open.upperBound + 2)..<(close.lowerBound - 2)]
            let split = try #require(piece.range(of: Data("\r\n\r\n".utf8)))
            let head = String(decoding: piece[..<split.lowerBound], as: UTF8.self)
            parts.append(Part(name: String(try #require(head.firstMatch(of: /; name="([^"]+)"/)).1), file: head.firstMatch(of: /filename="([^"]+)"/).map { String($0.1) },
                              type: head.firstMatch(of: /Content-Type: (\S+)/).map { String($0.1) }, content: Data(piece[split.upperBound...])))
            at = close.lowerBound
        }
        return parts
    }

    @Test(arguments: [(Provider.openAI, "https://api.openai.com/v1/audio/transcriptions"), (.openCode, "https://opencode.ai/inference/openai/v1/audio/transcriptions")])
    func upload(_ provider: Provider, address: String) async throws {
        let audio = try await Self.say("Short note.")
        defer { try? FileManager.default.removeItem(at: audio) }
        let bench = try Bench([provider]) { call, _ in Lists.reply(call) ?? .json(200, ["text": " Short note. ", "languages": [["code": "en"]]]) }
        let result = try await bench.writer.transcribe(audio, keywords: ["RoPE", "rope", "QLoRA\n<b>", "x", "", String(repeating: "long", count: 30)] + (1...200).map { "term \($0)" })
        #expect(result == Transcript(text: "Short note.", by: "gpt-transcribe"))
        let call = try #require(bench.calls.first)
        #expect(call.url == address && call.header("authorization") == "Bearer " + bench.key)
        let parts = try Self.parts(call)
        func values(_ name: String) -> [String] { parts.filter { $0.name == name }.map { String(decoding: $0.content, as: UTF8.self) } }
        #expect(values("model") == ["gpt-transcribe"] && values("response_format") == ["json"] && values("prompt").count == 1)
        #expect(Array(values("keywords[]").prefix(3)) == ["RoPE", "QLoRA b", "term 1"] && values("keywords[]").count == 100)
        #expect(Set(parts.map(\.name)) == ["model", "response_format", "prompt", "keywords[]", "file"], "gpt-transcribe rejects unknown and mixed language fields")
        let file = try #require(parts.last)
        #expect(file.file == "recording.m4a" && file.type == "audio/mp4")
        #expect(try file.content == Data(contentsOf: audio))
    }

    @Test func fallsBackToTheDevice() async throws {
        let audio = try await Self.say("Hi.")
        defer { try? FileManager.default.removeItem(at: audio) }
        let none = try Bench([.anthropic]) { call, _ in Lists.reply(call)! }
        #expect(try await none.writer.transcribe(audio, keywords: []).by == "On this device")

        let offline = try Bench([.openAI]) { _, _ in .error(.notConnectedToInternet) }
        #expect(try await offline.writer.transcribe(audio, keywords: []).by == "On this device")

        let neither = try Bench([.openAI], device: { _, _ in throw AppFailure(.other, "No speech model") }) { _, _ in .error(.notConnectedToInternet) }
        await #expect { try await neither.writer.transcribe(audio, keywords: []) } throws: { ($0 as? AppFailure)?.kind == .offline }

        let busy = try Bench([.openAI]) { call, _ in Lists.reply(call) ?? .json(429, Failures.openAI("rate_limit_exceeded")) }
        await #expect { try await busy.writer.transcribe(audio, keywords: []) } throws: { ($0 as? AppFailure)?.kind == .temporary }
        await #expect { try await busy.writer.transcribe(URL(filePath: "/nowhere.m4a"), keywords: []) } throws: { ($0 as? AppFailure)?.kind == .unreadable }
    }

    @Test func splitsLongRecordings() async throws {
        let sentences = ["The first idea is about pruning attention heads", "The second idea is about training on longer documents", "The third idea is about measuring energy use"]
        let audio = try await Self.say(sentences.joined(separator: " [[slnc 1500]] ") + ".", "wav")
        defer { try? FileManager.default.removeItem(at: audio) }
        let total = try Self.length(audio)
        let folder = FileManager.default.temporaryDirectory.appending(path: "marginalia-split-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let parts = try AudioParts.split(audio, longest: total / 2.2, in: folder)
        #expect(parts.count >= 3)
        let lengths = try parts.map(Self.length)
        #expect(abs(lengths.reduce(0, +) - total) < 0.4, "\(lengths) of \(total)")
        #expect(lengths.allSatisfy { $0 <= total / 2.2 + 0.2 })
        var heard = ""
        for part in parts { heard += " " + (try await DeviceTranscriber.transcribe(part, keywords: [], locale: Locale(identifier: "en_US"))).text }
        for word in ["pruning", "heads", "training", "documents", "measuring", "energy"] { #expect(Self.words(heard).contains(word), "\(heard)") }

        let key = "test-" + UUID().uuidString
        FakeAPI.install(key) { call, number in .json(200, ["text": .string("Part \(number).")]) }
        var transcriber = CloudTranscriber(session: FakeAPI.session(), idleTimeout: 30)
        transcriber.uploadLimit = Int(total / 2.2 * 8_000)
        let joined = try await transcriber.transcribe(audio, model: Catalog.fallback(.openAI, transcription: true)!, key: key, keywords: [])
        let calls = FakeAPI.calls(key)
        #expect(joined.text == (1...calls.count).map { "Part \($0)." }.joined(separator: " ") && calls.count >= 2)
        #expect(String(decoding: try #require(Self.parts(calls[1]).first { $0.name == "prompt" }).content, as: UTF8.self).hasSuffix("Just before this: Part 1."))
        // Account for ~30 KB MP4 container overhead on small test chunks.
        #expect(calls.allSatisfy { $0.body.count < transcriber.uploadLimit + 40_000 }, "\(calls.map(\.body.count)) over \(transcriber.uploadLimit)")
    }

    @Test func convertsFormatsTheAPIRefuses() async throws {
        let audio = try await Self.say("Convert me please.", "aiff")
        defer { try? FileManager.default.removeItem(at: audio) }
        let folder = FileManager.default.temporaryDirectory
        let parts = try await AudioParts.make(from: audio, limit: 24_000_000, in: folder)
        #expect(parts.count == 1 && parts[0].pathExtension == "m4a")
        #expect(try abs(Self.length(parts[0]) - Self.length(audio)) < 0.2)
        try? FileManager.default.removeItem(at: parts[0])
    }
}
