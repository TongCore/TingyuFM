import Foundation

public struct Track: Codable, Identifiable, Hashable {
    public var id: String { directory + "/" + file }
    public let album: String
    public let directory: String
    public let file: String
    public let title: String
    public let cover: String
    public let trackNumber: Int
    /// 服务器原文件实测音质（2026-12-29 逐首解析文件头/帧得来，不是估的）：
    /// format/codec 如 MP3、M4A/AAC；bitrateKbps 为实际平均码率，vbr 时为平均值。
    public let format: String?
    public let codec: String?
    public let bitrateKbps: Int?
    public let sampleRate: Int?
    public let channels: Int?
    public let vbr: Bool?

    /// 曲目行徽标写「高音质」之类的档位词，档位由服务器原文件实测码率决定，后面带真实码率不假标：
    /// 无损格式（FLAC/ALAC/WAV/AIFF）标「无损音质」；≥256K「高音质」、≥160K「较高音质」、
    /// ≥96K「普通音质」、<96K「低音质」。如「高音质 320K」「较高音质 192K」「普通音质 VBR ~138K」
    /// 「低音质 64K」。没实测数据就不标。曲库里没有无损文件，所以不会出现「无损音质」。
    public var qualityBadgeLabel: String? {
        guard let bitrateKbps else { return nil }
        let name = (codec ?? format)?.uppercased()
        let tier: String
        if let name, ["FLAC", "ALAC", "WAV", "AIFF"].contains(name) {
            tier = "无损音质"
        } else if bitrateKbps >= 256 {
            tier = "高音质"
        } else if bitrateKbps >= 160 {
            tier = "较高音质"
        } else if bitrateKbps >= 96 {
            tier = "普通音质"
        } else {
            tier = "低音质"
        }
        let rate = vbr == true ? "VBR ~\(bitrateKbps)K" : "\(bitrateKbps)K"
        return "\(tier) \(rate)"
    }
    /// 播放页音质只写服务器原文件的真实格式与实测码率，如「MP3 320K」「MP3 VBR ~138K」「AAC 64K」；
    /// 没实测数据就不标。
    public var qualityLabel: String? {
        guard let bitrateKbps else { return nil }
        let name = codec ?? format
        let rate = vbr == true ? "VBR ~\(bitrateKbps)K" : "\(bitrateKbps)K"
        return name.map { "\($0) \(rate)" } ?? rate
    }
    /// 播放页明细，如「44.1kHz · 立体声」（格式与码率已在 qualityLabel 里，不重复）。
    public var qualityDetail: String? {
        guard let sampleRate, let channels else { return nil }
        let khz = sampleRate % 1000 == 0 ? "\(sampleRate / 1000)kHz"
            : String(format: "%.1fkHz", Double(sampleRate) / 1000)
        return "\(khz) · \(channels == 1 ? "单声道" : "立体声")"
    }
    /// 目录里存的是相对路径（/hearttrace/music/…/封面.jpg?v=…），拼成绝对地址再拉。
    /// 之前用 relativeTo 拼，AsyncImage 拿到的一直加载不出来，封面全是灰的。
    public var coverURL: URL? {
        if cover.hasPrefix("https://") { return URL(string: cover.replacingOccurrences(of: " ", with: "%20")) }
        return URL(string: "https://xn--1lqq7iexp1vp.com" + cover.replacingOccurrences(of: " ", with: "%20"))
    }
}

public struct Album: Identifiable, Hashable {
    public var id: String { directory }
    public let directory: String
    public let name: String
    public let tracks: [Track]
    public var coverURL: URL? { tracks.first?.coverURL }
    /// 专辑音质概览只写真实格式与实测码率范围，如「MP3 320K」「MP3/AAC 64–320K」。
    public var qualitySummary: String? {
        let rates = tracks.compactMap(\.bitrateKbps)
        guard let lo = rates.min(), let hi = rates.max() else { return nil }
        var names: [String] = []
        for track in tracks {
            if let name = track.codec ?? track.format, !names.contains(name) { names.append(name) }
        }
        let rate = lo == hi ? "\(hi)K" : "\(lo)–\(hi)K"
        return names.isEmpty ? rate : "\(names.joined(separator: "/")) \(rate)"
    }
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
