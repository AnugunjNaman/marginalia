import AVFoundation
import MarginaliaCore
@testable import StudioUI
import Testing

struct AddPlanTests {
    @Test func destinations() {
        #expect(AddPlan("").isEmpty)
        #expect(AddPlan("https://arxiv.org/abs/2106.09685").entries.map(\.category) == [.arxiv])
        #expect(AddPlan("2106.09685").entries.map(\.category) == [.arxiv])
        #expect(AddPlan("x.com/a/status/12").entries.map(\.category) == [.tweets])
        #expect(AddPlan("LoRA paper https://arxiv.org/abs/2106.09685").entries.map(\.category) == [.arxiv])
        #expect(AddPlan("use adapters per field").entries.map(\.category) == [.ideas])
    }
    @Test func severalLinks() {
        let plan = AddPlan("https://arxiv.org/abs/2106.09685, https://x.com/a/status/12\n\nhttps://distill.pub/2021/gnn-intro/\nhttps://arxiv.org/pdf/2106.09685v2")
        #expect(plan.entries.map(\.category) == [.arxiv, .tweets, .blogs])
        #expect(plan.category == nil)
        #expect(AddPlan("First paper https://arxiv.org/abs/2106.09685\nSecond https://arxiv.org/abs/1706.03762").entries.count == 2)
        #expect(AddPlan("Two papers to compare:\nhttps://arxiv.org/abs/2106.09685\nhttps://arxiv.org/abs/1706.03762").entries.map(\.category) == [.ideas])
    }
}

