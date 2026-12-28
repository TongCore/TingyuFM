import SwiftUI
import TingyuCore

@main struct TingyuApp: App {
    @StateObject private var access = Access()
    var body: some Scene {
        WindowGroup { RootView(access: access) }
    }
}

struct RootView: View {
    @ObservedObject var access: Access
    @StateObject private var player: Player
    @State private var albums: [Album] = []
    @State private var query = ""
    @State private var showPlayer = false
    @State private var showLogin = false

    init(access: Access) {
        self.access = access
        _player = StateObject(wrappedValue: Player(access: access))
    }

    var filtered: [Album] {
        query.isEmpty ? albums : albums.filter { $0.name.localizedCaseInsensitiveContains(query) || $0.tracks.contains { $0.title.localizedCaseInsensitiveContains(query) } }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 16) {
                    ForEach(filtered) { album in
                        NavigationLink(value: album) {
                            VStack(alignment: .leading, spacing: 8) {
                                AsyncImage(url: album.coverURL) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.3) }
                                    .aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 14))
                                Text(album.name).font(.headline).lineLimit(1)
                                Text("\(album.tracks.count) 首").font(.caption).foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.plain)
                    }
                }.padding()
            }
            .navigationTitle("听屿 FM")
            .searchable(text: $query, prompt: "搜索专辑或歌曲")
            .toolbar {
                Button(access.loggedIn ? "已登录" : "邮箱授权") { showLogin = true }
            }
            .navigationDestination(for: Album.self) { album in
                List {
                    Button("播放全部") { player.play(queue: album.tracks, index: 0); showPlayer = true }
                    ForEach(Array(album.tracks.enumerated()), id: \.element.id) { offset, track in
                        Button {
                            player.play(queue: album.tracks, index: offset); showPlayer = true
                        } label: {
                            HStack {
                                Text("\(offset + 1)").foregroundStyle(.secondary).frame(width: 28)
                                Text(track.title).foregroundStyle(.primary)
                                Spacer()
                                if player.current?.id == track.id { Image(systemName: "speaker.wave.2.fill") }
                            }
                        }
                    }
                }.navigationTitle(album.name)
            }
            .safeAreaInset(edge: .bottom) {
                if let track = player.current {
                    Button { showPlayer = true } label: {
                        HStack {
                            AsyncImage(url: track.coverURL) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                                .frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading) {
                                Text(track.title).lineLimit(1)
                                Text(track.album).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.largeTitle) }
                        }.padding(10).background(.ultraThinMaterial)
                    }.buttonStyle(.plain)
                }
            }
        }
        .sheet(isPresented: $showPlayer) { PlayerView(player: player) }
        .sheet(isPresented: $showLogin) { LoginView(access: access) }
        .task {
            if let url = Bundle.main.url(forResource: "catalog", withExtension: "json"),
               let data = try? Data(contentsOf: url),
               let tracks = try? JSONDecoder().decode([Track].self, from: data) {
                albums = Catalog.albums(from: tracks)
            }
        }
    }
}

struct PlayerView: View {
    @ObservedObject var player: Player
    @State private var tab = 0
    var body: some View {
        VStack(spacing: 16) {
            if let track = player.current {
                AsyncImage(url: track.coverURL) { $0.resizable().scaledToFill() } placeholder: { Color.gray }
                    .frame(width: 240, height: 240).clipShape(RoundedRectangle(cornerRadius: 20))
                Text(track.title).font(.title2.bold())
                Text(track.album).foregroundStyle(.secondary)
            }
            if !player.error.isEmpty { Text(player.error).foregroundStyle(.red).font(.caption) }
            Slider(value: Binding(get: { player.time }, set: { player.seek($0) }), in: 0...max(player.duration, 1))
            HStack {
                Text(format(player.time)); Spacer(); Text(format(player.duration))
            }.font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 36) {
                Button { player.previous() } label: { Image(systemName: "backward.fill").font(.title) }
                Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 64)) }
                Button { player.next() } label: { Image(systemName: "forward.fill").font(.title) }
            }
            Picker("", selection: $tab) { Text("歌词").tag(0); Text("队列").tag(1) }.pickerStyle(.segmented)
            if tab == 0 {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(player.lyrics) { line in
                                Text(line.text)
                                    .foregroundStyle(line.time <= player.time ? .primary : .secondary)
                                    .fontWeight(line.time <= player.time ? .bold : .regular)
                                    .id(line.id)
                            }
                            if player.lyrics.isEmpty { Text("暂无歌词").foregroundStyle(.secondary) }
                        }.padding()
                    }
                    .onChange(of: player.time) { _, _ in
                        if let line = player.lyrics.last(where: { $0.time <= player.time }) {
                            withAnimation { proxy.scrollTo(line.id, anchor: .center) }
                        }
                    }
                }
            } else {
                List(Array(player.queue.enumerated()), id: \.element.id) { offset, track in
                    Button { player.play(queue: player.queue, index: offset) } label: {
                        HStack { Text(track.title); Spacer(); if offset == player.index { Image(systemName: "speaker.wave.2.fill") } }
                    }
                }
            }
        }.padding()
    }
    private func format(_ value: Double) -> String {
        let total = Int(value); return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct LoginView: View {
    @ObservedObject var access: Access
    @State private var code = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("邮箱授权") {
                    TextField("邮箱", text: $access.email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    Button("发送授权码") { Task { await access.sendCode() } }
                    TextField("6 位授权码", text: $code).keyboardType(.numberPad)
                    Button("登录") { Task { await access.verify(code: code); if access.loggedIn { dismiss() } } }
                    if !access.message.isEmpty { Text(access.message).font(.caption).foregroundStyle(.secondary) }
                }
                if access.loggedIn { Button("退出登录", role: .destructive) { access.logout() } }
            }.navigationTitle("登录")
        }
    }
}
