# Donby Agent Development Protocol

This repository is developed primarily by AI agents (Antigravity). Follow this protocol strictly to minimize token usage, redundant codebase exploration, and regression risk.

## 1. Mandatory Read-First Routing & Targeted Read Budget (Progressive Disclosure)
Before grepping or reading multi-file subsystems across `Sources/` or `KernelRust/src/`, ALWAYS:
1. Read [docs/agent/INDEX.md](docs/agent/INDEX.md) first (< 100 lines).
2. Load ONLY the 1-2 relevant module maps under `docs/agent/modules/`.
3. Check `docs/agent/decisions/` before changing streaming concurrency, caching, or kernel architecture.
4. For local test harness paths and real-server benchmark commands, check `docs/agent/local/` (git-ignored, local-only).
5. **Targeted Symbol Read Budget (Overrides Default Whole-File Reads)**:
   - **No Speculative Multi-File Full Reads**: Even though source files are `<= 800` lines, NEVER batch-read full `> 300`-line source files across multiple subsystems while diagnosing an unlocalized symptom. Narrow the stage first via runtime logs, metrics, or `ffprobe`/harnesses.
   - **`rg -n` -> Slice Read (`StartLine`..`EndLine`)**: After getting entry symbols from `docs/agent/modules/`, locate exact line numbers with `rg -n` (or `grep -n`) and call `read_file` with `StartLine`/`EndLine` (`80-180` lines around the target function/struct). Keep exploratory source reads `<= ~400` total lines per turn; read an entire source file ONLY after confirming you will edit its broader file-wide structure.

## 2. Mandatory Commit, Version, Release & Documentation Sync Protocol
Every **code commit** MUST bind **Version Bump + Structured Commit + `docs/agent/` Sync + GitHub Release** together (pure `docs:`-only commits do not bump the version or publish a release):
1. **Atomic Version Bump (`vX.Y.Z`)**:
   - Increment the patch version (e.g. `1.4.11 -> 1.4.12`, or minor on user request) across ALL 5 version locations in the same commit:
     - `build_app.sh` (`APP_VERSION="${DONBY_VERSION:-X.Y.Z}"`)
     - `scripts/package_dmg.sh` (`VERSION="${DONBY_VERSION:-${DEFAULT_VERSION:-X.Y.Z}}"`)
     - `Sources/DonbyCore/AppUpdatePolicies.swift` (`DonbyAppInfo.fallbackVersion`)
     - `Tests/DonbyCoreTests/DonbyCoreTests.swift` (`#expect(DonbyAppInfo.fallbackVersion == "X.Y.Z")`)
     - `docs/agent/INDEX.md` (`Current Version`)
     *(All Swift modules read `DonbyAppInfo.version`; `scripts/package_dmg.sh` derives `DEFAULT_VERSION` from `build_app.sh` with a synced fallback literal, and CI reads tags / `build_app.sh`.)*
2. **Structured Commit Message**:
   - Header: `<type>(<scope>): <concise summary> (vX.Y.Z) [local-release]` (Conventional Commits; version suffix mandatory for code commits; append `[local-release]` when publishing locally via `scripts/release_local.sh` to skip redundant cloud CI).
   - Body (recommended for non-trivial commits): `Why` / `What` / `Invariants` / `Verified`.
3. **Mandatory GitHub Release on Every Version Bump (Channel-Aware & Local-First Dual-Arch)**:
   - Every time the version number `vX.Y.Z` changes, publish a GitHub Release via `./scripts/release_local.sh X.Y.Z [--prerelease|--stable]` (default, no `--force-local-upload` and no `--ci`). On a macOS `> 15` host with isolated compat prefixes (`~/donby-deps-arm64/donby-prefix` and `~/donby-deps-x86_64/donby-prefix`, provisioned by `./scripts/setup_compat_deps.sh`), `release_local.sh` automatically packages BOTH `arm64` and `x86_64` locally with zero Rosetta, merges `latest.json` + `SHA256SUMS.txt`, syncs `/Applications/Donby.app` in-place via APFS CoW, and uploads all 6 assets directly — `build-dmg.yml` `preflight` then skips macOS CI in ~10s and `notify-release.yml` fires immediately. Without a compat prefix on macOS `> 15`, `release_local.sh` delegates release packaging to GitHub Actions `macos-26` CI (cached `conda-forge` `minos <= 13.0` deps). Only pass `--force-local-upload` when you explicitly want local packaging failures to fail loud instead of falling back to CI. **NEVER pass `DONBY_STRICT_DYLIB_COMPAT=0` for a public release** — a `minos > 15` bundle can never reach GitHub Releases this way. To fix a broken asset already on a tag (e.g. `v2.2.43`), run `gh workflow run build-dmg.yml --ref v2.2.43 -f version=2.2.43 -f arch=<arm64|x86_64>` — `--clobber` replaces the stale assets without re-triggering Telegram notifications.
   - **Default Channel = `pre-release` (`--prerelease`)**: Unless the user explicitly requests a Stable / formal release (`--stable`), ALWAYS publish to the **`pre-release`** channel (`--prerelease`). Stable releases require explicit user confirmation and pass `--stable` (which sets GitHub `--latest`).
4. **Append to Active Changelog Shard**:
   - Add one structured entry at the top of the current version shard under `docs/agent/changelog/` (currently `docs/agent/changelog/v2.2.md`) keyed by **`vX.Y.Z`** (never `(next)` or bare `main`) following `docs/agent/changelog/TEMPLATE.md`, including release channel (`Pre-release` or `Stable`).
   - Rotate the active shard every **5 patch versions** (before adding the 6th entry to `v<major>.<minor>.md`, archive the previous 5 entries into `v<major>.<minor>.<A>-v<major>.<minor>.<B>.md` and start a fresh shard), or when bumping a minor version (e.g., `v2.3.md`), or when a shard exceeds ~300 lines.
