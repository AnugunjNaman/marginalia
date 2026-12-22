import AVFoundation
import Foundation

/// Concatenates crash-safe ADTS (`.aac`) segments and remuxes them into an `.m4a` container.
/// ADTS frames are self-describing, so truncated files stay readable and parts can be byte-concatenated.
enum RecordingFile {
    @concurrent static func join(_ parts: [URL], in folder: URL) async throws -> URL {
        let files = FileManager.default
        let present = parts.filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 }
        guard let first = present.first else { throw CocoaError(.fileReadNoSuchFile) }
        let name = "Idea " + Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted).dateTimeSeparator(.space))
        var whole = first
        if present.count > 1 {
            whole = folder.appending(path: name + ".joined")
            try? files.removeItem(at: whole)
            _ = files.createFile(atPath: whole.path, contents: nil)
            let output = try FileHandle(forWritingTo: whole)
            defer { try? output.close() }
            for part in present {
                let input = try FileHandle(forReadingFrom: part)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 1 << 18), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            }
        }
        let result = folder.appending(path: name + ".m4a")
        try? files.removeItem(at: result)
        do { try repackage(whole, to: result) }
        catch {
            // Fall back to the raw ADTS .aac file if M4A remuxing fails.
            try? files.removeItem(at: result)
            let plain = folder.appending(path: name + ".aac")
            try? files.removeItem(at: plain)
            try files.copyItem(at: whole, to: plain)
            for part in Set(parts + [whole]) where part != plain { try? files.removeItem(at: part) }
            return plain
        }
        for part in Set(parts + [whole]) { try? files.removeItem(at: part) }
        return result
    }

    /// Remuxes ADTS AAC packets into an M4A container without re-encoding.
    private static func repackage(_ source: URL, to destination: URL) throws {
        var input: AudioFileID?
        try check(AudioFileOpenURL(source as CFURL, .readPermission, kAudioFileAAC_ADTSType, &input))
        guard let input else { throw CocoaError(.fileReadCorruptFile) }
        defer { AudioFileClose(input) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioFileGetProperty(input, kAudioFilePropertyDataFormat, &size, &format))
        var cookieSize: UInt32 = 0, writable: UInt32 = 0
        try check(AudioFileGetPropertyInfo(input, kAudioFilePropertyMagicCookieData, &cookieSize, &writable))
        var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
        try check(AudioFileGetProperty(input, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie))

        var output: AudioFileID?
        try check(AudioFileCreateWithURL(destination as CFURL, kAudioFileM4AType, &format, .eraseFile, &output))
        guard let output else { throw CocoaError(.fileWriteUnknown) }
        var closed = false
        defer { if !closed { AudioFileClose(output) } }
        try check(AudioFileSetProperty(output, kAudioFilePropertyMagicCookieData, cookieSize, cookie))

        let batch: UInt32 = 256
        var buffer = [UInt8](repeating: 0, count: Int(batch) * 2048)
        var descriptions = [AudioStreamPacketDescription](repeating: .init(), count: Int(batch))
        var position: Int64 = 0
        while true {
            var bytes = UInt32(buffer.count), packets = batch
            let status = AudioFileReadPacketData(input, false, &bytes, &descriptions, position, &packets, &buffer)
            // Stop at EOF or a truncated trailing frame from a crash; keep all prior packets.
            if packets == 0 || (status != noErr && status != kAudioFileEndOfFileError) { break }
            try check(AudioFileWritePackets(output, false, bytes, descriptions, position, &packets, buffer))
            position += Int64(packets)
        }
        guard position > 0 else { throw CocoaError(.fileReadCorruptFile) }
        closed = true
        try check(AudioFileClose(output))
    }

    static func duration(_ url: URL) async -> TimeInterval? {
        guard let time = try? await AVURLAsset(url: url).load(.duration), time.isNumeric, time.seconds > 0 else { return nil }
        return time.seconds
    }

    private static func check(_ status: OSStatus) throws { if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) } }
}