@MainActor struct RecorderTests {
    let folder = URL.temporaryDirectory.appending(path: "StudioTests-\(UUID().uuidString)")
    private func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    @Test func recordsPausesAndJoins() async throws {
        let capture = FakeCapture(secondsPerFile: 2)
        let recorder = VoiceRecorder(capture: capture, folder: folder)
        await recorder.start()
        #expect(recorder.phase == .recording)
        recorder.pause()
        #expect(recorder.phase == .paused(byUser: true))
        recorder.resume()
        #expect(capture.starts == 1)
        // Simulate system-stopped capture; recorder starts a second part and joins both.
        capture.isCapturing = false
        capture.onEvent?(.disturbed)
        #expect(capture.starts == 2 && recorder.phase == .recording)
        let result = try #require(await recorder.finish())
        #expect(result.url.pathExtension == "m4a")
        let length = try #require(await RecordingFile.duration(result.url))
        #expect(abs(length - 4) < 0.4, "\(length)")
        #expect(abs(result.duration - length) < 0.01, "the saved length is the file's own")
        #expect(files() == [result.url.lastPathComponent])
        #expect(recorder.phase == .ready)
    }
    @Test func interruptions() async {
        let capture = FakeCapture()
        let recorder = VoiceRecorder(capture: capture, folder: folder)
        await recorder.start()
        capture.onEvent?(.interrupted)
        #expect(recorder.phase == .paused(byUser: false) && !capture.isCapturing)
        capture.onEvent?(.interruptionEnded(canResume: false))
        #expect(recorder.phase == .paused(byUser: false))
        capture.onEvent?(.interruptionEnded(canResume: true))
        #expect(recorder.phase == .recording)
        recorder.pause()
        capture.onEvent?(.interruptionEnded(canResume: true))
        #expect(recorder.phase == .paused(byUser: true))
        // Simulate resume failure requiring a new part.
        capture.resumes = false
        recorder.resume()
        #expect(recorder.phase == .recording && capture.starts == 2)
        recorder.discard()
        #expect(recorder.phase == .ready && files().isEmpty)
    }
    @Test func keepsTimeWhenTheSystemEndsAPart() async {
        let capture = FakeCapture(head: 30)
        let recorder = VoiceRecorder(capture: capture, folder: folder)
        await recorder.start()
        try? await Task.sleep(for: .milliseconds(400))
        capture.stop()          // AVAudioRecorder reports 0 once stopped
        capture.onEvent?(.disturbed)
        #expect(capture.starts == 2 && recorder.duration >= 30, "\(recorder.duration)")
        recorder.discard()
    }
    @Test func stopsTryingWhenTheMicrophoneKeepsFailing() async {
        let capture = FakeCapture(); capture.diesAtOnce = true
        let recorder = VoiceRecorder(capture: capture, folder: folder)
        await recorder.start()
        try? await Task.sleep(for: .seconds(2))
        #expect(recorder.phase == .paused(byUser: false) && capture.starts <= 3, "\(capture.starts) starts")
        recorder.discard()
    }
    @Test func permission() async {
        let denied = VoiceRecorder(capture: FakeCapture(allowed: false), folder: folder)
        #expect(denied.phase == .denied)
        let capture = FakeCapture(allowed: nil); capture.answer = false
        let asked = VoiceRecorder(capture: capture, folder: folder)
        #expect(asked.phase == .ready)
        await asked.start()
        #expect(asked.phase == .denied)
        capture.isAllowed = true
        asked.recheckPermission()
        #expect(asked.phase == .ready)
    }
    @Test func survivesACrash() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appending(path: "1000.aac"), second = folder.appending(path: "2000.aac")
        try Synthetic.adts(first, seconds: 3)
        try Synthetic.adts(second, seconds: 3)
        // Truncate mid-frame to simulate a crash.
        let bytes = try Data(contentsOf: second)
        try bytes.prefix(bytes.count / 2 + 7).write(to: second)
        let found = try #require(await VoiceRecorder.recover(from: folder))
        #expect(found.duration > 4 && found.duration < 5.2, "\(found.duration)")
        let player = try AVAudioPlayer(contentsOf: found.url)
        #expect(player.duration > 4)
        #expect(files().count == 1)
    }
    @Test func nothingToRecover() async { #expect(await VoiceRecorder.recover(from: folder) == nil) }
    @Test func fileSize() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appending(path: "1.aac")
        try Synthetic.adts(part, seconds: 20)
        let size = try #require(try part.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(Double(size) / 20 < 6000, "\(size / 20) bytes a second")
    }
    @Test func meterStaysBounded() {
        let meter = LevelMeter()
        for i in 0..<2000 { meter.push(Float(i % 7) / 7) }
        #expect(meter.bars.count == LevelMeter.capacity && meter.bars.allSatisfy { (0...1).contains($0) } && (0...1).contains(meter.progress))
    }
}

struct IdeaTextTests {
    let mine = IdeaDraft.Point(text: "a", origin: .yours, referenceIDs: ["r"]), ai = IdeaDraft.Point(text: "b", origin: .ai)
    @Test func runs() { #expect(IdeaDraft.runs([mine, ai, .init(text: "c", origin: .ai), mine]).map(\.count) == [1, 2, 1]) }
    @Test func markdown() {
        let draft = IdeaDraft(title: "T", pitch: "P", problem: [mine, ai], priorWork: [.init(referenceID: "r", relation: "Does x.", difference: "You do y.")],
                              references: [.init(id: "r", title: "Paper", authors: ["Ada Lovelace", "Alan Turing"], year: 2021, url: URL(string: "https://arxiv.org/abs/2106.09685"))])
        #expect(draft.markdown == "# T\n\nP\n\n## Problem\n\n- a [1]\n- b *(added by AI)*\n\n## Closest Prior Work\n\n- **Paper [1]** What it does: Does x. How this differs: You do y.\n\n## References\n\n1. Paper. Ada Lovelace and Alan Turing, 2021. https://arxiv.org/abs/2106.09685\n")
        #expect(draft.references[0].shortCitation == "Lovelace and Turing, 2021")
    }
}
struct MarkdownTests {
    @Test func blocks() { #expect(MarkdownView.parse("## A\none\ntwo\n\n- x\n1. y") == [.heading("A"), .paragraph("one two"), .bullet("x"), .bullet("y")]) }
}
