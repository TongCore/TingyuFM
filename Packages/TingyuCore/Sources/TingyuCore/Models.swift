import Foundation

public struct Track: Codable, Identifiable, Hashable {
    public var id: String { directory + "/" + file }
    public let album: String
    public let directory: String
    public let file: String
    public let title: String
    public let cover: String
    public let trackNumber: Int
    /// 目录里存的是相对路径（/hearttrace/music/…/封面.jpg?v=…），拼成绝对地址再拉。
    /// 之前用 relativeTo 拼，AsyncImage 拿到的一直加载不出来，封面全是灰的。
    public var coverURL: URL? {
        if cover.hasPrefix("http") { return URL(string: cover.replacingOccurrences(of: " ", with: "%20")) }
        return URL(string: "https://xn--1lqq7iexp1vp.com" + cover.replacingOccurrences(of: " ", with: "%20"))
    }
}

public struct Album: Identifiable, Hashable {
    public var id: String { directory }
    public let directory: String
    public let name: String
    public let tracks: [Track]
    public var coverURL: URL? { tracks.first?.coverURL }
}

public enum Catalog {
    public static func albums(from tracks: [Track]) -> [Album] {
        var order: [String] = []
        var grouped: [String: [Track]] = [:]
        for track in tracks {
            if grouped[track.directory] == nil { order.append(track.directory) }
            grouped[track.directory, default: []].append(track)
        }
        return order.map { Album(directory: $0, name: grouped[$0]?.first?.album ?? $0, tracks: grouped[$0] ?? []) }
    }
}

public struct LyricLine: Identifiable, Equatable {
    public var id: Double { time }
    public let time: Double
    public let text: String
    public init(time: Double, text: String) { self.time = time; self.text = text }
}

public enum LRC {
    public static func parse(_ raw: String) -> [LyricLine] {
        var result: [LyricLine] = []
        for line in raw.split(separator: "\n") {
            var rest = Substring(line)
            var times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                let parts = tag.split(separator: ":")
                if parts.count == 2, let minute = Double(parts[0]), let second = Double(parts[1]) {
                    times.append(minute * 60 + second)
                }
                rest = rest[rest.index(after: close)...]
            }
            let text = rest.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { result += times.map { LyricLine(time: $0, text: text) } }
        }
        return result.sorted { $0.time < $1.time }
    }
}
