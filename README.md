# 听屿 FM

<p align="center"><img src="docs/icon.svg" width="128" alt="听屿 FM 图标"></p>

听屿 FM 音乐站的 iOS App。图标是简约红色一套：珊瑚红到深红的渐变底上，一枚白粉色音符，符尾展开成一片叶子。

独立仓库，结构和界面都参考轻刷（XcodeGen + 本地 Swift Package + GitHub Actions 出未签名 IPA；墨蓝底、双列卡片墙、顶部频道字、底部玻璃胶囊播放条），不改动轻刷仓库。

## 功能

- **刷歌**：全屏上下滑，一屏一张专辑，虚化封面背景 + 大封面 + 右侧竖条（播放 / 歌词 / 曲目 / 下一首）；在播时滑到哪张自动播哪张
- **专辑墙**：43 张专辑、642 首歌，双列卡片墙浏览，搜索专辑或歌曲
- **专辑详情**：曲目列表，播放全部或点任意一首
- **播放**：流式播放，底部播放条，上一首 / 下一首，进度拖动，播完自动下一首
- **播放页**：三页左右滑——大封面页（点封面播放/暂停）、歌词页（整页歌词，当前行放大高亮自动滚动）、队列页点选切歌
- **后台与锁屏**：后台音频，锁屏 / 控制中心显示歌曲信息并可控制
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
