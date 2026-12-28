import SwiftUI
import UIKit
import ImageIO
import TingyuCore

// 界面照轻刷那套：墨蓝底（#161823）、卡片墙双列小间隙、顶部频道字、
// 底部玻璃胶囊播放条。代码自己写的，只借版式和配色。

extension Color {
    static let page = Color(red: 0x16 / 255, green: 0x18 / 255, blue: 0x23 / 255)
    static let grouped = Color(red: 0x0E / 255, green: 0x0F / 255, blue: 0x1A / 255)
    static let card = Color(red: 0x1D / 255, green: 0x1F / 255, blue: 0x2A / 255)
    static let brand = Color(red: 0xFE / 255, green: 0x2C / 255, blue: 0x55 / 255)
}

/// 封面加载：自己拉、自己缓存、失败重试。
/// 之前用 AsyncImage 一片灰——封面地址是相对路径拼出来的，
/// 这里改成绝对地址直拉，带浏览器 UA，解码时缩到需要的尺寸。
struct CoverImage: View {
    let url: URL?
    var pixels = 640
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [.card, .grouped], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let shown = image ?? url.flatMap({ CoverStore.shared.cached($0) }) {
                Image(uiImage: shown).resizable().scaledToFill().transition(.opacity)
            } else {
                Image(systemName: "music.note")
                    .font(.title2).foregroundStyle(.white.opacity(0.25))
            }
        }
        .clipped()
        .task(id: url) {
            guard let url else { image = nil; return }
            if let hit = CoverStore.shared.cached(url) { image = hit; return }
            image = nil
            let loaded = await CoverStore.shared.load(url, pixels: pixels)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

final class CoverStore: @unchecked Sendable {
    static let shared = CoverStore()
    private let cache = NSCache<NSURL, UIImage>()
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 128 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: config)
        cache.countLimit = 200
    }

    func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    func load(_ url: URL, pixels: Int) async -> UIImage? {
        if let hit = cached(url) { return hit }
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt))) }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = Self.downsample(data, pixels: pixels) else { continue }
            cache.setObject(image, forKey: url as NSURL)
            return image
        }
        return nil
    }

    private static func downsample(_ data: Data, pixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }
}

@main struct TingyuApp: App {
    @StateObject private var access = Access()
    var body: some Scene {
        WindowGroup { RootView(access: access).preferredColorScheme(.dark).tint(.white) }
    }
}

struct RootView: View {
    @ObservedObject var access: Access
    @StateObject private var player: Player
    @State private var albums: [Album] = []
    @State private var tab = 0               // 0 刷歌（全屏上下滑）1 专辑墙 2 歌曲
    @State private var feedID: String?
    @State private var query = ""
    @State private var searching = false
    @State private var showPlayer = false
    @State private var showLogin = false

    init(access: Access) {
        self.access = access
        _player = StateObject(wrappedValue: Player(access: access))
    }

