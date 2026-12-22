import AVFoundation
import MarginaliaCore

/// Multipart file uploader for `/audio/transcriptions` (OpenAI and OpenCode).
struct CloudTranscriber: Sendable {
    var session: URLSession
    var idleTimeout: TimeInterval
    /// Below the 25 MB limit (OpenAI caps the file; OpenCode caps the full request).
    var uploadLimit = 24_000_000

    func transcribe(_ audio: URL, model: CatalogModel, key: String, keywords: [String]) async throws -> Transcript {
        let folder = FileManager.default.temporaryDirectory.appending(path: "marginalia-speech-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var text = ""
        for part in try await AudioParts.make(from: audio, limit: uploadLimit, in: folder) {
            try Task.checkCancellation()
            let piece = try await upload(part, model: model, key: key, keywords: keywords, before: text, in: folder)
            if !piece.isEmpty { text += (text.isEmpty ? "" : " ") + piece }
        }
        return Transcript(text: text, by: model.info.modelID)
    }

    private func upload(_ audio: URL, model: CatalogModel, key: String, keywords: [String], before: String, in folder: URL) async throws -> String {
        let provider = model.info.provider
        let boundary = "marginalia-" + UUID().uuidString
        let body = folder.appending(path: "body")
        try Self.writeForm(to: body, boundary: boundary, audio: audio, fields: Self.fields(model: model.info.modelID, keywords: keywords, before: before))

        let isOpenAI = provider == .openAI
        var request = URLRequest(url: URL(string: isOpenAI ? "https://api.openai.com/v1/audio/transcriptions" : model.openCodeGateway + "/openai/v1/audio/transcriptions")!,
                                 timeoutInterval: idleTimeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "content-type")
        for (name, value) in isOpenAI ? OpenAIResponses.headers(key) : OpenCode.headers(key) { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (data, response) = try await session.upload(for: request, fromFile: body, delegate: NoRedirects())
            let http = response as? HTTPURLResponse
            guard http?.statusCode == 200 else {
                throw Failure.http(http?.statusCode ?? 0, headers: http, body: data, provider: provider, model: model.info.name)
            }
            guard let text = JSON(data)?["text"]?.string else {
                throw AppFailure(.temporary, "\(provider.title) sent a transcript that couldn't be read. Marginalia will try again.")
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw Failure.transport(error, provider: provider)
        }
    }

    static func fields(model: String, keywords: [String], before: String) -> [(name: String, value: String)] {
        // Feed tail of prior chunk as prompt for continuity across split parts.
        let prompt = "A researcher talks through a research idea." + (before.isEmpty ? "" : " Just before this: " + before.suffix(300))
        return [("model", model), ("response_format", "json"), ("prompt", clean(prompt))] + usable(keywords).map { ("keywords[]", $0) }
    }

    /// Sanitizes keywords (API rejects angle brackets, newlines, or control characters).
    static func usable(_ keywords: [String]) -> [String] {
        var seen: Set<String> = []
        return Array(keywords.map(clean).filter { $0.count >= 2 && $0.count <= 60 && seen.insert($0.lowercased()).inserted }.prefix(100))
    }

    private static func clean(_ text: String) -> String {
        text.split { $0.isWhitespace || $0.isNewline || $0 == "<" || $0 == ">" || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            .joined(separator: " ")
    }

    private static func writeForm(to body: URL, boundary: String, audio: URL, fields: [(name: String, value: String)]) throws {
        FileManager.default.createFile(atPath: body.path, contents: nil)
        let out = try FileHandle(forWritingTo: body)
        defer { try? out.close() }
        try out.truncate(atOffset: 0)
        var head = ""
        for field in fields { head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value)\r\n" }
        let kind = audio.pathExtension.lowercased()
        let type = ["mp3": "audio/mpeg", "wav": "audio/wav", "flac": "audio/flac", "ogg": "audio/ogg", "webm": "audio/webm"][kind] ?? "audio/mp4"
        head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.\(kind)\"\r\nContent-Type: \(type)\r\n\r\n"
        try out.write(contentsOf: Data(head.utf8))
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }
}
