# 听屿 FM

<p align="center"><img src="docs/icon.svg" width="128" alt="听屿 FM 图标"></p>

听屿 FM 音乐站的 iOS App。图标是简约红色一套：珊瑚红到深红的渐变底上，一枚白粉色音符，符尾展开成一片叶子。

独立仓库，工程结构参考轻刷（XcodeGen + 本地 Swift Package + GitHub Actions 出未签名 IPA），不改动轻刷仓库。界面照参考截图版式自己写：浅色专辑三列、暖色黑胶播放页、居中歌词、我的歌单收藏。

## 功能

- **专辑**：43 张专辑、642 首歌，浅色三列网格（封面 + 专辑名 + 李志），搜索专辑或歌曲
- **专辑详情**：封面、全部播放 / 随机播放，曲目行带红心收藏
- **播放页**：底色跟封面平均色走，顶部「推荐 / 歌曲 / 歌词」——推荐页黑胶唱片（播放时转，点唱片暂停）、歌曲页队列、歌词页同步歌词居中高亮滚动；底部歌名、收藏、进度拖动、循环 / 上一首 / 暂停 / 下一首 / 队列
- **音质档位（按各大音乐 App 通用分档）**：照网易云 / QQ音乐 / 酷狗一类的档位名标——**极高**（HQ，≥256K）、**较高**（≥160K）、**标准**（≥96K）、**流畅**（<96K），徽标如「极高 320K」「较高 192K」「标准 128K」「流畅 64K」；**无损**（SQ/Hi-Res）只给 FLAC/ALAC 等无损格式，曲库里没有就不标，不拿 320K 冒充无损。档位由每首实测码率决定：2026-12-29 在服务器上逐首解析原文件（MP3 逐帧统计、M4A/AAC 按采样数据算平均码率）。曲库实际分布：极高 382 首（MP3 320K 381 + 256K 1）、较高 188 首（MP3 192K）、标准 53 首（MP3 128K 37 + VBR ~136–139K 8 + AAC 96K 7 + MP3 96K 1）、流畅 19 首（AAC 64K 15 + ~65K 4）。播放页明细另标编码、采样率（44.1kHz 612 首、48kHz 29 首、32kHz 1 首）与声道（立体声 625 首、单声道 17 首）；专辑页标档位范围，如「音质 标准–极高」
- **歌单收藏**：播放页、专辑、队列里点红心收藏，「我的歌单」页全部播放或点任意一首，收藏存本地
- **底部胶囊**：圆形封面 + 歌名 / 专辑 - 李志，颜色跟封面走，点开播放页、点队列键直达队列
- **后台与锁屏**：后台音频，锁屏 / 灵动岛 / 控制中心显示封面、歌名、歌手与进度，可播放暂停、切歌、拖进度
- **邮箱授权**：与音乐站同一套名单制——名单内邮箱验证后走自有服务器直连，其余走免费通道；发码、验证、退出，会话本地保存，播放前取授权音频链接

曲库目录打包在 `TingyuFM/Resources/catalog.json`；音频与歌词走音乐站接口，不打包进 App。

## 图标

图标由 `scripts/generate-icon.py` 用纯 Python 标准库绘制（不需要 PIL），构建时自动生成 40–1024 全部尺寸到 `TingyuFM/Assets.xcassets/AppIcon.appiconset/`，生成的 PNG 不进仓库。想改图标就改这个脚本，本地预览：

```sh
python3 scripts/generate-icon.py
```

## 构建

需要 Xcode + [XcodeGen](https://github.com/yonaskolb/XcodeGen)：

```sh
sh scripts/build-ipa.sh   # 生成图标 → xcodegen → 未签名构建 → build/TingyuFM.ipa
```

也可以推 `main` 后在 GitHub Actions 下载 `TingyuFM` 产物；打 `v*` 标签会附 IPA 发 Release。

未签名包需自签安装（免费 Apple ID 7 天、付费开发者账号 1 年，或用自己的签名工具）。

## 结构

```
TingyuFM/            App 本体（SwiftUI）
  TingyuApp.swift    专辑列表 / 详情 / 播放页 / 登录页
  Player.swift       AVPlayer 播放、歌词、队列、锁屏信息
  Access.swift       邮箱授权（名单直连 / 免费通道）
  Resources/         曲库目录 catalog.json
  Assets.xcassets/   AppIcon（构建时生成）
Packages/TingyuCore/ 数据模型（Album / Track）
scripts/
  build-ipa.sh       一键出未签名 IPA
  generate-icon.py   图标绘制
project.yml          XcodeGen 工程定义（Bundle ID com.luotong.tingyufm，iOS 17+）
```