    private var shownAlbums: [Album] {
        query.isEmpty ? albums : albums.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.tracks.contains { $0.title.localizedCaseInsensitiveContains(query) }
        }
    }
    private var shownTracks: [Track] {
        let all = albums.flatMap(\.tracks)
        return query.isEmpty ? all : all.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.album.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Color.page.ignoresSafeArea()
                VStack(spacing: 0) {
                    topBar
                    if searching { searchField }
                    if tab == 0 { feed } else if tab == 1 { albumWall } else { songList }
                }
                if let track = player.current {
                    playerPill(track).padding(.horizontal, 12).padding(.bottom, 8)
                }
            }
            .navigationBarHidden(true)
            .navigationDestination(for: Album.self) { album in
                AlbumView(album: album, player: player) { showPlayer = true }
            }
        }
        .sheet(isPresented: $showPlayer) { PlayerView(player: player).presentationDetents([.large]) }
        .sheet(isPresented: $showLogin) { LoginView(access: access) }
        .task {
            if albums.isEmpty,
               let url = Bundle.main.url(forResource: "catalog", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let tracks = try? JSONDecoder().decode([Track].self, from: data) {
                albums = Catalog.albums(from: tracks)
            }
        }
    }

    // 顶部：频道字 + 搜索 + 我，和轻刷首页顶栏一个排法
    private var topBar: some View {
        HStack(spacing: 18) {
            channel("刷歌", 0)
            channel("专辑", 1)
            channel("歌曲", 2)
            Spacer()
            Button { withAnimation(.smooth(duration: 0.25)) { searching.toggle(); if !searching { query = "" } } } label: {
                Image(systemName: "magnifyingglass").font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(.rect)
            }.accessibilityLabel("搜索")
            Button { showLogin = true } label: {
                Image(systemName: access.loggedIn ? "person.fill" : "person")
                    .font(.title3.weight(.semibold)).frame(width: 44, height: 44).contentShape(.rect)
            }.accessibilityLabel(access.loggedIn ? "已登录" : "邮箱授权")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private func channel(_ title: String, _ value: Int) -> some View {
        let isOn = tab == value
        return Button {
            withAnimation(.smooth(duration: 0.3)) { tab = value }
        } label: {
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: isOn ? 18 : 16, weight: isOn ? .bold : .regular))
                    .foregroundStyle(.white.opacity(isOn ? 1 : 0.55))
                Capsule().fill(isOn ? Color.brand : .clear).frame(width: 18, height: 3)
            }
            .frame(height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.white.opacity(0.5))
            TextField("搜索专辑或歌曲", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.white.opacity(0.4))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14).frame(height: 40)
        .background(Color.white.opacity(0.08), in: .capsule)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }


    // 全屏上下滑刷歌：一屏一张专辑，封面铺满背景虚化，中间大封面，
    // 右侧竖条（歌词 / 曲目 / 下一首），上滑下一张、下滑上一张。
    // 已经在播时滑到哪张就自动播哪张；还没播过时不自动出声，点大封面播。
    private var feed: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(shownAlbums) { album in
                        FeedPage(album: album, player: player,
                                 openPlayer: { showPlayer = true })
                            .frame(width: geo.size.width, height: geo.size.height)
                            .id(album.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $feedID)
            .scrollIndicators(.hidden)
            .onChange(of: feedID) { _, newID in
                guard let newID, player.current != nil,
                      let album = shownAlbums.first(where: { $0.id == newID }),
                      player.current?.directory != album.directory,
                      !album.tracks.isEmpty else { return }
                player.play(queue: album.tracks, index: 0)
            }
        }
    }

    // 双列卡片墙：封面、标题、曲数，间隙 4、圆角 6，和轻刷墙一样紧
    private var albumWall: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                ForEach(shownAlbums) { album in
                    NavigationLink(value: album) { AlbumCard(album: album) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, player.current == nil ? 12 : 84)
            if shownAlbums.isEmpty && !albums.isEmpty {
                Text("没找到").foregroundStyle(.white.opacity(0.5)).padding(.top, 60)
            }
        }
        .scrollIndicators(.hidden)
    }

    private var songList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(shownTracks.enumerated()), id: \.element.id) { offset, track in
                    Button {
                        player.play(queue: shownTracks, index: offset); showPlayer = true
                    } label: {
                        HStack(spacing: 12) {
                            CoverImage(url: track.coverURL, pixels: 160)
                                .frame(width: 52, height: 52)
                                .clipShape(.rect(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title).font(.callout.weight(.medium)).lineLimit(1)
                                Text(track.album).font(.caption).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                            }
                            Spacer()
                            if player.current?.id == track.id {
                                Image(systemName: player.playing ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundStyle(Color.brand)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, player.current == nil ? 12 : 84)
        }
        .scrollIndicators(.hidden)
    }

    // 底部玻璃胶囊：封面 + 歌名 + 播放，底下透出进度，和轻刷那条玻璃一个意思
    private func playerPill(_ track: Track) -> some View {
        HStack(spacing: 10) {
            CoverImage(url: track.coverURL, pixels: 120)
                .frame(width: 38, height: 38).clipShape(.rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title).font(.footnote.weight(.semibold)).lineLimit(1)
                Text(track.album).font(.caption2).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(.circle)
            }.accessibilityLabel(player.playing ? "暂停" : "播放")
            Button { player.next() } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 44).contentShape(.circle)
            }.accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
        .padding(.leading, 8).padding(.trailing, 6).frame(height: 56)
        .background {
            ZStack(alignment: .leading) {
                Capsule().fill(.ultraThinMaterial)
                if player.duration > 0 {
                    GeometryReader { geo in
                        Capsule().fill(Color.white.opacity(0.14))
                            .frame(width: geo.size.width * min(max(player.time / player.duration, 0), 1))
                    }
                }
            }
            .overlay { Capsule().strokeBorder(Color.white.opacity(0.12)) }
        }
        .clipShape(.capsule)
        .contentShape(.capsule)
        .onTapGesture { showPlayer = true }
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }
}


