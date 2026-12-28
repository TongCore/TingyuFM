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

    /// 按各大音乐 App 通用档位（网易云/QQ音乐/酷狗一类）归档，档位由实测码率决定：
    /// 极高（HQ）≥256K、较高 ≥160K、标准 ≥96K、流畅 <96K。
    /// 无损（SQ/Hi-Res）只给 FLAC/ALAC/WAV 等无损格式——曲库里没有，就不标，绝不拿 320K 冒充无损。
    public var qualityTier: String? {
        guard let bitrateKbps else { return nil }
        if let codec, ["FLAC", "ALAC", "WAV", "APE"].contains(codec.uppercased()) { return "无损" }
        switch bitrateKbps {
        case 256...: return "极高"
        case 160...: return "较高"
        case 96...: return "标准"
        default: return "流畅"
        }
    }
    /// 曲目行徽标，如「极高 320K」「较高 192K」「标准 128K」「流畅 64K」；没实测数据就不标。
    public var qualityLabel: String? {
        guard let tier = qualityTier, let bitrateKbps else { return nil }
        return vbr == true ? "\(tier) VBR ~\(bitrateKbps)K" : "\(tier) \(bitrateKbps)K"
    }
    /// 播放页明细，如「MP3 · 44.1kHz · 立体声」。
    public var qualityDetail: String? {
        guard let sampleRate, let channels else { return nil }
        let khz = sampleRate % 1000 == 0 ? "\(sampleRate / 1000)kHz"
            : String(format: "%.1fkHz", Double(sampleRate) / 1000)
        let base = "\(khz) · \(channels == 1 ? "单声道" : "立体声")"
        return codec.map { "\($0) · \(base)" } ?? base
    }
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
    /// 专辑音质概览（按曲目实测档位）：全同档标那一档，混排标档位范围，如「音质 标准–极高」。
    public var qualitySummary: String? {
        let order = ["流畅", "标准", "较高", "极高", "无损"]
        let tiers = tracks.compactMap(\.qualityTier)
        guard let lo = tiers.min(by: { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! }),
              let hi = tiers.max(by: { order.firstIndex(of: $0)! < order.firstIndex(of: $1)! })
        else { return nil }
        return lo == hi ? "音质 \(lo)" : "音质 \(lo)–\(hi)"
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
