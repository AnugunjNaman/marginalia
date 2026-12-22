import AVFoundation
import MarginaliaCore
import Observation

@MainActor @Observable final class AudioPlayer: NSObject, AVAudioPlayerDelegate {
    enum State: Equatable { case stopped, loading, playing, paused, failed(String) }
    private(set) var entry: String?
    private(set) var state = State.stopped
    private(set) var progress: Double = 0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var work: Task<Void, Never>?

    func state(of id: String) -> State { entry == id ? state : .stopped }

    func toggle(_ id: String, file: @escaping @Sendable () async throws -> URL) {
        if entry == id, let player {
            if state == .playing { player.pause(); state = .paused; work?.cancel() } else { play(player) }
            return
        }
        stop()
        entry = id; state = .loading
        work = Task {
            do {
                let url = try await file()
                try Task.checkCancellation()
                #if os(iOS)
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try AVAudioSession.sharedInstance().setActive(true)
                #endif
                let player = try AVAudioPlayer(contentsOf: url)
                player.delegate = self
                self.player = player
                play(player)
            } catch is CancellationError {
            } catch { state = .failed((error as? AppFailure)?.message ?? String(localized: "This recording can’t be played.")) }
        }
    }

    func seek(to fraction: Double) {
        guard let player else { return }
        progress = min(max(fraction, 0), 1)
        player.currentTime = progress * player.duration
    }

    func stop() {
        work?.cancel()
        let wasOpen = player != nil
        player?.stop()
        player = nil; entry = nil; state = .stopped; progress = 0
        #if os(iOS)
        if wasOpen { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #else
        _ = wasOpen
        #endif
    }

    private func play(_ player: AVAudioPlayer) {
        guard player.play() else { state = .failed(String(localized: "This recording can’t be played.")); return }
        state = .playing
        work = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player, player.isPlaying else { return }
                progress = player.duration > 0 ? player.currentTime / player.duration : 0
                try? await Task.sleep(for: .milliseconds(100), tolerance: .milliseconds(30))
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { Task { @MainActor in stop() } }
}
