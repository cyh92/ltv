# 妞妞影视 iOS（私有）

妞妞影视 2 正式版（公开仓库 zknjjjx/NiuniuTV 的 v2 分支）的 iOS 版：界面直接用安卓版的网页（构建时从 v2 分支拷贝），原生层用 Swift 重写（跨域请求、测速、去广告、AVPlayer 播放器、自动换源、画中画）。

推送 main 后 GitHub Actions 在 macOS 上编译不签名的 IPA，只放在本仓库的构建产物里（不公开发布）。用全能签、Sideloadly、AltStore 等侧载工具重新签名安装。
