# 荔枝音乐

<p align="center"><img src="docs/icon.svg" width="128" alt="荔枝音乐图标"></p>

荔枝音乐 iOS App（原听屿 FM 音乐站）。图标是简约红色一套：珊瑚红到深红的渐变底上，一枚白粉色音符，符尾展开成一片叶子。

独立仓库，工程结构参考轻刷（XcodeGen + 本地 Swift Package + GitHub Actions 出未签名 IPA），不改动轻刷仓库。界面照参考截图版式自己写：浅色专辑三列、暖色黑胶播放页、居中歌词、我的歌单收藏。

## 功能

- **专辑**：43 张专辑、642 首歌，浅色三列网格（封面 + 专辑名 + 李志），搜索专辑或歌曲
- **专辑详情**：封面、全部播放 / 随机播放，曲目行带红心收藏
- **播放页**：底色跟封面平均色走，顶部「推荐 / 歌曲 / 歌词」——推荐页黑胶唱片（播放时转，点唱片暂停）、歌曲页队列、歌词页同步歌词居中高亮滚动，点任意一句歌词跳到那句的时间播放（暂停时点了也直接播）；底部歌名、收藏、进度拖动、循环 / 上一首 / 暂停 / 下一首 / 队列
- **音质（服务器真实标注）**：曲目行徽标写「高音质」之类的档位词，档位由原文件实测码率决定、后面带真实码率，如「高音质 320K」「较高音质 192K」「普通音质 128K」「低音质 64K」（≥256K 高音质 382 首、≥160K 较高音质 188 首、≥96K 普通音质 53 首、<96K 低音质 19 首；无损格式才标「无损音质」，曲库里没有就不标）。2026-12-29 在服务器上逐首解析原文件（MP3 逐帧统计、M4A/AAC 按采样数据算平均码率）：MP3 320K 381 首、192K 188 首、128K 37 首、VBR ~136–139K 8 首、256K 1 首、96K 1 首；AAC 96K 7 首、64K 15 首、~65K 4 首。播放页明细写真实格式与码率，如「MP3 320K」，另标采样率（44.1kHz 612 首、48kHz 29 首、32kHz 1 首）与声道（立体声 625 首、单声道 17 首）；专辑页标真实范围，如「MP3/AAC 64–320K」
- **歌单收藏**：播放页、专辑、队列里点红心收藏，「我的歌单」页全部播放或点任意一首，收藏存本地
- **底部胶囊**：圆形封面 + 歌名 / 专辑 - 李志，颜色跟封面走，点开播放页、点队列键直达队列
- **后台与锁屏**：后台音频，锁屏 / 灵动岛 / 控制中心显示封面、歌名、歌手与进度，可播放暂停、切歌、拖进度，点灵动岛回荔枝音乐（每次播放前重新激活音频会话并先写播放信息，免得岛认成别的 App）
- **歌曲下载（付费）**：专辑、歌单、队列曲目行和播放页有下载入口；App 填邮箱走虎皮椒支付（微信/支付宝），虎皮椒回调服务器验签通过后自动按邮箱开通，App 轮询拿到下载令牌即可下载服务器原文件到 App 内，再分享保存到「文件」。虎皮椒 appid/appsecret、价格、期限由站长登录下载后台录入（密钥只存服务器、永不回显、永不进聊天/仓库），未录入时支付入口关闭；赞赏页 https://xn--1lqq7iexp1vp.com/donate/ + 开通码保留兜底，站长也可在后台手动按邮箱+期限开通、停用/恢复/重发开通码，停用后已开通设备立即失效
- **下载开通后台**：https://music.xn--1lqq7iexp1vp.com/download-admin （密码与音乐站后台同一个）；服务端代码在 `server/lizhi-download/`，独立端口 3022 只绑本机、nginx 只加 `/download-admin` 与 `/download-api/` 两条反代，不影响其他站点
- **本地歌曲（离线播放）**：在 App 内下载的歌存 `Documents/Downloads`，个人中心「本地歌曲」里集中列出（封面、音质徽标、文件大小、总占用），全部播放或点任意一首离线播放，不走网络也不用登录授权，播放页标「本地」；下载时歌词一并拉下来存本地（`Documents/Downloads/.lyrics`），离线播放也有同步歌词，旧版本下载没带歌词的歌联网打开本地歌曲时自动补齐，清理缓存不清歌词，删本地歌曲时连歌词一起删；左滑可删本地文件（收藏不受影响）。已下载的歌在曲目行显示红色对勾，之后在任何列表点它都优先放本地文件；下载时登记文件名与歌曲对应关系，同名歌不串，旧版本下载的文件按歌名自动对应
- **个人中心**：右上角「我」打开，显示邮箱、登录状态、播放通道、收藏/专辑/歌曲数、本地歌曲数与占用；歌曲下载显示已开通/未开通，已开通带到期时间和剩余天数（永久显示永久有效）；未登录时在个人中心里邮箱授权
- **清理缓存**：个人中心显示缓存占用，点「清理缓存」确认后清掉封面等磁盘与内存缓存并报腾出多少；收藏、登录和本地歌曲不删，封面下次打开重新加载
- **邮箱授权**：与音乐站同一套名单制——名单内邮箱验证后走自有服务器直连，其余走免费通道；发码、验证、退出，会话本地保存，播放前取授权音频链接
- **开源许可（Open Source Licenses）**：个人中心「Open Source Licenses」英文页，仓库根目录 `LICENSE` 为 MIT 全文；App 无第三方开源库，只用 Apple 系统框架（SwiftUI、AVFoundation、MediaPlayer、CryptoKit、ImageIO、UIKit、Foundation），本地包 TingyuCore 是本项目代码、同 MIT

