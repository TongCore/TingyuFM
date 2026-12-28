import AVFoundation
import MediaPlayer
import TingyuCore

@MainActor final class Player: ObservableObject {
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var lyrics: [LyricLine] = []
    @Published var error = ""
    @Published var repeatOne = false
    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    private var av = AVPlayer()
    private var timer: Timer?
    private let access: Access

    init(access: Access) {
        self.access = access
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.repeatOne { self.seek(0); self.av.play(); self.playing = true }
                else { self.next() }
            }
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in self?.av.play(); self?.playing = true; return .success }
        center.pauseCommand.addTarget { [weak self] _ in self?.av.pause(); self?.playing = false; return .success }
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.time = self.av.currentTime().seconds.isFinite ? self.av.currentTime().seconds : 0
                let total = self.av.currentItem?.duration.seconds ?? 0
                self.duration = total.isFinite ? total : 0
            }
        }
    }

    func play(queue: [Track], index: Int) {
        self.queue = queue; self.index = index
        Task { await load() }
    }

    private func load() async {
        guard let track = current else { return }
        error = ""; lyrics = []
        do {
            let url = try await access.audioURL(for: track)
            av.replaceCurrentItem(with: AVPlayerItem(url: url))
            av.play(); playing = true
            updateNowPlaying(track)
            await loadLyrics(track)
        } catch { self.error = error.localizedDescription; playing = false }
    }

    private func loadLyrics(_ track: Track) async {
        var components = URLComponents(string: "https://xn--1lqq7iexp1vp.com/api/lyrics.php")!
        components.queryItems = [URLQueryItem(name: "a", value: track.directory), URLQueryItem(name: "n", value: String(track.trackNumber))]
        guard let url = components.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let text = String(data: data, encoding: .utf8) else { return }
        lyrics = LRC.parse(text)
    }

    func toggle() {
        if playing { av.pause() } else { av.play() }
        playing.toggle()
    }
    func next() { guard index + 1 < queue.count else { playing = false; return }; index += 1; Task { await load() } }
    func previous() { guard index > 0 else { return }; index -= 1; Task { await load() } }
    func seek(_ value: Double) { av.seek(to: CMTime(seconds: value, preferredTimescale: 600)); time = value }

    private func updateNowPlaying(_ track: Track) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
    }
}
