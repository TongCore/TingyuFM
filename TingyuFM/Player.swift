import AVFoundation
import MediaPlayer
import TingyuCore
import UIKit

@MainActor final class Player: ObservableObject {
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var playing = false
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var lyrics: [LyricLine] = []
    @Published var error = ""
    @Published var repeatOne = false
    /// 当前这首是不是放的本地已下载文件（离线播放）。
    @Published var isLocal = false
    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    private var av = AVPlayer()
    private var timer: Timer?
    private let access: Access
    /// 已写入锁屏 / 灵动岛的封面属于哪首歌，切歌后旧封面异步回来不能覆盖新歌。
    private var artworkTrackID: String?

    init(access: Access) {
        self.access = access
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.repeatOne { self.seek(0); self.av.play(); self.playing = true; self.refreshNowPlaying() }
                else { self.next() }
            }
        }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.av.play(); self?.playing = true; self?.refreshNowPlaying() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.av.pause(); self?.playing = false; self?.refreshNowPlaying() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.previous() }; return .success }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(event.positionTime) }
            return .success
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.time = self.av.currentTime().seconds.isFinite ? self.av.currentTime().seconds : 0
                let total = self.av.currentItem?.duration.seconds ?? 0
                let known = total.isFinite ? total : 0
                // 时长刚解析出来时补写一次，锁屏进度条才有总长；之后系统按速率自己走。
                if known > 0, self.duration == 0 {
                    self.duration = known
                    self.refreshNowPlaying()
                } else {
                    self.duration = known
                }
            }
        }
    }

    func play(queue: [Track], index: Int) {
        self.queue = queue; self.index = index
        Task { await load() }
    }

    private func load() async {
        guard let track = current else { return }
        error = ""; lyrics = []; time = 0; duration = 0
        do {
            // 已下载到本地的歌直接放本地文件：离线可听，也不走网络授权。
            if let local = LocalLibrary.localURL(for: track) {
                isLocal = true
                av.replaceCurrentItem(with: AVPlayerItem(url: local))
                av.play(); playing = true
                updateNowPlaying(track)
                await loadLyrics(track)
                return
            }
            isLocal = false
            let url = try await access.audioURL(for: track)
            guard current?.id == track.id else { return }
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
        guard current?.id == track.id else { return }
        lyrics = LRC.parse(text)
    }

    func toggle() {
        if playing { av.pause() } else { av.play() }
        playing.toggle()
        refreshNowPlaying()
    }
    func next() {
        guard index + 1 < queue.count else {
            playing = false; av.pause(); refreshNowPlaying(); return
        }
        index += 1; Task { await load() }
    }
    func previous() { guard index > 0 else { return }; index -= 1; Task { await load() } }
    func seek(_ value: Double) {
        av.seek(to: CMTime(seconds: value, preferredTimescale: 600))
        time = value
        refreshNowPlaying()
    }

    /// 切歌时整份重写锁屏 / 灵动岛信息，并异步把封面补进去。
    /// 灵动岛和锁屏只认 MPNowPlayingInfoCenter 里的 MPMediaItemPropertyArtwork，
    /// App 内显示的封面不会自动同步过去——之前没写这一项，所以岛上只有默认图标。
    private func updateNowPlaying(_ track: Track) {
        artworkTrackID = nil
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: "李志",
            MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused

        guard let url = track.coverURL else { return }
        Task { [weak self] in
            guard let image = await CoverStore.shared.load(url, pixels: 600) else { return }
            await MainActor.run {
                guard let self, self.current?.id == track.id else { return }
                var current = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                current[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = current
                self.artworkTrackID = track.id
            }
        }
    }

    /// 播放 / 暂停 / 拖进度 / 时长就绪时只更新进度与速率，保留已写入的封面。
    private func refreshNowPlaying() {
        guard let track = current else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        // 信息还属于上一首（或还没写过）就整份重写，顺带补封面。
        if info[MPMediaItemPropertyTitle] as? String != track.title
            || info[MPMediaItemPropertyAlbumTitle] as? String != track.album {
            updateNowPlaying(track)
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        // 封面还没补上（刚切歌就暂停等情况）时再补一次。
        if artworkTrackID != track.id, info[MPMediaItemPropertyArtwork] == nil {
            updateNowPlaying(track)
        }
    }
}
