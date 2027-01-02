# ADR 008: Core Purity, External Plugin Extraction & Runtime JS/JSON Plugin SDK (`DonbyPluginKit`)

- **Status**: Accepted (Phase 1 & Phase 2 core runtime + URL installer implemented)
- **Date**: 2027-01-01
- **Context**: Donby must remain a 100% general-purpose, protocol-neutral macOS media player (Emby, Jellyfin, WebDAV, OpenSubsonic, IPTV, Blu-ray ISO/BDMV, local libraries). Bundling site-specific proprietary modules, obfuscated bootstrap endpoints, custom site URL schemes, or optional vertical modules directly inside the core repository couples the core codebase to third-party services and bloats the core build matrix.

## 1. Decision

### Phase 1: Pure Core Extraction (Completed)
1. **Physical Removal from Core Repository**:
   - Extract `DonbyUHDModule` + `Sources/DonbyApp/Modules/UHD/` + `Resources/uhdnow_*.png` + UHD tests/docs and `DonbyMTVModule` + `Sources/DonbyApp/Modules/MTV/` + MTV contracts/slots/tests/docs into separate standalone repositories under `/Users/don/git/Donby/DonbyPlugins/` (`donby-plugin-uhd`, `donby-plugin-mtv`) with zero shared git history or build dependency.
   - Remove `ServerType.uhdNative`, `uhdnow://` URL scheme, `DONBY_PURE` / `DONBY_NO_MTV` compile toggles, and all third-party site branding from `DonbyCore`, `DonbyNetwork`, `DonbyApp`, `Package.swift`, and `build_app.sh`.
   - Keep `ServerType` decoding backward-compatible (`init(from:)` falls back unknown legacy raw values to `.emby`) so existing local user configs never fail to load.
2. **Retain Generic Host Seams**:
   - Keep `DonbyMediaServiceProvider` / `DonbyMediaServiceRegistry` (`DonbyCore`), `DonbyDanmakuSourceRegistry` (`DonbyCore`), and `DonbyAppExtensionCenter` / `DonbyPlayerCompanion` (`DonbyApp`) as protocol-neutral runtime extension points.

### Phase 2: Runtime Open Plugin Engine (`DonbyPluginKit`)
To allow users of the pure `Donby.app` binary to install community or self-authored plugins from external repositories **without recompiling Donby or loading unsigned native `.dylib` binaries**, Donby will introduce a sandboxed JS/JSON runtime plugin engine:

1. **Why JS/JSON (`JavaScriptCore`) instead of Native Swift `.dylib` / `.bundle`**:
   - **ABI Stability**: Swift has no stable cross-toolchain binary ABI; a minor compiler update breaks prebuilt `.dylib` plugins.
   - **macOS Code Signing & Gatekeeper**: Loading unsigned third-party `.dylib` bundles fails under Hardened Runtime / Library Validation and triggers Gatekeeper blocks.
   - **Cross-Arch Portability**: A single `.donbyplugin` (ZIP/directory with `manifest.json` + ES module JS) works identically on `arm64`, `x86_64`, and future macOS releases.
   - **Security Sandbox**: `JSContext` has zero direct filesystem, shell, or process access; all network I/O passes through a host-controlled `donby.http.fetch(...)` bridge with explicit manifest domain allowlists and TLS verification.

2. **Plugin Package Format (`.donbyplugin`)**:
   ```text
   my-plugin.donbyplugin/
   ├── manifest.json       # id, name, version, apiVersion, capabilities, permissions.hosts, authSchema
   ├── entry.js            # exports catalog/search/detail/resolveStream/danmaku/subtitles handlers
   └── icon.png            # optional square icon rendered by Donby native UI
   ```
   - Installed into `~/Library/Application Support/Donby/Plugins/<plugin-id>/` (routed via `DonbyStoragePaths` for `DONBY_HOME` test isolation).
   - Supports importing local `.donbyplugin` archives or user-supplied remote manifest URLs in **Settings -> Plugins**.

3. **Standard Capabilities Contract (`apiVersion: 1`)**:
   - `catalog`: `listLibraries()`, `listItems(libraryId, cursor, filters)`, `search(query, limit)` -> normalized `DonbyPluginMediaItem` DTOs mapped into `EmbyItem`.
   - `detail`: `getDetail(itemId)`, `listSeasons(seriesId)`, `listEpisodes(seriesId, seasonId)`.
   - `stream`: `resolveStream(itemId, sourceId)` -> standard HTTP(S) URL + optional headers + subtitle/chapter descriptors handed directly to Donby's native Turbo/KernelRust pipeline.
   - `lines` (optional): `listLines()`, `pingLine(lineId)`.
   - `danmaku` / `subtitles` (optional): standard comment / subtitle track lookup.
   - `auth`: declarative form fields (server URL, token, username/password) rendered by Donby's native Liquid Glass UI; secrets stored in AES-256-GCM plugin vault (`plugins_credentials.vault`, `0600`), never exposed to other plugins.

4. **Strict Neutrality & Security Invariants**:
   - Core Donby ships with **zero** bundled third-party content plugins, **zero** built-in plugin directory/store URLs, and **zero** hardcoded site domains or proxy routing rules.
   - Every plugin runs in an isolated `JSContext` with per-call timeout guards (e.g. 15s), memory limits, and host-enforced permission checks (`permissions.hosts`).
   - Core UI renders all plugin content using canonical Donby SwiftUI views (`EmbyMainView`, `DetailView`, `PlayerView`) — plugins never inject arbitrary native views.

## 2. Consequences
- **Positive**: Main Donby repository and public Releases are 100% general-purpose, smaller, faster to build, and free of third-party service coupling. External plugins can evolve independently in separate repositories without touching Donby core.
- **Trade-off**: Rich custom UI panels that previously lived in compiled SwiftUI modules (e.g., bespoke dashboards) must either express themselves through standard declarative schemas in `DonbyPluginKit` or live outside Donby.
