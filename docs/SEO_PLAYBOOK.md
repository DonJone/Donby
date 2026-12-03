# Donby SEO & Search Visibility Playbook

> Canonical Product Entity: **Donby** (`https://donjone.github.io/Donby/` | `https://github.com/DonJone/Donby`)
> Baseline Version Audited: `v2.1.13` (macOS 13.0+, Apple Silicon `arm64` & Intel `x86_64`)

---

## 1. Root-Cause Diagnosis: Why Google Misses Donby Today

Before this SEO overhaul, searching Google for `Donby macOS 播放器 Emby` triggered spell-correction (treating `Donby` as a typo for `Emby`) and did not surface `DonJone/Donby` at all. Five concrete factors caused this:

1. **Brand Token Phonetic & Edit-Distance Collision (`Donby` vs `Emby` / `Dolby`)**
   - `Donby` has a Levenshtein edit distance of 2 from `Emby` and 1 from `Dolby`. When a brand name has almost no independent web mentions or structured entity data, Google's query-rewriting layer assumes the user mistyped the dominant entity (`Emby`).
2. **No Official Website or Structured Entity Graph**
   - `homepageUrl` on GitHub was empty and `https://donjone.github.io/Donby/` returned `404`.
   - Without a dedicated site, Donby had no `SoftwareApplication` or `FAQPage` JSON-LD schema, no `sameAs` entity linking, no XML `sitemap.xml`, no `hreflang` bilingual annotations, and no Google Search Console property to trigger direct indexing.
3. **Repository Metadata Blind Spots**
   - The previous GitHub repository description (`专为 macOS 打造的纯Vibe 0手工播放器`) contained zero searchable protocol, capability, or English terms (`Emby`, `Jellyfin`, `4K HDR`, `Dolby Vision`, `media player`).
   - Only 8 GitHub topics were set (GitHub allows up to 20).
4. **Single-Language, Short README Without High-Intent Query Coverage**
   - `README.md` was 78 lines, Chinese-only, with no `README_EN.md`, no structured feature matrix, and no FAQ addressing common search intents (Apple Silicon vs Intel/Hackintosh support, Dolby Vision/HDR10 Metal EDR, dual subtitles with Silero VAD, or macOS Gatekeeper quarantine fixes).
5. **Near-Zero Off-Page Backlinks & Chinese-Only GitHub Releases**
   - Recent GitHub Releases (`v2.1.12` Latest, `v2.1.13` Pre-release) contained Chinese-only installation steps plus raw commit logs, with no English summary, no link to an official site, and no category keywords.
   - Without third-party links from awesome-lists, directories, or community discussions anchoring the token `Donby` to macOS media playback, Google lacks external validation that `Donby` is an intentional product name rather than a misspelling.

---

## 2. Canonical Entity & On-Page Architecture

All web pages, repository metadata, and external submissions must reinforce one consistent entity graph:

- **Canonical Entity Name**: `Donby` (always paired with category + platform + protocol qualifiers in titles and opening prose to disambiguate from `Emby` and `Dolby`).
- **Canonical URLs**:
  - Primary Website (ZH): `https://donjone.github.io/Donby/`
  - English Website (EN): `https://donjone.github.io/Donby/en/`
  - Source Repository: `https://github.com/DonJone/Donby`
  - Downloads / Releases: `https://github.com/DonJone/Donby/releases`
  - License: `https://github.com/DonJone/Donby/blob/main/LICENSE` (`AGPL-3.0 + Commons Clause`)
- **Structured Data**: Both `/` and `/en/` emit a single `@graph` JSON-LD block connecting `WebSite`, `SoftwareApplication` (`sameAs` -> GitHub repo + site URLs), and `FAQPage` (matching visible `<details>` items verbatim), plus `site/llms.txt` for AI search engines (Google AI Overviews, Perplexity, ChatGPT Search).

### 2.1 Target Keyword Matrix

