<p align="center">
  <img src="docs/logo.png" width="84" alt="Donby" />
</p>

<h1 align="center">DONBY</h1>

<p align="center">
  Native macOS 4K HDR Media Player — Emby / Jellyfin / IPTV / Local Libraries
</p>

<p align="center">
  <a href="./README.md">简体中文</a> | <strong>English</strong>
  &nbsp;&middot;&nbsp;
  <a href="https://donjone.github.io/Donby/en/">Website</a>
  &nbsp;&middot;&nbsp;
  <a href="https://github.com/DonJone/Donby/releases">Download DMG</a>
  &nbsp;&middot;&nbsp;
  <a href="https://t.me/donbyplayer">Telegram Channel</a>
  &nbsp;&middot;&nbsp;
  <a href="https://t.me/+IOVwvBk_ydsyMWRl">Telegram Group</a>
</p>

<p align="center">
  <a href="https://github.com/DonJone/Donby/actions/workflows/build-dmg.yml"><img src="https://github.com/DonJone/Donby/actions/workflows/build-dmg.yml/badge.svg" alt="Build macOS DMG" /></a>
  <a href="https://github.com/DonJone/Donby/releases"><img src="https://img.shields.io/github/v/release/DonJone/Donby?include_prereleases&style=flat-square&color=000000" alt="Release" /></a>
  <img src="https://img.shields.io/badge/macOS-13%2B%20(arm64%20%7C%20x86__64)-1c1c1e?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+ arm64 and x86_64" />
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0%20%7C%20Commercial-3a3a3f?style=flat-square" alt="License" /></a>
</p>

<p align="center">
  <img src="docs/screenshots/preview.webp" width="900" alt="Donby Library Home" />
</p>

## Features

| Layer | Capabilities |
| :--- | :--- |
| **Sources** | Emby, Jellyfin, WebDAV, OpenSubsonic, IPTV, Blu-ray ISO / BDMV, and local folders (including `.strm`) with offline cache and sync |
| **Kernel & Stream** | Zero-dependency Rust/C11 kernel (`KernelRust` + `DonbyKernelC`), HTTP/2 multi-lane Range, APFS sparse cache |
| **Decode & Render** | FFmpeg + VideoToolbox hardware decode (auto SW fallback), Metal EDR 4K HDR10 and Dolby Vision |
| **Subtitles & Audio** | `libass` + PGS bilingual compositing, on-device Silero VAD sync, AudioToolbox track switching |
| **Plugins** | Install sandboxed JS/JSON plugins by URL or local folder, with host allowlists and isolated encrypted credentials |
| **Native UI** | SwiftUI + AppKit 120Hz scrolling, Light/Dark/Monochrome themes, trackpad gestures, arch-checked updater |

<p align="center">
  <img src="docs/screenshots/dual-subtitles.webp" width="900" alt="Donby Dual Subtitles" />
</p>

<p align="center">
  <img src="docs/screenshots/detail.webp" width="900" alt="Donby Media Detail" />
</p>

## Install

Download the DMG for your Mac architecture from [GitHub Releases](https://github.com/DonJone/Donby/releases) (macOS 13.0+):

- **Apple Silicon**: `Donby-<version>-macOS-arm64.dmg`
- **Intel Mac / x86_64 Hackintosh**: `Donby-<version>-macOS-x86_64.dmg`

Drag `Donby.app` into `/Applications`. If Gatekeeper blocks first launch, run:

```bash
sudo xattr -rd com.apple.quarantine /Applications/Donby.app
```

## Plugins

Donby ships as a general-purpose player without bundled third-party plugins. To extend Donby, open **Settings -> Plugins**, paste a plugin manifest URL, or import a local plugin folder.

For example, install the official example plugin [donby-plugin-mtv](https://github.com/DonJone/donby-plugin-mtv) with this URL:

```text
https://raw.githubusercontent.com/DonJone/donby-plugin-mtv/main/manifest.json
```

## Build from Source

Requires macOS 13.0+, Xcode Command Line Tools, Rust (`cargo`), and Homebrew:

```bash
xcode-select --install
brew install ffmpeg libass
git clone https://github.com/DonJone/Donby.git
cd Donby && ./build_app.sh
```

Incremental build and unit tests:

```bash
./scripts/dev.sh build
./scripts/dev.sh test
```

## Community

- **Telegram Channel**: [t.me/donbyplayer](https://t.me/donbyplayer) (release announcements and updates)
- **Telegram Group**: [Join Group](https://t.me/+IOVwvBk_ydsyMWRl) (support, feedback, and discussion)

## Acknowledgements

- [FFmpeg](https://ffmpeg.org/), [libass](https://github.com/libass/libass), [libbluray](https://code.videolan.org/videolan/libbluray), [dav1d](https://code.videolan.org/videolan/dav1d), and [Silero VAD](https://github.com/snakers4/silero-vad)

## Legal Notice

Donby is a general-purpose local and standard-protocol media player. Donby does not host, provide, index, or endorse any media content or third-party content services. Users are solely responsible for ensuring that their local files and self-hosted media servers comply with applicable copyright and local laws.

## Trakt Notice

Donby uses Trakt, but is not endorsed or certified by Trakt.

## Privacy

See [PRIVACY.md](./PRIVACY.md).

## License & Commercial Licensing

Copyright (c) 2026 [DonJone](https://github.com/DonJone).

- **Open Source**: [GNU AGPL-3.0](./LICENSE)
- **Commercial License**: For closed-source integration, OEM redistribution, enterprise licensing, or App Store distribution, contact [donnnyjuan@gmail.com](mailto:donnnyjuan@gmail.com).
- **Contributions**: Pull requests require acceptance of [CLA.md](./CLA.md).
- **Third-Party Licenses**: See [THIRD_PARTY_LICENSES.txt](./THIRD_PARTY_LICENSES.txt) and [donby-deps](https://github.com/DonJone/donby-deps).
