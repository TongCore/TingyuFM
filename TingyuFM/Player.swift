import AVFoundation
import Combine
import MediaPlayer
import TingyuCore
import UIKit

@MainActor final class Player: NSObject, ObservableObject, MPNowPlayingSessionDelegate {
    @Published var queue: [Track] = []
    @Published var index = 0
    /// 界面上的播放意图：加载中为 true 表示加载完就播，此时点暂停会改掉意图，
    /// 加载完成不会再强制播放。真正出声与否看 loading 是否结束。
    @Published var playing = false
    /// 正在取链接或等 AVPlayerItem 就绪。
    @Published var loading = false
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
    private var interrupted = false
    private var statusObservation: NSKeyValueObservation?
    /// 刚 seek 的目标时间与时刻：seek 落地前定时器读到的还是旧进度，
    /// 不挡一下歌词高亮和自动滚动会先跳回去再跳回来。
    private var seekTarget: (time: Double, at: Date)?

    /// 播放代际：每次切歌 / 停止 / 退出登录都加一。异步取链接、歌词、封面、
    /// 失败回调回来时先对代际，旧请求晚返回（包括 A→B→A 这种同 id 的）
    /// 不能覆盖新歌的状态，更不能把新歌误报失败或误暂停。
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var stallGeneration = -1
    /// 用户想要的播放状态，与 loading 分开记：加载中暂停只改这里，
    /// 加载完成按这里决定播还是停在暂停。
    private var wantPlay = false
    /// 连续失败计数：失败自动下一首，但连着失败到上限就停下报错，
    /// 免得断网时把整个队列一路跳完。手动切歌或真播出声后清零。
    private var consecutiveFailures = 0
    private static let maxConsecutiveFailures = 3
    private var failureHandledGeneration = -1
    private var progressResetGeneration = -1
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemObservers: [NSObjectProtocol] = []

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
        for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
        itemStatusObservation?.invalidate()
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
            wantPlay = false
            playing = false
            loading = false
            self.error = "无法激活音频会话：\(error.localizedDescription)"
            refreshNowPlaying()
            return false
        }
    }

    private func claimNowPlaying(retry: Bool = true) {
        guard playing, av.currentItem != nil, !activationPending else { return }
        let gen = generation
        refreshNowPlaying()
        record(retry ? "检查播放会话" : "重试播放会话")
        guard !session.isActive else { return }
        activationPending = true
        session.becomeActiveIfPossible { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                self.activationPending = false
                self.record(success ? "激活回调成功" : "激活回调失败")
                guard self.playing, self.generation == gen else { return }
                if success {
                    self.refreshNowPlaying()
                } else if retry, self.av.timeControlStatus == .playing {
                    // 缓冲结束可能早于激活回调。仅在仍播放时补试一次。
                    try? await Task.sleep(for: .milliseconds(500))
                    guard self.generation == gen, self.playing,
                          self.av.timeControlStatus == .playing else { return }
                    self.claimNowPlaying(retry: false)
                } else if !success {
                    NSLog("荔枝音乐：系统未激活 Now Playing 会话")
                }
            }
        }
    }

    // MARK: - 单曲 item 的监听（失败 / 停滞 / 播完）

    private func removeItemObservers() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        for observer in itemObservers { NotificationCenter.default.removeObserver(observer) }
        itemObservers = []
    }

    private func installItemObservers(_ item: AVPlayerItem, track: Track, generation gen: Int) {
        removeItemObservers()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            let failure = observed.error
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.av.currentItem === observed else { return }
                switch status {
                case .readyToPlay:
                    self.loading = false
                    if self.wantPlay, !self.interrupted { self.playing = true }
                    self.refreshNowPlaying()
                case .failed:
                    self.handleFailure(generation: gen, track: track,
                                       message: failure?.localizedDescription ?? "播放失败")
                default:
                    break
                }
            }
        }
        let center = NotificationCenter.default
        itemObservers.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let failure = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.av.currentItem === item else { return }
                self.handleFailure(generation: gen, track: track,
                                   message: failure?.localizedDescription
                                       ?? item.error?.localizedDescription ?? "播放失败")
            }
        })
        itemObservers.append(center.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.av.currentItem === item else { return }
                self.scheduleStallCheck(track: track, item: item, generation: gen)
            }
        })
        itemObservers.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == gen,
                      self.av.currentItem === item else { return }
                self.handlePlayedToEnd(generation: gen)
            }
        })
    }

    /// 缓冲停滞先给 8 秒自愈：期间进度真往前走了或用户暂停了就不算失败；
    /// 8 秒后还没出声才报错并自动下一首，免得一次抖动就跳歌。
    private func scheduleStallCheck(track: Track, item: AVPlayerItem, generation gen: Int) {
        guard wantPlay, !interrupted, stallGeneration != gen else { return }
        stallGeneration = gen
        let startTime = av.currentTime().seconds
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            if self.stallGeneration == gen { self.stallGeneration = -1 }
            guard self.generation == gen, self.av.currentItem === item,
                  self.wantPlay, !self.interrupted else { return }
            let now = self.av.currentTime().seconds
            let advanced = (now.isFinite && startTime.isFinite) ? now - startTime : 0
            guard self.av.timeControlStatus != .playing, advanced < 1 else { return }
            self.handleFailure(generation: gen, track: track,
                               message: "缓冲停滞，网络可能不稳定")
        }
    }

    /// 加载失败 / item 失败 / 停滞统一走这里：先把实际音频停干净，
    /// 界面与声音一致；想播且还有下一首且没连着失败到上限就自动下一首，
    /// 失败原因留在 error 里带到下一首，播出声后清掉。
    private func handleFailure(generation gen: Int, track: Track, message: String) {
        guard gen == generation, failureHandledGeneration != gen else { return }
        failureHandledGeneration = gen
        stallTask?.cancel()
        stallGeneration = -1
        consecutiveFailures += 1
        loading = false
        removeItemObservers()
        av.pause()
        av.replaceCurrentItem(with: nil)
        time = 0
        duration = 0
        seekTarget = nil
        record("播放失败：\(track.title)")
        if wantPlay, !interrupted,
           consecutiveFailures < Self.maxConsecutiveFailures,
           index + 1 < queue.count {
            index += 1
            beginLoad(notice: "《\(track.title)》播放失败，已自动下一首：\(message)")
            return
        }
        wantPlay = false
        playing = false
        resumeAfterInterruption = false
        if consecutiveFailures >= Self.maxConsecutiveFailures, index + 1 < queue.count {
            error = "《\(track.title)》播放失败：\(message)（已连续失败 \(consecutiveFailures) 首，已停止自动跳歌）"
        } else {
            error = "《\(track.title)》播放失败：\(message)"
        }
        refreshNowPlaying()
    }

    private func handlePlayedToEnd(generation gen: Int) {
        guard gen == generation, current != nil else { return }
        if repeatOne {
            seek(0)
            wantPlay = true
            resumePlayback()
        } else if index + 1 < queue.count {
            wantPlay = true
            index += 1
            beginLoad()
        } else {
            wantPlay = false
            playing = false
            loading = false
            av.pause()
            refreshNowPlaying()
        }
    }

    /// 彻底停：旧音频、加载任务、锁屏信息一起清，界面不再挂着已停的歌。
    private func stopPlayback() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        stallTask?.cancel()
        stallGeneration = -1
        removeItemObservers()
        av.pause()
        av.replaceCurrentItem(with: nil)
        wantPlay = false
        playing = false
        loading = false
        resumeAfterInterruption = false
        time = 0
        duration = 0
        lyrics = []
        error = ""
        isLocal = false
        seekTarget = nil
        artworkTrackID = nil
        artworkLoadingTrackID = nil
        session.nowPlayingInfoCenter.nowPlayingInfo = nil
    }

    private func startPlayback(_ track: Track, url: URL, generation gen: Int) {
        guard gen == generation, current?.id == track.id else { return }
        guard access.loggedIn else {
            loading = false
            wantPlay = false
            playing = false
            error = "请先登录"
            refreshNowPlaying()
            return
        }
        guard activateAudioSession() else { return }
        let item = AVPlayerItem(url: url)
        installItemObservers(item, track: track, generation: gen)
        av.replaceCurrentItem(with: item)
        updateNowPlaying(track)
        if wantPlay, !interrupted {
            playing = true
            av.play()
            claimNowPlaying()
        } else {
            // 加载中用户已暂停（或正被来电等打断）：item 就位但不出声，
            // 界面停在暂停，用户再点播放才播。
            playing = false
            av.pause()
            refreshNowPlaying()
        }
    }

    private func resumePlayback() {
        guard current != nil, av.currentItem != nil else { return }
        wantPlay = true
        if interrupted {
            playing = false
            refreshNowPlaying()
            return
        }
        guard activateAudioSession() else { return }
        playing = true
        refreshNowPlaying()
        av.play()
        claimNowPlaying()
    }

    private func pausePlayback() {
        wantPlay = false
        resumeAfterInterruption = false
        av.pause()
        playing = false
        refreshNowPlaying()
    }

    private func playPlayback() {
        guard current != nil else { stopPlayback(); return }
        wantPlay = true
        if loading {
            playing = !interrupted
            refreshNowPlaying()
            return
        }
        if av.currentItem == nil {
            // 上一首加载失败后 item 已清掉：点播放就是重试当前这首。
            consecutiveFailures = 0
            beginLoad()
        } else {
            resumePlayback()
        }
    }

    init(access: Access) {
        self.access = access
        super.init()
        loginObservation = access.$loggedIn.sink { [weak self] loggedIn in
            guard !loggedIn, let self else { return }
            // 退出 / 登录被撤销：队列、音频、锁屏一起停，代际加一让
            // 在途的取链接请求回来也作废。定时器留着，重新登录还能用。
            self.queue = []
            self.index = 0
            self.consecutiveFailures = 0
            self.stopPlayback()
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
                    self.resumeAfterInterruption = self.wantPlay
                    self.interrupted = true
                    self.playing = false
                    self.refreshNowPlaying()
                } else if type == .ended {
                    self.interrupted = false
                    let options = AVAudioSession.InterruptionOptions(
                        rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                    if self.resumeAfterInterruption, options.contains(.shouldResume) {
                        self.wantPlay = true
                        if self.loading {
                            self.playing = true
                            self.refreshNowPlaying()
                        } else if self.av.currentItem != nil {
                            self.resumePlayback()
                        }
                    } else {
                        self.playing = false
                        self.refreshNowPlaying()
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
                // 媒体服务重置后旧 item 不可信：想播就重新加载当前这首，
                // 不想播就清掉 item，免得界面挂着一首实际放不出的歌。
                if self.wantPlay {
                    self.beginLoad()
                } else {
                    self.removeItemObservers()
                    self.av.pause()
                    self.av.replaceCurrentItem(with: nil)
                    self.loading = false
                    self.playing = false
                    self.refreshNowPlaying()
                }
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
        // 缓冲结束后再次检查系统是否已激活会话。
        statusObservation = av.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let started = player.timeControlStatus == .playing
            Task { @MainActor in
                self?.record("播放状态变化")
                guard started, let self else { return }
                self.loading = false
                if self.wantPlay, !self.interrupted { self.playing = true }
                guard self.playing, self.av.timeControlStatus == .playing else { return }
                self.claimNowPlaying()
            }
        }
        let center = session.remoteCommandCenter
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.record("收到遥控：播放"); self?.playPlayback() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.record("收到遥控：暂停"); self?.pausePlayback() }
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
                guard self.av.currentItem != nil else {
                    if self.time != 0 { self.time = 0 }
                    if self.duration != 0 { self.duration = 0 }
                    return
                }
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
                // 真播出声几秒才算这首成功：连续失败清零，
                // 自动跳歌时留下的失败提示也这时清掉。
                if self.playing, now >= 3, self.progressResetGeneration != self.generation {
                    self.progressResetGeneration = self.generation
                    self.consecutiveFailures = 0
                    if self.error.contains("已自动下一首") { self.error = "" }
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
        guard queue.indices.contains(index) else {
            // 空队列 / 序号越界：停掉旧音频并清锁屏，播放条随 current 为空消失，
            // 不能界面没歌了声音还在放。
            self.queue = queue
            self.index = queue.isEmpty ? 0 : index
            consecutiveFailures = 0
            stopPlayback()
            return
        }
        self.queue = queue
        self.index = index
        consecutiveFailures = 0
        wantPlay = true
        beginLoad()
    }

    private func beginLoad(notice: String? = nil) {
        generation += 1
        let gen = generation
        loadTask?.cancel()
        stallTask?.cancel()
        stallGeneration = -1
        loadTask = Task { [weak self] in
            await self?.load(generation: gen, notice: notice)
        }
    }

    private func load(generation gen: Int, notice: String?) async {
        guard gen == generation, let track = current else { return }
        // 切歌先停旧声：新歌加载失败时不能旧歌还在响、界面却显示新歌。
        removeItemObservers()
        av.pause()
        av.replaceCurrentItem(with: nil)
        loading = true
        playing = wantPlay && !interrupted
        error = notice ?? ""
        lyrics = []
        time = 0
        duration = 0
        seekTarget = nil
        isLocal = false
        updateNowPlaying(track)
        do {
            // 已下载到本地的歌直接放本地文件：离线可听，也不走网络授权。
            if let local = LocalLibrary.localURL(for: track) {
                guard gen == generation else { return }
                isLocal = true
                startPlayback(track, url: local, generation: gen)
                await loadLyrics(track, generation: gen)
                return
            }
            let url = try await access.audioURL(for: track)
            guard gen == generation, current?.id == track.id else { return }
            startPlayback(track, url: url, generation: gen)
            await loadLyrics(track, generation: gen)
        } catch {
            guard gen == generation else { return }
            if error is CancellationError { return }
            handleFailure(generation: gen, track: track,
                          message: error.localizedDescription)
        }
    }

    private func loadLyrics(_ track: Track, generation gen: Int) async {
        // 先读本地存好的歌词：下载过的歌离线也有歌词，不用等网络。
        if let cached = LyricsStore.cachedText(for: track) {
            guard gen == generation, current?.id == track.id else { return }
            lyrics = LRC.parse(cached)
            return
        }
        // 本地没有才联网拉，拉到顺手存本地，下次离线就能用。
        guard let text = await LyricsStore.fetchAndCache(track) else { return }
        guard gen == generation, current?.id == track.id else { return }
        lyrics = LRC.parse(text)
    }

    func toggle() {
        guard current != nil else { stopPlayback(); return }
        if loading {
            // 加载中点按只改意图：暂停了加载完也不播，再点才播。
            if wantPlay { pausePlayback() } else { playPlayback() }
        } else if playing {
            pausePlayback()
        } else {
            playPlayback()
        }
    }

    func next() {
        guard current != nil else { stopPlayback(); return }
        consecutiveFailures = 0
        guard index + 1 < queue.count else {
            // 已是最后一首：作废在途加载，停在当前这首的暂停状态。
            generation += 1
            loadTask?.cancel()
            stallTask?.cancel()
            stallGeneration = -1
            wantPlay = false
            playing = false
            loading = false
            av.pause()
            refreshNowPlaying()
            return
        }
        index += 1
        wantPlay = true
        beginLoad()
    }

    func previous() {
        guard current != nil else { stopPlayback(); return }
        consecutiveFailures = 0
        guard index > 0 else { seek(0); return }
        index -= 1
        wantPlay = true
        beginLoad()
    }

    func seek(_ value: Double) {
        guard current != nil, av.currentItem != nil else { return }
        let target = duration > 0 ? min(max(value, 0), duration) : max(value, 0)
        seekTarget = (target, Date())
        av.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
        time = target
        refreshNowPlaying()
    }

    /// 点歌词：跳到那句的时间播放。暂停时点了也直接播，
    /// 点歌词就是想听那一句，不用再按一次播放。
    func seekToLyric(_ line: LyricLine) {
        seek(line.time)
        wantPlay = true
        if loading {
            playing = !interrupted
            refreshNowPlaying()
        } else if !playing {
            playPlayback()
        }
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
        let gen = generation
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
                guard let self, self.generation == gen, self.current?.id == track.id else { return }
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
        guard let track = current else {
            session.nowPlayingInfoCenter.nowPlayingInfo = nil
            return
        }
        var info = session.nowPlayingInfoCenter.nowPlayingInfo ?? [:]
        // 信息还属于上一首（或还没写过）就整份重写，顺带补封面。
        // 按歌曲 id 的哈希认，不按歌名+专辑认：同名同专辑的不同歌也不能串。
        let shownID = (info[MPMediaItemPropertyPersistentID] as? NSNumber)?.uint64Value
        if shownID != Self.persistentID(for: track) {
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