曲库目录打包在 `TingyuFM/Resources/catalog.json`；音频与歌词走音乐站接口，不打包进 App；播放时拉到的歌词会存本地，下载的歌离线也有歌词。

1.4.9 (23)：英文「Open Source Licenses」页改成顶部 App 名、Copyright、仓库链接、许可说明段落再接 MIT 全文的格式，内容为荔枝自己的归属。
1.4.8 (22)：个人中心加英文「Open Source Licenses」页，仓库加 MIT `LICENSE`；无第三方开源库、只用 Apple 系统框架，页内写明。
1.4.7 (21)：歌词页点任意一句跳到那句的时间播放，暂停时点了也直接播；seek 落地前挡住旧进度读数，歌词高亮和自动滚动不和点击打架。
1.4.6 (20)：修灵动岛点开跳到别的 App——改用 MPNowPlayingSession 认领 Now Playing 归属（becomeActiveIfPossible，开始/恢复/真正出声时都认领），曲目信息写到 AVPlayerItem 上自动发布，远程命令改走会话的 command center。
1.4.5 (19)：修复 1.4.4 构建失败——`LocalLibrary.folder` 是纯路径计算，标 `nonisolated` 后 `LyricsStore` 在非主线程上下文也能引用。

## 图标

图标由 `scripts/generate-icon.py` 用纯 Python 内置库绘制（不需要 PIL），构建时自动生成 40–1024 全部尺寸到 `TingyuFM/Assets.xcassets/AppIcon.appiconset/`，生成的 PNG 不进仓库。想改图标就改这个脚本，本地预览：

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
  LocalLibrary.swift 本地歌曲扫描、离线播放对应、删除
  LyricsStore.swift  离线歌词存取（下载时一并存、播放先读本地）
  Access.swift       邮箱授权（名单直连 / 免费通道）
  Resources/         曲库目录 catalog.json
  Assets.xcassets/   AppIcon（构建时生成）
Packages/TingyuCore/ 数据模型（Album / Track）
scripts/
  build-ipa.sh       一键出未签名 IPA
  generate-icon.py   图标绘制
project.yml          XcodeGen 工程定义（Bundle ID com.luotong.tingyufm，iOS 17+）
```
