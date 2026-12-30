// SPDX-License-Identifier: LGPL-3.0-only
// Adapted for TingyuFM from missuo/kumone, Sources/Kumone/NativeUI/BrowseCards.swift
// See NOTICE for revision and changes.
import Foundation

struct FeatureCardModel: Hashable {
    enum Kind: Hashable { case daily, fm, heartbeat }

    var kind: Kind
    var coverURL: URL?

    var title: String {
        switch kind {
        case .daily: return String(localized: "每日推荐")
        case .fm: return String(localized: "私人漫游")
        case .heartbeat: return String(localized: "心动模式")
        }
    }

    var subtitle: String {
        switch kind {
        case .daily: return String(localized: "今天的精选曲目")
        case .fm: return String(localized: "随机播放全部歌曲")
        case .heartbeat: return String(localized: "随机播放收藏歌曲")
        }
    }

    var symbol: String {
        switch kind {
        case .daily: return "calendar"
        case .fm: return "wave.3.right.circle.fill"
        case .heartbeat: return "heart.circle.fill"
        }
    }

    /// Top-leading → bottom-trailing sRGB stops when there is no cover.
    var gradient: [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        switch kind {
        case .daily: return [(0.75, 0.16, 0.22), (0.95, 0.35, 0.28)]
        case .fm: return [(0.16, 0.20, 0.42), (0.36, 0.24, 0.62)]
        case .heartbeat: return [(0.85, 0.19, 0.41), (0.98, 0.42, 0.34)]
        }
    }

    /// 每日推荐 draws today's date inside its calendar glyph.
    var showsDate: Bool { kind == .daily }

    static let size = CGSize(width: 230, height: 132)
}
