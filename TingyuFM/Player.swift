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
    private var artworkLoadingTrackID: String?
    private var resumeAfterInterruption = false
    /// 正式的 Now Playing 会话。只往默认 NowPlayingInfoCenter 写信息，
    /// 系统可能仍把灵动岛归属挂在上一个 App（真机跳到玻璃助手就是这样）；
    /// 用会话 + becomeActiveIfPossible 认领，点岛才回本 App。
    private var nowPlayingSession: MPNowPlayingSession?
    private var statusObservation: NSKeyValueObservation?
    /// 刚 seek 的目标时间与时刻：seek 落地前定时器读到的还是旧进度，
    /// 不挡一下歌词高亮和自动滚动会先跳回去再跳回来。
    private var seekTarget: (time: Double, at: Date)?

    /// 每次开始播放前重新激活音频会话。之前只在 App 启动时激活一次，
    /// 中间被别的 App 抢走后，系统仍把灵动岛 / 锁屏认成那个 App，
    /// 点岛就跳错 App；播放前重新激活 + 先写播放信息，岛才认荔枝音乐。
    private func activateAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    /// 认领系统 Now Playing 归属：激活音频会话 + 让会话成为 active。
    /// 每次开始 / 恢复 / 真正出声时都认领一次，免得岛还挂在别的 App 名下。
    private func claimNowPlaying() {
        activateAudioSession()
        nowPlayingSession?.becomeActiveIfPossible { [weak self] _ in
            Task { @MainActor in self?.refreshNowPlaying() }
        }
    }

    private func startPlayback(_ track: Track, url: URL) {
        activateAudioSession()
        let item = AVPlayerItem(url: url)
        // 曲目信息也写在 item 上，会话自动发布时用的就是这一份。
        item.nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: "李志",
            MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPMediaItemPropertyPersistentID: NSNumber(value: Self.persistentID(for: track)),
        ]
        av.replaceCurrentItem(with: item)
        playing = true
        // 先把播放信息写给系统再出声，灵动岛从第一刻就归本 App。
        updateNowPlaying(track)
        av.play()
        claimNowPlaying()
        refreshNowPlaying()
    }

    private func resumePlayback() {
        activateAudioSession()
        playing = true
        refreshNowPlaying()
        av.play()
        claimNowPlaying()
    }

    init(access: Access) {
        self.access = access
        // 只定类别、不在启动时激活：没播歌就抢音频会话，会把灵动岛认错。
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self,
                      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    self.resumeAfterInterruption = self.playing
                    self.playing = false
                    self.refreshNowPlaying()
                } else if type == .ended {
                    let options = AVAudioSession.InterruptionOptions(
                        rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                    if self.resumeAfterInterruption, options.contains(.shouldResume) {
                        self.resumePlayback()
                    }
                    self.resumeAfterInterruption = false
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.current != nil else { return }
                if self.playing { self.resumePlayback() } else { self.refreshNowPlaying() }
            }
        }
        // 回到前台且正在播时重新声明一次，免得岛还挂在别的 App 名下。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing, self.current != nil else { return }
                self.claimNowPlaying()
                self.refreshNowPlaying()
            }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.repeatOne { self.seek(0); self.resumePlayback() }
                else { self.next() }
            }
        }
        let session = MPNowPlayingSession(players: [av])
        session.automaticallyPublishesNowPlayingInfo = true
        nowPlayingSession = session
        // 真正出声（缓冲完）那一刻再认领一次：写信息时还没出声，
        // 系统可能不转移归属，这正是点岛跳到别的 App 的原因。
        statusObservation = av.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard player.timeControlStatus == .playing else { return }
            Task { @MainActor in
                guard let self, self.playing, self.current != nil else { return }
                self.claimNowPlaying()
            }
        }
        let center = session.remoteCommandCenter
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resumePlayback() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.av.pause(); self?.playing = false; self?.refreshNowPlaying() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.next() }; return .success }
        center.previousTrackCommand.isEnabled = true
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
                let now = self.av.currentTime().seconds.isFinite ? self.av.currentTime().seconds : 0
                if let target = self.seekTarget {
                    // seek 还没落地（读数离目标还远且刚发不久）先别覆盖，
                    // 免得歌词高亮 / 自动滚动和点击打架；落地或超时就放行。
                    if abs(now - target.time) > 1.5, Date().timeIntervalSince(target.at) < 2 {
                        // 保持 seek 时写好的目标时间
                    } else {
                        self.seekTarget = nil
                        self.time = now
                    }
                } else {
                    self.time = now
                }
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
        error = ""; lyrics = []; time = 0; duration = 0; seekTarget = nil
        do {
            // 已下载到本地的歌直接放本地文件：离线可听，也不走网络授权。
            if let local = LocalLibrary.localURL(for: track) {
                isLocal = true
                startPlayback(track, url: local)
                await loadLyrics(track)
                return
            }
            isLocal = false
            let url = try await access.audioURL(for: track)
            guard current?.id == track.id else { return }
            startPlayback(track, url: url)
            await loadLyrics(track)
        } catch { self.error = error.localizedDescription; playing = false }
    }

    private func loadLyrics(_ track: Track) async {
        // 先读本地存好的歌词：下载过的歌离线也有歌词，不用等网络。
        if let cached = LyricsStore.cachedText(for: track) {
            guard current?.id == track.id else { return }
            lyrics = LRC.parse(cached)
            return
        }
        // 本地没有才联网拉，拉到顺手存本地，下次离线就能用。
        guard let text = await LyricsStore.fetchAndCache(track) else { return }
        guard current?.id == track.id else { return }
        lyrics = LRC.parse(text)
    }

    func toggle() {
        if playing {
            av.pause(); playing = false; refreshNowPlaying()
        } else {
            resumePlayback()
        }
    }
    func next() {
        guard index + 1 < queue.count else {
            playing = false; av.pause(); refreshNowPlaying(); return
        }
        index += 1; Task { await load() }
    }
    func previous() { guard index > 0 else { return }; index -= 1; Task { await load() } }
    func seek(_ value: Double) {
        seekTarget = (value, Date())
        av.seek(to: CMTime(seconds: value, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
        time = value
        refreshNowPlaying()
    }

    /// 点歌词：跳到那句的时间播放。暂停时点了也直接播，
    /// 点歌词就是想听那一句，不用再按一次播放。
    func seekToLyric(_ line: LyricLine) {
        seek(line.time)
        if !playing { resumePlayback() }
    }

    /// 歌曲 id 的稳定哈希（FNV-1a），给系统认曲目用。
    private static func persistentID(for track: Track) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in track.id.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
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
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPMediaItemPropertyPersistentID: NSNumber(value: Self.persistentID(for: track)),
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        (nowPlayingSession?.nowPlayingInfoCenter ?? MPNowPlayingInfoCenter.default()).nowPlayingInfo = info
        // iOS 不看 playbackState（那是 macOS 的），播放状态靠上面的 PlaybackRate。

        guard let url = track.coverURL else { return }
        artworkLoadingTrackID = track.id
        Task { [weak self] in
            let image = await CoverStore.shared.load(url, pixels: 600)
            await MainActor.run {
                if self?.artworkLoadingTrackID == track.id { self?.artworkLoadingTrackID = nil }
            }
            guard let image else { return }
            await MainActor.run {
                guard let self, self.current?.id == track.id else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                var current = (nowPlayingSession?.nowPlayingInfoCenter ?? MPNowPlayingInfoCenter.default()).nowPlayingInfo ?? [:]
                current[MPMediaItemPropertyArtwork] = artwork
                (nowPlayingSession?.nowPlayingInfoCenter ?? MPNowPlayingInfoCenter.default()).nowPlayingInfo = current
                if var itemInfo = av.currentItem?.nowPlayingInfo {
                    itemInfo[MPMediaItemPropertyArtwork] = artwork
                    av.currentItem?.nowPlayingInfo = itemInfo
                }
                self.artworkTrackID = track.id
            }
        }
    }

    /// 播放 / 暂停 / 拖进度 / 时长就绪时只更新进度与速率，保留已写入的封面。
    private func refreshNowPlaying() {
        guard let track = current else { return }
        var info = (nowPlayingSession?.nowPlayingInfoCenter ?? MPNowPlayingInfoCenter.default()).nowPlayingInfo ?? [:]
        // 信息还属于上一首（或还没写过）就整份重写，顺带补封面。
        if info[MPMediaItemPropertyTitle] as? String != track.title
            || info[MPMediaItemPropertyAlbumTitle] as? String != track.album {
            updateNowPlaying(track)
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        (nowPlayingSession?.nowPlayingInfoCenter ?? MPNowPlayingInfoCenter.default()).nowPlayingInfo = info
        // iOS 不看 playbackState（那是 macOS 的），播放状态靠上面的 PlaybackRate。
        // 封面还没补上（刚切歌就暂停等情况）时再补一次。
        if artworkTrackID != track.id, artworkLoadingTrackID != track.id,
           info[MPMediaItemPropertyArtwork] == nil {
            updateNowPlaying(track)
        }
    }
}