| Intent Tier | Chinese Queries | English Queries |
| :--- | :--- | :--- |
| Brand / Navigational | `Donby`, `Donby 播放器`, `Donby macOS`, `Donby 下载`, `Donby Emby`, `Donby Jellyfin` | `Donby`, `Donby macOS media player`, `Donby DMG download`, `Donby GitHub` |
| Core Category | `macOS Emby 播放器`, `macOS Emby 原生客户端`, `macOS Jellyfin 原生客户端`, `macOS 4K HDR 播放器`, `macOS 杜比视界播放器` | `native macOS Emby client`, `native macOS Jellyfin player`, `macOS 4K HDR Dolby Vision player`, `SwiftUI Metal video player` |
| Long-Tail / Alternatives | `Infuse 替代 macOS`, `macOS 双语字幕播放器`, `Silero VAD 字幕时间轴对齐`, `Intel x64 黑苹果 Emby 播放器`, `macOS IPTV 播放器`, `Emby 离线缓存` | `Infuse alternative macOS`, `IINA alternative Emby Jellyfin`, `macOS Metal EDR 4K Remux player`, `dual subtitles macOS player`, `Apple Silicon Intel x64 Emby player` |

### 2.2 Canonical GitHub Repository Metadata

- **Description (228 / 350 chars)**:
  `Native macOS (Apple Silicon & Intel x64) media player for Emby, Jellyfin, UHDNow, IPTV & local libraries — Rust/C11 kernel, Metal EDR 4K HDR10/Dolby Vision, dual subtitles & Silero VAD sync. 专为 macOS 打造的原生 Emby/Jellyfin 4K HDR 播放器。`
- **Homepage URL**: `https://donjone.github.io/Donby/`
- **Topics (20)**:
  `macos`, `media-player`, `video-player`, `emby`, `emby-client`, `jellyfin`, `jellyfin-client`, `iptv`, `swiftui`, `rust`, `metal`, `ffmpeg`, `videotoolbox`, `hdr10`, `dolby-vision`, `4k-hdr`, `apple-silicon`, `subtitles`, `libass`, `streaming-player`

---

## 3. Maintainer Execution Checklist: Search Engine Indexing (Day 1)

Run this checklist immediately after GitHub Pages is enabled (Source: **GitHub Actions**) and `.github/workflows/deploy-pages.yml` succeeds on `main`.

### 3.1 Verify Live GitHub Pages Deployment

- [ ] Confirm `https://donjone.github.io/Donby/` returns HTTP `200` and renders the Chinese landing page.
- [ ] Confirm `https://donjone.github.io/Donby/en/` returns HTTP `200` and renders the English landing page.
- [ ] Confirm `https://donjone.github.io/Donby/sitemap.xml`, `robots.txt`, `llms.txt`, and `assets/og-cover.png` return HTTP `200`.

### 3.2 Google Search Console (GSC)

Because `github.io` is a shared domain, you MUST use the **URL prefix** property type (not Domain).

