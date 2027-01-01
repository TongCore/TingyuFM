import AVFoundation
import Combine
import MediaPlayer
import TingyuCore
import UIKit

@MainActor final class Player: NSObject, ObservableObject, MPNowPlayingSessionDelegate {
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
    private let av = AVPlayer()
    // 让媒体信息、遥控命令和实际出声的 AVPlayer 共用同一个会话。
    private lazy var session: MPNowPlayingSession = {
        let session = MPNowPlayingSession(players: [av])
        session.automaticallyPublishesNowPlayingInfo = false
        session.delegate = self
        return session
    }()
    private var activationPending = false
    private var timer: Timer?
    private var loginObservation: AnyCancellable?
    private let access: Access
    /// 已写入锁屏 / 灵动岛的封面属于哪首歌，切歌后旧封面异步回来不能覆盖新歌。
    private var artworkTrackID: String?
    private var artworkLoadingTrackID: String?
    private var resumeAfterInterruption = false
    private var statusObservation: NSKeyValueObservation?
    /// 刚 seek 的目标时间与时刻：seek 落地前定时器读到的还是旧进度，
    /// 不挡一下歌词高亮和自动滚动会先跳回去再跳回来。
    private var seekTarget: (time: Double, at: Date)?

    private static let diagnosticClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
        return formatter
    }()
    private var events: [String] = []
    private var diagnosticObservers: [NSObjectProtocol] = []

    deinit {
        for observer in diagnosticObservers { NotificationCenter.default.removeObserver(observer) }
    }

    nonisolated func nowPlayingSessionDidChangeActive(_ session: MPNowPlayingSession) {
        Task { @MainActor [weak self] in self?.record("系统会话激活状态变化") }
    }

    nonisolated func nowPlayingSessionDidChangeCanBecomeActive(_ session: MPNowPlayingSession) {
        Task { @MainActor [weak self] in self?.record("系统会话可用性变化") }
    }

    private func observeDiagnostics() {
        let names: [(Notification.Name, String)] = [
            (UIApplication.didEnterBackgroundNotification, "进入后台"),
            (UIApplication.willEnterForegroundNotification, "即将返回前台"),
            (UIApplication.willResignActiveNotification, "App 即将失去焦点"),
            (AVAudioSession.routeChangeNotification, "音频输出变化"),
            (AVAudioSession.mediaServicesWereLostNotification, "系统媒体服务断开")
        ]
        for (name, label) in names {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.record(label) }
            }
            diagnosticObservers.append(observer)
        }
        record("播放器初始化")
    }

    private func snapshot(_ event: String) -> String {
        let audio = AVAudioSession.sharedInstance()
        let outputs = audio.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let state: String
        switch av.timeControlStatus {
        case .paused: state = "暂停"
        case .waitingToPlayAtSpecifiedRate: state = "等待"
        case .playing: state = "播放"
        @unknown default: state = "未知"
        }
        let info = session.nowPlayingInfoCenter.nowPlayingInfo
        let id = (info?[MPMediaItemPropertyPersistentID] as? NSNumber)?.uint64Value
        let matched = current.map { id == Self.persistentID(for: $0) } ?? false
        let stamp = Self.diagnosticClock.string(from: Date())
        return "\(stamp) \(event) | \(state) rate=\(av.rate) active=\(session.isActive) canActivate=\(session.canBecomeActive) pending=\(activationPending) info=\(info != nil) matched=\(matched) otherAudio=\(audio.isOtherAudioPlaying) output=\(outputs)"
    }

    private func record(_ event: String) {
        events.append(snapshot(event))
        if events.count > 100 { events.removeFirst(events.count - 100) }
    }

    func diagnosticReport(mark: Bool = false) -> String {
        if mark { record("用户标记：刚刚跳错 App") }
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let header = """
        荔枝音乐 \(version) (\(build)) · iOS \(UIDevice.current.systemVersion)
        Bundle ID \(bundle.bundleIdentifier ?? "?")
        active 为本 App 播放会话状态，matched 为媒体信息与选曲是否一致。
        iOS 未提供灵动岛点按记录或目标 App。用户标记时间为返回后手动记录。
        """
        return ([header, snapshot("当前状态"), "最近事件（从早到晚）"] + events).joined(separator: "\n")
    }

    func clearDiagnostics() { events.removeAll() }

    private func activateAudioSession() -> Bool {
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .default, options: [])
            try audio.setActive(true)
            record("音频激活成功")
            return true
        } catch {
            record("音频激活失败 code=\((error as NSError).code)")
            av.pause()
            playing = false
            self.error = "无法激活音频会话：\(error.localizedDescription)"
            refreshNowPlaying()
            return false
        }
    }

    private func claimNowPlaying(retry: Bool = true) {
        guard playing, av.currentItem != nil, !activationPending else { return }
        refreshNowPlaying()
        record(retry ? "检查播放会话" : "重试播放会话")
        guard !session.isActive else { return }
        activationPending = true
        session.becomeActiveIfPossible { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                self.activationPending = false
                self.record(success ? "激活回调成功" : "激活回调失败")
                guard self.playing else { return }
                if success {
                    self.refreshNowPlaying()
                } else if retry, self.av.timeControlStatus == .playing {
                    // 缓冲结束可能早于激活回调。仅在仍播放时补试一次。
                    try? await Task.sleep(for: .milliseconds(500))
                    guard self.av.timeControlStatus == .playing else { return }
                    self.claimNowPlaying(retry: false)
                } else if !success {
                    NSLog("荔枝音乐：系统未激活 Now Playing 会话")
                }
            }
        }
    }

    private func startPlayback(_ track: Track, url: URL) {
        guard access.loggedIn, activateAudioSession() else { return }
        let item = AVPlayerItem(url: url)
        av.replaceCurrentItem(with: item)
        playing = true
        updateNowPlaying(track)
        av.play()
        claimNowPlaying()
    }

    private func resumePlayback() {
        guard av.currentItem != nil, activateAudioSession() else { return }
        playing = true
        refreshNowPlaying()
        av.play()
        claimNowPlaying()
    }

    init(access: Access) {
        self.access = access
        super.init()
        loginObservation = access.$loggedIn.sink { [weak self] loggedIn in
            guard !loggedIn, let self else { return }
            self.timer?.invalidate()
            self.resumeAfterInterruption = false
            self.av.pause()
            self.av.replaceCurrentItem(with: nil)
            self.playing = false
            self.queue = []
            self.session.nowPlayingInfoCenter.nowPlayingInfo = nil
        }
        observeDiagnostics()
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self,
                      let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                self.record(type == .began ? "音频中断开始" : "音频中断结束")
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
                self.record("系统媒体服务重置")
                if self.playing { self.resumePlayback() } else { self.refreshNowPlaying() }
            }
        }
        // 回到前台且正在播时重新声明一次，免得岛还挂在别的 App 名下。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.record("App 恢复前台活动")
                guard let self, self.playing, self.av.timeControlStatus == .playing else { return }
                self.claimNowPlaying()
            }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.repeatOne { self.seek(0); self.resumePlayback() }
                else { self.next() }
            }
        }
        // 缓冲结束后再次检查系统是否已激活会话。
        statusObservation = av.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let started = player.timeControlStatus == .playing
            Task { @MainActor in
                self?.record("播放状态变化")
                guard started else { return }
                guard let self, self.playing, self.av.timeControlStatus == .playing else { return }
                self.claimNowPlaying()
            }
        }
        let center = session.remoteCommandCenter
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.record("收到遥控：播放"); self?.resumePlayback() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.record("收到遥控：暂停"); self?.av.pause(); self?.playing = false; self?.refreshNowPlaying() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.record("收到遥控：切换播放"); self?.toggle() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.record("收到遥控：下一首"); self?.next() }; return .success }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.record("收到遥控：上一首"); self?.previous() }; return .success }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.record("收到遥控：拖动进度"); self?.seek(event.positionTime) }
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
        session.nowPlayingInfoCenter.nowPlayingInfo = info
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
                var current = self.session.nowPlayingInfoCenter.nowPlayingInfo ?? [:]
                current[MPMediaItemPropertyArtwork] = artwork
                self.session.nowPlayingInfoCenter.nowPlayingInfo = current
                self.artworkTrackID = track.id
            }
        }
    }

    /// 播放 / 暂停 / 拖进度 / 时长就绪时只更新进度与速率，保留已写入的封面。
    private func refreshNowPlaying() {
        guard let track = current else { return }
        var info = session.nowPlayingInfoCenter.nowPlayingInfo ?? [:]
        // 信息还属于上一首（或还没写过）就整份重写，顺带补封面。
        if info[MPMediaItemPropertyTitle] as? String != track.title
            || info[MPMediaItemPropertyAlbumTitle] as? String != track.album {
            updateNowPlaying(track)
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = time
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        session.nowPlayingInfoCenter.nowPlayingInfo = info
        // iOS 不看 playbackState（那是 macOS 的），播放状态靠上面的 PlaybackRate。
        // 封面还没补上（刚切歌就暂停等情况）时再补一次。
        if artworkTrackID != track.id, artworkLoadingTrackID != track.id,
           info[MPMediaItemPropertyArtwork] == nil {
            updateNowPlaying(track)
        }
    }
}
