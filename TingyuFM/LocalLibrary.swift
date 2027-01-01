import Foundation
import TingyuCore

/// 本地歌曲：在 App 内下载的歌存在 Documents/Downloads，这里负责扫描、对应曲库、删除。
/// 新下载的文件名带专辑、序号和歌曲 id 的短哈希，同名同专辑也不会互相覆盖；
/// 下载时把「文件名 -> 歌曲 id」记进清单文件，离线播放和本地列表靠它认歌；
/// 清单出现之前下的旧文件按歌名+扩展名对应回曲库，已下载识别不丢。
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

    // MARK: - 下载文件名（唯一标识）

    private nonisolated static func safeComponent(_ value: String, fallback: String) -> String {
        let cleaned = value.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let limited = String((cleaned.isEmpty ? fallback : cleaned).prefix(48))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return limited.isEmpty ? fallback : limited
    }

    /// 歌曲 id（目录/文件名，曲库内唯一）的 FNV-1a 短哈希，8 位十六进制。
    private nonisolated static func shortHash(of id: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%08x", UInt32(truncatingIfNeeded: hash ^ (hash >> 32)))
    }

    /// 新下载的落点文件名：歌名 - 专辑 - 序号-id哈希.扩展名。
    /// 同名同专辑、甚至序号也相同的两首歌靠 id 哈希分开，互不覆盖；
    /// 同一首歌重下永远落同一个名字，覆盖自己的旧文件。
    nonisolated static func downloadFileName(for track: Track, ext: String) -> String {
        let title = safeComponent(track.title, fallback: "track-\(track.trackNumber)")
        let album = safeComponent(track.album, fallback: "album")
        let number = String(format: "%02d", track.trackNumber)
        let stem = "\(title) - \(album) - \(number)-\(shortHash(of: track.id))"
        return ext.isEmpty ? stem : stem + "." + ext
    }

    private nonisolated static func fileExtension(of track: Track) -> String {
        let decodedFile = track.file.removingPercentEncoding ?? track.file
        return (decodedFile as NSString).pathExtension
    }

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
    /// 同一首歌以前登记的旧文件名一并去掉，清单里一首歌只留一个文件。
    func record(track: Track, fileURL: URL) {
        var map = Self.loadManifest()
        for (name, owner) in map where owner == track.id && name != fileURL.lastPathComponent {
            map[name] = nil
        }
        map[fileURL.lastPathComponent] = track.id
        Self.saveManifest(map)
        refresh()
    }

    /// 某个文件名现在属于哪首歌（下载同名歌时判断要不要改名避开）。
    static func ownerID(ofFileName name: String) -> String? {
        loadManifest()[name]
    }

    // MARK: - 查找

    /// 能确定属于这首歌的本地文件：清单登记的，或唯一文件名正好对上的。
    /// 重下载替换旧文件时只删这种，旧版同名文件归属不明的不动，免得误删别人的。
    static func ownedLocalURL(for track: Track) -> URL? {
        let map = loadManifest()
        if let name = map.first(where: { $0.value == track.id })?.key {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let name = downloadFileName(for: track, ext: fileExtension(of: track))
        if let owner = map[name], owner != track.id { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 这首歌在本地的文件（没有就 nil）。播放时先查这里，有就离线放、不走网络授权。
    static func localURL(for track: Track) -> URL? {
        if let owned = ownedLocalURL(for: track) { return owned }
        // 清单之前的旧文件：歌名（下载时清洗过的）+ 原文件扩展名
        let map = loadManifest()
        let ext = fileExtension(of: track)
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
        let byID = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // 唯一文件名 -> 歌：清单丢了也能按文件名认回，不靠歌名猜。
        let byFileName = Dictionary(
            catalog.map { (Self.downloadFileName(for: $0, ext: Self.fileExtension(of: $0)), $0) },
            uniquingKeysWith: { first, _ in first })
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
            var track = map[name].flatMap { byID[$0] } ?? byFileName[name]
            if track == nil {
                // 旧文件按歌名对应；同名多首时优先扩展名也对得上的
                let stem = url.deletingPathExtension().lastPathComponent
                let candidates = catalog.filter {
                    $0.title == stem
                        || $0.title.components(separatedBy: CharacterSet(charactersIn: "/:\\"))
                            .joined(separator: "-") == stem
                }
                track = candidates.first {
                    Self.fileExtension(of: $0).lowercased() == url.pathExtension.lowercased()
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