5. **Incremental Module Map Update**:
   - Update the affected `docs/agent/modules/*.md` (including its `Last synced: vX.Y.Z` header) ONLY when symbols, state machines, lock ordering, key thresholds, or invariants change. Do NOT rewrite untouched docs or copy full source code into docs.
   - `scripts/check_agent_docs.py` and `.githooks/` enforce `1:1` file-inventory coverage, zero per-file line-count tags in module maps, and staged domain co-change checks: internal-only code edits that leave module docs 100% accurate must declare `Doc-Sync: unchanged (<reason>)` in the commit body, while file additions/deletions/renames or top-level non-private symbol/ABI changes unconditionally require updating the mapped module doc.
6. **ADR Creation**:
   - Add a numbered file under `docs/agent/decisions/` when making a non-obvious architectural trade-off or rejecting an approach that failed in real testing (prevents future agents from retrying failed ideas).

## 3. Hard Redlines
- **Zero Secrets in Tracked Files**: Never write real server hostnames, URLs, API tokens, or user credentials into `AGENTS.md` or tracked files under `docs/agent/`. Keep environment-specific notes in `docs/agent/local/` (git-ignored).
- **Zero Emojis**: Do not use Unicode emojis in code, comments, commit messages, or docs.
- **Audio & Storage Isolation in Tests**: Always run CLI/automated playback tests with `DONBY_TEST_MUTED=1` and an isolated `DONBY_HOME=$(mktemp -d)` so user audio and production caches/settings are never touched.
- **macOS CLT SDK & Fast Build**: Use `./scripts/dev.sh build` / `./scripts/dev.sh test` (or pass `--build-system native --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk` to `swift build`) to avoid Swift 6.4 `swiftbuild` explicit-module cache invalidation on CLT. `./build_kernel.sh` builds `KernelRust` into per-arch `build_kernel/<arch>/libdonby_kernel.a` and SwiftPM compiles `DonbyKernelC/*.c` in pure C11.
- **Extension Isolation & Design System Firewall**:
  - Never scatter `#if canImport(DonbyUHDModule)` across core files (`PlayerView`, `ServerViews`, `AppState`, `DetailView`, `EmbyMainView`, `SettingsView`); route all optional service integrations through `DonbyMediaServiceRegistry` (`DonbyCore`) and `DonbyAppExtensionCenter` / `DonbyPlayerCompanion` (`Sources/DonbyApp/Extensions/DonbyAppExtension.swift`), keeping `DONBY_PURE=1 ./scripts/dev.sh build` green.
  - Extension UI under `Sources/DonbyApp/Modules/UHD/` MUST reuse canonical Donby components (`Components/*`, `PlayerDrawerGlassCard`, `ServerLineOptionRow`) with zero custom non-Donby badges/buttons, sanitize all remote API copy at the `DonbyUHDModule` boundary (`UHDDisplayNormalizer`), and preserve seamless standard-Emby fallback when the extension is disabled.
- **Doc Sync & `<= 800L` Source Gate**: Never bypass `.githooks` (`--no-verify`) or raise `LEGACY_LINE_CAPS` in `scripts/check_agent_docs.py`; keep every new/refactored source file `<= 800` lines and registered `1:1` in `docs/agent/modules/`.
- **Tiered Verification & Post-Major-Change Auto-Install**:
  - L1 (quick intermediate edit): `./scripts/dev.sh build` (~1.7s incremental) and optional `./build_app.sh --fast` (~2.8s local debug-Swift + `-O3`-kernel hot-install to `/Applications/Donby.app`; never for releases/CI).
  - L2 (subsystem logic): `./scripts/dev.sh test` (isolated `DonbyCoreTests` + Rust tests + `check_agent_docs.py`) or targeted real-server harness with `DONBY_TEST_MUTED=1`.
  - **Substantial Code Change Handoff (Auto-Install + Trace Reset, Do Not Ask)**: Whenever a substantial code/feature change is completed and passes L1/L2 tests, DO NOT ask whether to install — automatically:
    1. Stop any running `Donby` instance (`pkill -x Donby || true`).
    2. Build & install Release in-place to `/Applications/Donby.app` via `./build_app.sh` (preserving Dock inode).
    3. Clear local usage traces in `com.don.Donby` so the user can test fresh immediately (`defaults delete com.don.Donby <key>` for `donby.subtitleMemory.v1`, `donby.globalPreferredSubtitle.v1`, `donby.globalPreferredSecondarySubtitle.v1`, `donby.subtitleStyle.v1`, `donby.watchHistory.v3`, `donby.cachedSeriesNames.v1`, `donby.searchHistory.v1`, plus `killall cfprefsd 2>/dev/null || true`). NEVER delete server accounts/configs (`donby.servers.v2`, `donby.activeServerId`, `donby.deviceId`, `donby.localFolders.v1`, `donby.module.uhd.enabled`), `~/Library/Application Support/Donby/credentials.vault`, or downloaded media.
  - L3 (GitHub release): `./scripts/release_local.sh X.Y.Z` on versioned commits / explicit release requests (`release_local.sh` always forces `DONBY_STRICT_DYLIB_COMPAT=1`, auto-syncs `/Applications/Donby.app` in-place via APFS CoW, automatically builds and uploads BOTH `arm64` and `x86_64` locally when `~/donby-deps-arm64` and `~/donby-deps-x86_64` are provisioned so macOS CI is skipped in ~10s, and falls back to `macos-26` CI otherwise; NEVER pass `DONBY_STRICT_DYLIB_COMPAT=0`).
