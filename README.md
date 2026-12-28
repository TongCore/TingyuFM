# 听屿 FM iOS

音乐站的 iOS App：专辑列表、播放、歌词、队列、邮箱授权。结构参考轻刷（XcodeGen + 本地 Package + Actions 出未签名 IPA），独立仓库，不动轻刷。

构建：`sh scripts/build-ipa.sh`（需 Xcode + xcodegen），或推 main 后在 Actions 下载 TingyuFM 产物。未签名包需自签安装。

曲库目录打包在 `TingyuFM/Resources/catalog.json`（43 张专辑、642 首）；音频与歌词走音乐站接口，播放前邮箱授权。