/// 刷歌一屏：虚化封面背景 + 大封面 + 右侧竖条 + 底部歌名。
private struct FeedPage: View {
    let album: Album
    @ObservedObject var player: Player
    let openPlayer: () -> Void

    private var isThisAlbum: Bool { player.current?.directory == album.directory }
    private var shownTrack: Track? { isThisAlbum ? player.current : album.tracks.first }

    var body: some View {
        ZStack {
            CoverImage(url: album.coverURL, pixels: 480)
                .ignoresSafeArea()
                .blur(radius: 42)
                .overlay(Color.black.opacity(0.45))
            LinearGradient(colors: [.clear, .black.opacity(0.55)],
                           startPoint: .center, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer(minLength: 0)
                Button { toggleAlbum() } label: {
                    CoverImage(url: album.coverURL, pixels: 900)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 16))
                        .overlay {
                            if !(isThisAlbum && player.playing) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 44, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 84, height: 84)
                                    .background(.black.opacity(0.35), in: .circle)
                            }
                        }
                        .shadow(color: .black.opacity(0.55), radius: 28, y: 14)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 34)
                .accessibilityLabel(isThisAlbum && player.playing ? "暂停" : "播放\(album.name)")

                VStack(spacing: 5) {
                    Text(shownTrack?.title ?? album.name)
                        .font(.title3.bold()).lineLimit(1)
                    Text("\(album.name) · \(album.tracks.count) 首")
                        .font(.subheadline).foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                    if isThisAlbum, player.duration > 0 {
                        ProgressView(value: min(max(player.time / player.duration, 0), 1))
                            .tint(Color.brand)
                            .padding(.horizontal, 44).padding(.top, 6)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 76)

            // 右侧竖条，和轻刷视频页一个排法
            VStack(spacing: 22) {
                Spacer()
                railButton(isThisAlbum && player.playing ? "pause.fill" : "play.fill",
                           isThisAlbum && player.playing ? "暂停" : "播放") { toggleAlbum() }
                railButton("text.quote", "歌词") {
                    if !isThisAlbum { player.play(queue: album.tracks, index: 0) }
                    openPlayer()
                }
                NavigationLink(value: album) {
                    railLabel("music.note.list", "曲目")
                }.buttonStyle(.plain)
                railButton("forward.fill", "下一首") {
                    if isThisAlbum { player.next() }
                    else { player.play(queue: album.tracks, index: 0) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.trailing, 12).padding(.bottom, 96)
        }
        .clipped()
    }

    private func toggleAlbum() {
        if isThisAlbum { player.toggle() }
        else if !album.tracks.isEmpty { player.play(queue: album.tracks, index: 0) }
    }

    private func railLabel(_ icon: String, _ title: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 24, weight: .semibold))
                .frame(width: 48, height: 48)
                .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
            Text(title).font(.caption2.weight(.medium))
                .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
        }
        .foregroundStyle(.white)
        .contentShape(.rect)
    }

    private func railButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { railLabel(icon, title) }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
    }
}

private struct AlbumCard: View {
    let album: Album
    var body: some View {
        VStack(spacing: 0) {
            CoverImage(url: album.coverURL)
                .aspectRatio(1, contentMode: .fit)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "play.fill").font(.system(size: 9)).foregroundStyle(.white)
                        .frame(width: 22, height: 22).background(.black.opacity(0.35), in: .circle)
                        .padding(8)
                }
            VStack(alignment: .leading, spacing: 7) {
                Text(album.name)
                    .font(.subheadline.weight(.medium)).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 5) {
                    Image(systemName: "music.note").font(.system(size: 10))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.1), in: .circle)
                    Text("听屿 FM").lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "music.note.list").imageScale(.medium)
                    Text("\(album.tracks.count)").monospacedDigit().fixedSize()
                }
                .font(.caption).foregroundStyle(.white.opacity(0.55))
            }
            .foregroundStyle(.white)
            .padding(8)
        }
        .background(Color.card)
        .clipShape(.rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}