1. [ ] Open [Google Search Console](https://search.google.com/search-console) and click **Add property** -> **URL prefix**.
2. [ ] Enter `https://donjone.github.io/Donby/` (include trailing slash).
3. [ ] Verify ownership using either method:
   - **Option A (Recommended — HTML tag)**: Copy the `<meta name="google-site-verification" content="YOUR_TOKEN">` tag provided by GSC, uncomment the placeholder in both `site/index.html` and `site/en/index.html`, commit and push to `main`, wait for `deploy-pages.yml` to finish, then click **Verify**.
   - **Option B (HTML file)**: Download the `google<token>.html` file from GSC, place it at `site/google<token>.html`, push to `main`, then click **Verify**.
4. [ ] Navigate to **Indexing -> Sitemaps** -> enter `sitemap.xml` -> click **Submit**. Confirm status changes to `Success` with 2 discovered URLs.
5. [ ] Use the top **URL Inspection** bar to request immediate indexing for both canonical pages:
   - [ ] Inspect `https://donjone.github.io/Donby/` -> click **Test Live URL** -> click **Request Indexing**.
   - [ ] Inspect `https://donjone.github.io/Donby/en/` -> click **Test Live URL** -> click **Request Indexing**.
6. [ ] Validate structured data at [Google Rich Results Test](https://search.google.com/test/rich-results) for both `/` and `/en/`. Confirm `SoftwareApplication` and `FAQPage` parse with zero errors.

### 3.3 Bing Webmaster Tools & IndexNow

Bing powers search results for Bing, DuckDuckGo, Yahoo, Microsoft Copilot, and portions of ChatGPT Search.

1. [ ] Open [Bing Webmaster Tools](https://www.bing.com/webmasters/).
2. [ ] Click **Import from Google Search Console** (fastest once GSC is verified) or add `https://donjone.github.io/Donby/` manually via `<meta name="msvalidate.01" ...>` in `site/index.html`.
3. [ ] Submit sitemap: `https://donjone.github.io/Donby/sitemap.xml`.
4. [ ] Set up **IndexNow** for instant crawl notifications on future updates:
   - Generate a 32-character hex key:
     ```bash
     openssl rand -hex 16
     ```
   - Save that exact key string inside `site/<YOUR_KEY>.txt` (single line, no trailing text) and push to `main`.
   - After any site or major release update, notify IndexNow (Bing, Yandex, Seznam, Naver):
     ```bash
     curl -X POST "https://api.indexnow.org/indexnow" \
       -H "Content-Type: application/json; charset=utf-8" \
       -d '{
         "host": "donjone.github.io",
         "key": "<YOUR_KEY>",
         "keyLocation": "https://donjone.github.io/Donby/<YOUR_KEY>.txt",
         "urlList": [
           "https://donjone.github.io/Donby/",
           "https://donjone.github.io/Donby/en/"
         ]
       }'
     ```
   - Expect HTTP `200` or `202`.

### 3.4 GitHub Social Preview Image

Setting a custom Social Preview replaces GitHub's generic repository card on social platforms, forums, and messaging apps, improving click-through rate when links are shared.

1. [ ] Open `https://github.com/DonJone/Donby/settings`.
2. [ ] Under **General -> Social preview**, click **Edit** -> **Upload an image...**.
3. [ ] Upload `site/assets/og-cover.png` (pre-generated at `1200x630` PNG, < 500 KB).
4. [ ] Test link previews using [OpenGraph.xyz](https://www.opengraph.xyz/) or by pasting `https://donjone.github.io/Donby/` and `https://github.com/DonJone/Donby` in a private chat.

---

## 4. Off-Page Backlinks, Directories & Entity Building (Weeks 1-4)

Technical SEO makes Donby crawlable; external mentions and backlinks are what teach Google that **Donby** is a distinct software brand and stop spell-correction to `Emby`. Aim for 5-15 genuine, high-relevance referring domains in the first month.

### 4.1 Verified GitHub Awesome-Lists (Pull Request Targets)

Before opening a PR, read each repository's `CONTRIBUTING.md` carefully. Note that Donby uses `AGPL-3.0 + Commons Clause` (source-available rather than pure OSI open-source), which some strict lists filter on.

| Target Repository | URL | Best Section & Notes |
| :--- | :--- | :--- |
| `jaywcjlove/awesome-mac` | `https://github.com/jaywcjlove/awesome-mac` | Audio & Video / Media Players (active, high domain authority; supports both EN and ZH READMEs). |
| `jaywcjlove/awesome-swift-macos-apps` | `https://github.com/jaywcjlove/awesome-swift-macos-apps` | Video / Media Players (specifically showcases native Swift macOS apps). |
| `awesome-jellyfin/awesome-jellyfin` | `https://github.com/awesome-jellyfin/awesome-jellyfin` | `CLIENTS.md` -> macOS / Desktop Clients. Highlight native SwiftUI, Metal EDR HDR10/Dolby Vision, and Rust/C11 kernel. |
| `serhii-londar/open-source-mac-os-apps` | `https://github.com/serhii-londar/open-source-mac-os-apps` | Audio & Video -> Video Players (Swift). Check PR rules regarding `AGPL-3.0 + Commons Clause` eligibility before submitting. |
| `Kussie/awesome-home-media-server` | `https://github.com/Kussie/awesome-home-media-server` | Media Players / Emby & Jellyfin Clients (note: there is no single widely-recognized standalone `awesome-emby` repository). |
| `awesome-selfhosted/awesome-selfhosted` | `https://github.com/awesome-selfhosted/awesome-selfhosted` | Media Streaming / Clients — check license policy first; `awesome-selfhosted` generally enforces strict OSI-approved licenses only. |

**Ready-to-Use Awesome-List PR Line (English)**:
```markdown
- [Donby](https://donjone.github.io/Donby/) ([GitHub](https://github.com/DonJone/Donby)) - Native macOS media player for Emby, Jellyfin, IPTV, and local libraries, built with SwiftUI, Metal EDR (4K HDR10/Dolby Vision), and a custom Rust/C11 playback kernel.
```

**Ready-to-Use Awesome-List PR Line (Chinese, e.g., `awesome-mac` ZH)**:
```markdown
- [Donby](https://donjone.github.io/Donby/) ([GitHub](https://github.com/DonJone/Donby)) - 专为 macOS 打造的原生 Emby / Jellyfin / IPTV 与本地媒体播放器，基于 SwiftUI、Metal EDR（4K HDR10 / 杜比视界）与自研 Rust/C11 播放内核。
```

### 4.2 Homebrew Distribution Strategy (Custom Tap Now -> Official Cask Later)

Official `homebrew/homebrew-cask` currently enforces two gates:
- **Popularity threshold**: at least **75 GitHub stars** for third-party submissions, or **225 GitHub stars** for maintainer self-submissions.
- **Signing/Gatekeeper compliance**: official casks require Apple Developer notarization or compliance with Homebrew's unsigned-app policy; ad-hoc signed builds requiring `xattr -rd com.apple.quarantine` are normally rejected until notarized.

**Step 1 (Immediate — High SEO Value)**: Create a public Homebrew Tap repository `https://github.com/DonJone/homebrew-tap` with `Casks/donby.rb` so users can install via:

```bash
brew tap donjone/tap
brew install --cask donby
```

Starter `Casks/donby.rb` structure (fill in real `sha256` hashes from each release's `SHA256SUMS.txt`):

```ruby
cask "donby" do
  arch arm: "arm64", intel: "x86_64"

  version "2.1.13"
  sha256 arm:   "<SHA256_ARM64_DMG>",
         intel: "<SHA256_X86_64_DMG>"

  url "https://github.com/DonJone/Donby/releases/download/v#{version}/Donby-#{version}-macOS-#{arch}.dmg",
      verified: "github.com/DonJone/Donby/"
  name "Donby"
  desc "Native macOS media player for Emby, Jellyfin, IPTV, and local 4K HDR libraries"
  homepage "https://donjone.github.io/Donby/"

  depends_on macos: ">= :ventura"

  app "Donby.app"

  caveats <<~EOS
    Donby is currently distributed with an ad-hoc signature.
    If macOS Gatekeeper blocks the first launch, run:
      sudo xattr -rd com.apple.quarantine /Applications/Donby.app
  EOS
end
```

**Step 2 (Post-Milestone)**: Once the repository passes the star threshold and uses an Apple Developer ID notarized build, submit `donby.rb` to `homebrew/homebrew-cask` so `brew install --cask donby` works globally and creates an authoritative `formulae.brew.sh/cask/donby` backlink.

### 4.3 Software Directories & Alternative Comparisons

1. [ ] **AlternativeTo** (`https://alternativeto.net/manage-item`):
   - Name: `Donby`
   - Official Website: `https://donjone.github.io/Donby/`
   - Platform: `Mac` (macOS 13+)
   - License: `Free` / `Source-available` (note `AGPL-3.0 + Commons Clause` accurately)
   - Link as an alternative to: **Infuse**, **IINA**, **Jellyfin Media Player**, **VidHub**, and **Emby**.
   - Impact: AlternativeTo ranks at the top of Google for `Infuse alternative macOS` and `Jellyfin macOS client` queries and provides strong entity co-occurrence.
2. [ ] **SaaSHub** (`https://www.saashub.com/submit`) and **MacUpdate** (`https://www.macupdate.com/`):
   - Submit with identical canonical name (`Donby`), homepage (`https://donjone.github.io/Donby/`), and `site/assets/og-cover.png` / screenshots.

### 4.4 Community Launches & Technical Write-Ups

Avoid drive-by spam links. Share authentic engineering stories (such as why Donby moved from `libmpv` to a custom zero-dependency Rust/C11 kernel and Metal EDR pipeline) and always include both the official website (`https://donjone.github.io/Donby/`) and GitHub repository link.

- **Chinese Communities**:
  - [ ] **V2EX** (`/go/macos` or `/go/share`)
  - [ ] **Linux.do** (Mac / 影音 / 开源分享)
  - [ ] **少数派 (sspai)** or **知乎** technical deep-dive post
- **English Communities**:
  - [ ] **Reddit**: `r/emby`, `r/jellyfin`, `r/macapps` (follow each subreddit's self-promotion / showcase rules; space posts across separate days)
  - [ ] **Emby Community Forum**: `https://emby.media/community/` (Third Party / Showcase section)
  - [ ] **Hacker News**: `Show HN: Donby – Native macOS Emby/Jellyfin 4K HDR player with a custom Rust kernel`

#### Ready-to-Use Submission Blurbs

**1. Directory Short Description (English, ~220 chars)**:
> Donby is a native macOS 13+ media player for Emby, Jellyfin, UHDNow API, IPTV, and local libraries. Built with SwiftUI, Metal EDR (4K HDR10 and Dolby Vision), and a custom Rust/C11 playback kernel with VideoToolbox hardware decoding, dual subtitles, and Silero VAD timeline sync.

**2. Directory Short Description (Chinese, ~130 chars)**:
> Donby 是一款专为 macOS 13+（Apple Silicon 与 Intel x64）打造的原生媒体播放器，支持 Emby、Jellyfin、UHDNow API、IPTV 与本地影库。基于 SwiftUI、自研 Rust/C11 播放内核与 Metal EDR 渲染，流畅支持 4K HDR10、杜比视界、双语字幕与 Silero VAD 自动时间轴对齐。

**3. Chinese Community Post Template (V2EX / Linux.do)**:
> **标题**：做了一款原生 macOS Emby / Jellyfin 播放器 Donby：自研 Rust/C11 内核 + Metal EDR 4K HDR / 杜比视界 + 双语字幕对齐
>
> **正文要点**：
> - 为什么做 Donby：在 macOS 上寻找一款界面原生、不依赖重型跨平台框架、且能直接流畅播放 4K HDR10 / Dolby Vision Remux 的 Emby / Jellyfin 客户端。
> - 核心架构：SwiftUI + AppKit 原生界面、自研零外部 crate 依赖的 Rust/C11 播放内核（封装 FFmpeg / VideoToolbox / AudioToolbox / libass）、Metal EDR 渲染管线。
> - 实用能力：支持 Emby、Jellyfin、UHDNow API、IPTV 与本地文件夹；多线程分片缓存与离线下载；ASS/SRT/PGS 双语同步字幕与 Silero VAD 音轨自动对齐；同时提供 Apple Silicon (`arm64`) 与 Intel / x64 黑苹果 (`x86_64`) DMG（macOS 13.0+）。
> - 官网：`https://donjone.github.io/Donby/`
> - GitHub & 下载：`https://github.com/DonJone/Donby`（开源协议：AGPL-3.0 + Commons Clause）

**4. English Community Post Template (Reddit `r/emby` / `r/jellyfin` / `r/macapps` / Show HN)**:
> **Title**: Donby – A native macOS media player for Emby, Jellyfin, IPTV, and local libraries (Rust/C11 kernel + Metal EDR 4K HDR/Dolby Vision)
>
> **Body highlights**:
> - Built natively for macOS 13.0+ (both Apple Silicon `arm64` and Intel `x86_64` DMG builds) using SwiftUI/AppKit instead of Electron or generic cross-platform wrappers.
> - Playback stack: custom Rust/C11 playback kernel wrapping FFmpeg, VideoToolbox hardware decoding (with automatic multi-threaded software fallback), Metal EDR rendering for 4K HDR10 and Dolby Vision, and libass/PGS subtitle rendering.
> - Features: Emby, Jellyfin, UHDNow API, IPTV, and local folder support; multi-lane HTTP/2 range streaming and offline library caching; simultaneous dual subtitles with Silero VAD audio-based timeline alignment.
> - Website: `https://donjone.github.io/Donby/en/`
> - Source & Releases: `https://github.com/DonJone/Donby` (AGPL-3.0 + Commons Clause)

---

## 5. Ongoing Release Hygiene (GitHub Releases & Site Sync)

Live inspection of `v2.1.12` (Latest), `v2.1.13` (Pre-release), and `scripts/release_local.sh` shows that current release titles are bare version tags (`v2.1.13`) and release bodies contain only Chinese install steps plus raw auto-generated commit notes. Follow these four habits on future releases:

1. **Use Descriptive Titles on Stable Releases**
   - Keep the Git tag clean (`v2.2.0`), but give Stable releases a descriptive title such as:
     `Donby v2.2.0 — Native macOS Emby & Jellyfin 4K HDR Player`
   - GitHub renders the release title directly into the page `<title>` and `<h1>`, improving search rankings for `Donby macOS download` queries.
2. **Use a Bilingual Release Body Header**
   - Prepend a concise 2-line bilingual summary with canonical website links above the install instructions:
     ```markdown
     **Donby** — Native macOS 13.0+ media player for Emby, Jellyfin, UHDNow API, IPTV, and local 4K HDR10 / Dolby Vision libraries (Apple Silicon `arm64` & Intel `x86_64`).
     Official Website: https://donjone.github.io/Donby/ (中文) | https://donjone.github.io/Donby/en/ (English)
     ```
   - Retain both the Chinese and a concise English DMG install + Gatekeeper `xattr` snippet below the highlights.
3. **Promote Tested Milestones to `--stable` (`/releases/latest`)**
   - `scripts/release_local.sh` defaults to `--prerelease` (`--latest=false`). Google, GitHub badges, Homebrew, and external aggregators prioritize `/releases/latest`.
   - Periodically promote stable milestones via `./scripts/release_local.sh X.Y.Z --stable` so `/releases/latest` never goes stale.
4. **Sync Landing Page Version & Ping IndexNow on Stable Releases**
   - Update `"softwareVersion"` in `site/index.html` and `site/en/index.html` JSON-LD (and visible version badge if shown).
   - Update `<lastmod>` in `site/sitemap.xml` to the release date (`YYYY-MM-DD`).
   - Push to `main` (which triggers `.github/workflows/deploy-pages.yml`) and send an IndexNow ping.

---

## 6. Verification & Progress Tracking (30 / 60 / 90 Days)

Track real search progress in Google Search Console and Bing Webmaster Tools without guessing:

- **Week 1 (Indexing Gate)**:
  - `site:donjone.github.io/Donby` returns both `/` and `/en/` in Google and Bing.
  - `site:github.com/DonJone/Donby` shows the updated bilingual description in Google's snippet.
  - Rich Results Test passes with 0 errors for `SoftwareApplication` and `FAQPage`.
- **Day 30 (Entity Disambiguation Gate)**:
  - Searching `Donby macOS 播放器 Emby` or `Donby macOS media player` without quotes returns `donjone.github.io/Donby/` and `github.com/DonJone/Donby` on page 1 without "Did you mean: Emby" suppressing results.
  - At least 3-5 external backlinks live (awesome-lists, AlternativeTo, Homebrew tap, community launch posts).
- **Day 60-90 (Category & Long-Tail Growth)**:
  - Track GSC impressions and clicks for non-brand queries (`macOS Emby 播放器`, `macOS Jellyfin 客户端`, `Infuse alternative macOS`, `macOS 4K HDR Dolby Vision player`, `macOS 双语字幕播放器`).
  - Expand FAQ sections in `site/index.html`, `site/en/index.html`, `README.md`, and `README_EN.md` based on real high-impression, low-CTR queries observed in GSC Performance reports.
