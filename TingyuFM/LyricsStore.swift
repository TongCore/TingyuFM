import CryptoKit
import Foundation
import TingyuCore

/// 离线歌词：之前歌词只在播放时联网拉、从不存本地，下载的歌断网就没歌词。
/// 现在歌词原文存 Documents/Downloads/.lyrics（跟本地歌曲放一起，
/// 清理缓存不清它），下载歌曲时一并拉下来存好，播放时先读本地。
enum LyricsStore {
    private static var folder: URL {
        LocalLibrary.folder.appendingPathComponent(".lyrics", isDirectory: true)
    }

    private static func fileURL(for track: Track) -> URL {
        // 歌曲 id 含目录与文件名、可能很长，取 SHA256 作文件名，不会串歌。
        let digest = SHA256.hash(data: Data(track.id.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".lrc")
    }

    /// 本地已存的歌词原文（没有就 nil），离线播放直接用这个。
    static func cachedText(for track: Track) -> String? {
        guard let text = try? String(contentsOf: fileURL(for: track), encoding: .utf8),
              !LRC.parse(text).isEmpty else { return nil }
        return text
    }

    static func hasCached(for track: Track) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: track).path)
    }

    private static func save(_ text: String, for track: Track) {
        // 拉到空的/解析不出行的不存，免得把「暂无歌词」钉死、以后不再重试。
        guard !LRC.parse(text).isEmpty else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? text.write(to: fileURL(for: track), atomically: true, encoding: .utf8)
    }

    /// 联网拉歌词并存本地，返回原文；失败返回 nil（不抛错，歌照常放/照常下）。
    @discardableResult
    static func fetchAndCache(_ track: Track) async -> String? {
        var components = URLComponents(string: "https://xn--1lqq7iexp1vp.com/api/lyrics.php")!
        components.queryItems = [URLQueryItem(name: "a", value: track.directory),
                                 URLQueryItem(name: "n", value: String(track.trackNumber))]
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              !LRC.parse(text).isEmpty else { return nil }
        save(text, for: track)
        return text
    }

    /// 有本地就用本地，没有就联网拉一份存好（下载歌曲时调用）。
    @discardableResult
    static func ensure(_ track: Track) async -> String? {
        if let cached = cachedText(for: track) { return cached }
        return await fetchAndCache(track)
    }

    /// 删本地歌曲时连歌词一起删。
    static func remove(for track: Track) {
        try? FileManager.default.removeItem(at: fileURL(for: track))
    }
}