struct AlbumView: View {
    let album: Album
    @ObservedObject var player: Player
    let openPlayer: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.page.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 0) {
                    HStack(spacing: 16) {
                        CoverImage(url: album.coverURL)
                            .frame(width: 128, height: 128)
                            .clipShape(.rect(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 8) {
                            Text(album.name).font(.title3.bold()).lineLimit(3)
                            Text("\(album.tracks.count) 首").font(.caption)
                                .foregroundStyle(.white.opacity(0.55))
                            Spacer(minLength: 0)
                            HStack(spacing: 10) {
                                Button {
                                    player.play(queue: album.tracks, index: 0); openPlayer()
                                } label: {
                                    Label("播放全部", systemImage: "play.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 16).frame(height: 38)
                                        .background(Color.brand, in: .capsule)
                                }
                                Button {
                                    player.play(queue: album.tracks.shuffled(), index: 0); openPlayer()
                                } label: {
                                    Image(systemName: "shuffle")
                                        .frame(width: 38, height: 38)
                                        .background(Color.white.opacity(0.1), in: .circle)
                                }.accessibilityLabel("随机播放")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(.white)
                    .padding(16)

                    LazyVStack(spacing: 0) {
                        ForEach(Array(album.tracks.enumerated()), id: \.element.id) { offset, track in
                            Button {
                                player.play(queue: album.tracks, index: offset); openPlayer()
                            } label: {
                                HStack(spacing: 14) {
                                    Text("\(offset + 1)")
                                        .font(.callout).monospacedDigit()
                                        .foregroundStyle(player.current?.id == track.id ? Color.brand : .white.opacity(0.45))
                                        .frame(width: 28)
                                    Text(track.title).font(.callout).lineLimit(1)
                                    Spacer()
                                    if player.current?.id == track.id {
                                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.brand)
                                    }
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16).padding(.vertical, 13)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
            .scrollIndicators(.hidden)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.page, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.semibold))
                }.accessibilityLabel("返回")
            }
        }
    }
}

struct PlayerView: View {
    @ObservedObject var player: Player
    @State private var tab = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.grouped.ignoresSafeArea()
            VStack(spacing: 18) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down").font(.body.weight(.semibold))
                            .frame(width: 44, height: 44).contentShape(.circle)
                    }.accessibilityLabel("收起")
                    Spacer()
                    Text(player.current?.album ?? "听屿 FM")
                        .font(.subheadline.weight(.medium)).lineLimit(1)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }

                // 三页左右滑：大封面 / 歌词页 / 队列
                TabView(selection: $tab) {
                    coverPage.tag(0)
                    lyrics.tag(1)
                    queue.tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .always))

                if let track = player.current {
                    VStack(spacing: 4) {
                        Text(track.title).font(.title3.bold()).lineLimit(1)
                        Text(track.album).font(.subheadline).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                    }
                }
                if !player.error.isEmpty {
                    Text(player.error).foregroundStyle(Color.brand).font(.caption)
                }

                VStack(spacing: 6) {
                    Slider(value: Binding(get: { player.time }, set: { player.seek($0) }),
                           in: 0...max(player.duration, 1))
                        .tint(Color.brand)
                    HStack {
                        Text(format(player.time)); Spacer(); Text(format(player.duration))
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.55))
                }

                HStack(spacing: 44) {
                    Button { player.previous() } label: {
                        Image(systemName: "backward.fill").font(.title2)
                            .frame(width: 52, height: 52).contentShape(.circle)
                    }.accessibilityLabel("上一首")
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .frame(width: 68, height: 68)
                            .background(Color.brand, in: .circle)
                    }.accessibilityLabel(player.playing ? "暂停" : "播放")
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title2)
                            .frame(width: 52, height: 52).contentShape(.circle)
                    }.accessibilityLabel("下一首")
                }

            }
            .foregroundStyle(.white)
            .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 20)
        }
        .preferredColorScheme(.dark)
    }

    // 大封面页：封面尽量铺满宽度，点封面播放/暂停
    private var coverPage: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            VStack {
                Spacer(minLength: 0)
                if let track = player.current {
                    Button { player.toggle() } label: {
                        CoverImage(url: track.coverURL, pixels: 1080)
                            .frame(width: side, height: side)
                            .clipShape(.rect(cornerRadius: 18))
                            .overlay {
                                if !player.playing {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 40, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 80, height: 80)
                                        .background(.black.opacity(0.35), in: .circle)
                                }
                            }
                            .shadow(color: .black.opacity(0.55), radius: 28, y: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(player.playing ? "暂停" : "播放")
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.bottom, 28)
    }

    // 歌词页：整页歌词，当前行放大高亮并自动滚到中间
    private var lyrics: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(player.lyrics) { line in
                        let isCurrent = line.id == player.lyrics.last(where: { $0.time <= player.time })?.id
                        Text(line.text)
                            .font(isCurrent ? .title3.weight(.bold) : .body)
                            .foregroundStyle(isCurrent ? .white : .white.opacity(0.38))
                            .animation(.smooth(duration: 0.25), value: isCurrent)
                            .multilineTextAlignment(.center)
                            .id(line.id)
                    }
                    if player.lyrics.isEmpty {
                        Text("暂无歌词").foregroundStyle(.white.opacity(0.4)).padding(.top, 30)
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 40)
            }
            .scrollIndicators(.hidden)
            .onChange(of: player.time) { _, _ in
                if let line = player.lyrics.last(where: { $0.time <= player.time }) {
                    withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo(line.id, anchor: .center) }
                }
            }
        }
    }

    private var queue: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(player.queue.enumerated()), id: \.element.id) { offset, track in
                    Button { player.play(queue: player.queue, index: offset) } label: {
                        HStack(spacing: 12) {
                            CoverImage(url: track.coverURL, pixels: 120)
                                .frame(width: 40, height: 40).clipShape(.rect(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(track.title).font(.callout).lineLimit(1)
                                Text(track.album).font(.caption)
                                    .foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                            }
                            Spacer()
                            if offset == player.index {
                                Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.brand)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.vertical, 6).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
    }

    private func format(_ value: Double) -> String {
        let total = Int(value)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct LoginView: View {
    @ObservedObject var access: Access
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.page.ignoresSafeArea()
                VStack(spacing: 16) {
                    CoverImage(url: nil, pixels: 120)
                        .frame(width: 72, height: 72).clipShape(.rect(cornerRadius: 18))
                        .overlay {
                            Image(systemName: "music.note")
                                .font(.title).foregroundStyle(Color.brand)
                        }
                    Text(access.loggedIn ? "已登录" : "邮箱授权")
                        .font(.title3.bold())
                    Text("名单内邮箱走自有服务器直连，其余走免费通道")
                        .font(.caption).foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)

                    field("邮箱", text: $access.email, keyboard: .emailAddress)
                    Button { Task { await access.sendCode() } } label: {
                        Text("发送授权码").font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color.white.opacity(0.1), in: .capsule)
                    }
                    field("6 位授权码", text: $code, keyboard: .numberPad)
                    Button {
                        Task { await access.verify(code: code); if access.loggedIn { dismiss() } }
                    } label: {
                        Text("登录").font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(Color.brand, in: .capsule)
                    }
                    if !access.message.isEmpty {
                        Text(access.message).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                    if access.loggedIn {
                        Button("退出登录", role: .destructive) { access.logout() }
                            .foregroundStyle(Color.brand).padding(.top, 8)
                    }
                    Spacer()
                }
                .foregroundStyle(.white)
                .padding(24)
            }
            .navigationBarHidden(true)
        }
        .preferredColorScheme(.dark)
    }

    private func field(_ prompt: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        TextField(prompt, text: text)
            .keyboardType(keyboard)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .padding(.horizontal, 16).frame(height: 48)
            .background(Color.card, in: .rect(cornerRadius: 12))
    }
}
