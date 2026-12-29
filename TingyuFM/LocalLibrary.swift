import Foundation
import TingyuCore

/// 本地歌曲：在 App 内下载的歌存在 Documents/Downloads，这里负责扫描、对应曲库、删除。
/// 下载时把「文件名 -> 歌曲 id」记进清单文件，同名歌也不会串；
/// 清单出现之前下的旧文件按歌名+扩展名对应回曲库。
@MainActor final class LocalLibrary: ObservableObject {
    static let shared = LocalLibrary()

    struct Song: Identifiable {
        var id: String { url.lastPathComponent }
        let track: Track?
        let url: URL
        let bytes: Int64
        let modified: Date
        var title: String { track?.title ?? url.deletingPathExtension().lastPathComponent }
    }

    @Published private(set) var songs: [Song] = []
    private var catalog: [Track] = []
    private var backfillingLyrics = false

    var totalBytes: Int64 { songs.reduce(0) { $0 + $1.bytes } }

    // 纯路径计算、不碰任何状态，标 nonisolated 供 LyricsStore 等非主线程上下文用。
    nonisolated static var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }
    private static var manifestURL: URL {
        folder.appendingPathComponent(".downloads-manifest.json")
    }

    private init() {}

    // MARK: - 清单（文件名 -> 歌曲 id）

    private static func loadManifest() -> [String: String] {
        guard let data = try? Data(contentsOf: manifestURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }

    private static func saveManifest(_ map: [String: String]) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    /// 下载完成时登记，之后离线播放和本地列表都靠它认歌。
    func record(track: Track, fileURL: URL) {
        var map = Self.loadManifest()
        map[fileURL.lastPathComponent] = track.id
        Self.saveManifest(map)
        refresh()
    }

    /// 某个文件名现在属于哪首歌（下载同名歌时判断要不要改名避开）。
    static func ownerID(ofFileName name: String) -> String? {
        loadManifest()[name]
    }

    // MARK: - 查找

    /// 这首歌在本地的文件（没有就 nil）。播放时先查这里，有就离线放、不走网络授权。
    static func localURL(for track: Track) -> URL? {
        let map = loadManifest()
        if let name = map.first(where: { $0.value == track.id })?.key {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        // 清单之前的旧文件：歌名（下载时清洗过的）+ 原文件扩展名
        let decodedFile = track.file.removingPercentEncoding ?? track.file
        let ext = (decodedFile as NSString).pathExtension
        let safeTitle = track.title.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
        for name in [ext.isEmpty ? safeTitle : safeTitle + "." + ext,
                     ext.isEmpty ? track.title : track.title + "." + ext] {
            // 清单里已登记给别的歌的文件不能认错
            if let owner = map[name], owner != track.id { continue }
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    func contains(_ track: Track) -> Bool {
        songs.contains { $0.track?.id == track.id }
    }

    // MARK: - 扫描 / 删除

    /// 传入曲库后扫描下载目录；不传就用上次的曲库重新扫（下载/删除后刷新）。
    func refresh(tracks: [Track]? = nil) {
        if let tracks, !tracks.isEmpty { catalog = tracks }
        let byID = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        let map = Self.loadManifest()
        let audioExts: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aiff", "alac", "ogg", "opus"]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.folder,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]))
            ?? []
        var found: [Song] = []
        for url in files {
            guard audioExts.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            var track = map[name].flatMap { byID[$0] }
            if track == nil {
                // 旧文件按歌名对应；同名多首时优先扩展名也对得上的
                let stem = url.deletingPathExtension().lastPathComponent
                let candidates = catalog.filter {
                    $0.title == stem
                        || $0.title.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
                            .joined(separator: "-") == stem
                }
                track = candidates.first {
                    (($0.file.removingPercentEncoding ?? $0.file) as NSString)
                        .pathExtension.lowercased() == url.pathExtension.lowercased()
                } ?? candidates.first
            }
            found.append(Song(track: track, url: url,
                              bytes: Int64(values.fileSize ?? 0),
                              modified: values.contentModificationDate ?? .distantPast))
        }
        // 最近下载的排前面
        songs = found.sorted { $0.modified > $1.modified }
        backfillMissingLyrics()
    }

    /// 旧版本下载的歌当时没带歌词：联网时自动补齐存本地，之后离线也有。
    /// 断网补不上就等下次刷新再试，不挡列表和播放。
    private func backfillMissingLyrics() {
        guard !backfillingLyrics else { return }
        let missing = songs.compactMap(\.track)
            .filter { LyricsStore.cachedText(for: $0) == nil }
        guard !missing.isEmpty else { return }
        backfillingLyrics = true
        Task { [weak self] in
            for track in missing { _ = await LyricsStore.fetchAndCache(track) }
            self?.backfillingLyrics = false
        }
    }

    func delete(_ song: Song) {
        try? FileManager.default.removeItem(at: song.url)
        if let track = song.track { LyricsStore.remove(for: track) }
        var map = Self.loadManifest()
        map[song.url.lastPathComponent] = nil
        Self.saveManifest(map)
        refresh()
    }
}
