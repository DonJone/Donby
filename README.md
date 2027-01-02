<p align="center">
  <img src="docs/logo.png" width="84" alt="Donby" />
</p>

<h1 align="center">DONBY</h1>

<p align="center">
  macOS 原生 4K HDR 媒体播放器 — Emby / Jellyfin / IPTV / 本地影库
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="./README_EN.md">English</a>
  &nbsp;&middot;&nbsp;
  <a href="https://donjone.github.io/Donby/">官方网站</a>
  &nbsp;&middot;&nbsp;
  <a href="https://github.com/DonJone/Donby/releases">下载 DMG</a>
  &nbsp;&middot;&nbsp;
  <a href="https://t.me/donbyplayer">Telegram 频道</a>
  &nbsp;&middot;&nbsp;
  <a href="https://t.me/+IOVwvBk_ydsyMWRl">Telegram 群聊</a>
</p>

<p align="center">
  <a href="https://github.com/DonJone/Donby/actions/workflows/build-dmg.yml"><img src="https://github.com/DonJone/Donby/actions/workflows/build-dmg.yml/badge.svg" alt="Build macOS DMG" /></a>
  <a href="https://github.com/DonJone/Donby/releases"><img src="https://img.shields.io/github/v/release/DonJone/Donby?include_prereleases&style=flat-square&color=000000" alt="Release" /></a>
  <img src="https://img.shields.io/badge/macOS-13%2B%20(arm64%20%7C%20x86__64)-1c1c1e?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+ arm64 and x86_64" />
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0%20%7C%20Commercial-3a3a3f?style=flat-square" alt="License" /></a>
</p>

<p align="center">
  <img src="docs/screenshots/preview.webp" width="900" alt="Donby 媒体库首页" />
</p>

## 特性

| 维度 | 说明 |
| :--- | :--- |
| **媒体源** | Emby、Jellyfin、WebDAV、OpenSubsonic、IPTV、蓝光 ISO / BDMV、本地文件夹（含 `.strm`），支持离线缓存与进度同步 |
| **内核与流媒体** | 零依赖 Rust/C11 内核（`KernelRust` + `DonbyKernelC`）、HTTP/2 多路 Range 调度、APFS 稀疏缓存 |
| **解码与渲染** | FFmpeg + VideoToolbox 硬解（自动软解回退），Metal EDR 直出 4K HDR10 与杜比视界 |
| **字幕与音频** | `libass` + PGS 双语合成、本地 Silero VAD 时间轴自动对齐、AudioToolbox 多音轨切换 |
| **插件扩展** | 支持通过链接或本地文件安装独立运行的 JS/JSON 插件，按授权范围访问网络并加密隔离凭据 |
| **原生体验** | SwiftUI + AppKit 120Hz 滚动、浅色/深色/极简黑白主题、触控板手势、架构校验自动更新 |

<p align="center">
  <img src="docs/screenshots/dual-subtitles.webp" width="900" alt="Donby 双语字幕渲染预览" />
</p>

<p align="center">
  <img src="docs/screenshots/detail.webp" width="900" alt="Donby 影视详情页" />
</p>

## 安装

从 [GitHub Releases](https://github.com/DonJone/Donby/releases) 下载对应架构的 DMG（需 macOS 13.0+）：

- **Apple Silicon**：`Donby-<version>-macOS-arm64.dmg`
- **Intel Mac / x86_64 黑苹果**：`Donby-<version>-macOS-x86_64.dmg`

将 `Donby.app` 拖入 `/Applications`。首次打开若遇 Gatekeeper 未公证提示，在终端执行：

```bash
sudo xattr -rd com.apple.quarantine /Applications/Donby.app
```

## 插件扩展

Donby 主程序保持纯净，内置通用媒体协议支持；如需扩展更多能力，可在 **偏好设置 -> 插件** 中粘贴插件链接或从本地导入安装。

以官方示例插件 [donby-plugin-mtv](https://github.com/DonJone/donby-plugin-mtv) 为例，粘贴以下链接并点击 **安装** 即可体验：

```text
https://raw.githubusercontent.com/DonJone/donby-plugin-mtv/main/manifest.json
```

## 源码构建

需要 macOS 13.0+、Xcode Command Line Tools、Rust（`cargo`）与 Homebrew：

```bash
xcode-select --install
brew install ffmpeg libass
git clone https://github.com/DonJone/Donby.git
cd Donby && ./build_app.sh
```

开发调试与单元测试：

```bash
./scripts/dev.sh build
./scripts/dev.sh test
```

## 社区交流

- **Telegram 频道**：[t.me/donbyplayer](https://t.me/donbyplayer)（版本发布与更新通知）
- **Telegram 群聊**：[加入交流群](https://t.me/+IOVwvBk_ydsyMWRl)（问题反馈与使用讨论）

## 致谢

- [FFmpeg](https://ffmpeg.org/)、[libass](https://github.com/libass/libass)、[libbluray](https://code.videolan.org/videolan/libbluray)、[dav1d](https://code.videolan.org/videolan/dav1d)、[Silero VAD](https://github.com/snakers4/silero-vad)

## 免责声明

Donby 是一款纯本地与通用协议媒体播放工具，不提供、不存储、不推荐任何影视内容或第三方内容源。用户须自行确保所播放的本地文件或接入的自有服务器内容符合所在地法律法规与版权要求。

## Trakt 声明

Donby uses Trakt, but is not endorsed or certified by Trakt.（Donby 使用 Trakt，但未获得 Trakt 的认可或认证。）

## 隐私政策

详见 [PRIVACY.md](./PRIVACY.md)。

## License & Commercial Licensing

Copyright (c) 2026 [DonJone](https://github.com/DonJone).

- **开源协议**：[GNU AGPL-3.0](./LICENSE)
- **商业授权**：如需闭源集成、OEM 预装、企业授权或 App Store 分发，请联系 [donnnyjuan@gmail.com](mailto:donnnyjuan@gmail.com) 获取商业授权。
- **贡献协议**：提交 PR 前请先阅读并同意 [CLA.md](./CLA.md)。
- **第三方许可**：详见 [THIRD_PARTY_LICENSES.txt](./THIRD_PARTY_LICENSES.txt) 与 [donby-deps](https://github.com/DonJone/donby-deps)。
