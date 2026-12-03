# ADR-007: Direct `libbluray`/`libudfread` ISO Streaming & Local `.strm` Origin Identity (`v2.1.22`)

## Status
Accepted (`v2.1.22`)

## Context
Donby needed first-class playback for two media formats across both local libraries and Emby/STRM workflows:
1. **Blu-ray & DVD `.iso` / `BDMV` / `VIDEO_TS` disc images**: Stock Homebrew `libavformat` is built without `--enable-libbluray`. Rebuilding FFmpeg from source would complicate local builds and dual-arch CI, while mounting `.iso` files via `hdiutil attach` cannot stream remote HTTP/Emby `.iso` images, pollutes Finder volumes, and requires mount/unmount lifecycle cleanup.
2. **Local `.strm` pointer files**: `.strm` files can point to either local media (including `.iso`) or remote HTTP/HTTPS/RTSP URLs with custom `#EXTVLCOPT` or Kodi `|Header=Value` HTTP headers. Reusing `currentResource.streamURL` as watch-history identity breaks resume progress in `FilesModuleView` (`local:<strmPath>`), overwrites titles with raw CDN tokens, and previously triggered spurious Emby progress POSTs when `activeServer` was populated.

## Decision
1. **Link `libbluray` and `libudfread` Directly in `DonbyKernelC`**:
   - Link Homebrew `-lbluray` and `-ludfread` in `Package.swift`; `scripts/bundle_dylibs.py` recursively copies `libbluray.4.dylib`, `libudfread.3.dylib`, and all transitive non-system dylibs into `Contents/Frameworks` with `@rpath` rewrites and codesigning.
   - Implement `Sources/DonbyKernelC/dk_ffi_disc.c` and `dk_ffi_disc_dvd.c` exposing Blu-ray (`bd_open_disc` / `bd_open_stream` -> `mpegts` `AVIOContext`) and DVD (`udfread_open` / `udfread_open_input` / `VIDEO_TS` largest titleset `VTS_XX_1..9.VOB` concatenation -> `mpeg` `AVIOContext`).
   - Route remote `.iso` streams (both Turbo `DKStreamBridge` custom AVIO and direct `avio_open2`) through a thread-safe 2048-byte `DKDiscBlockSrc` reader that loops short reads across Turbo 512 KiB chunk boundaries and checks `interrupt_cb` on every iteration.
   - Detect extensionless remote `.iso` streams (e.g., Emby DirectPlay URLs) by probing sector 16 (`0x8000` for `BEA01`/`CD001`/`NSR02`/`NSR03`, already inside Turbo Chunk 0) and rewinding to offset `0` when not a disc image.
   - Fail fast on AACS/BD+ encrypted Blu-ray discs into `last_open_error_mtx` and surface redacted `kernelErrorSummary` in `PlayerView` `openingErrorMessage`.
   - Enforce strict reverse teardown order (`avformat_close_input` -> `avio_context_free` -> `dk_disc_close` -> `close_custom_io`) across all open-failure, abort, thumbnail, and close paths.
2. **Local `.strm` Parsing & Origin-Path Watch Identity**:
   - Add `Sources/DonbyCore/StrmFileParser.swift` with a 64 KiB `FileHandle` size cap, UTF-8/UTF-16/GB18030/ISO-Latin1 decoding, `#EXTVLCOPT` + pipe-header parsing (pipe takes precedence), idempotent remote URL percent-normalization, relative/absolute/`file://` resolution, depth-3 chain cap, and canonical-path cycle detection.
   - Track `ResolvedPlaybackResource.localOriginFileURL` for local `.strm` files and launch direct/local sessions with an empty-host placeholder `EmbyServerConfig` + `"direct-"` `playSessionId` + `isDirectOrLocalPlaybackSession` guard so watch history, frame snapshots, and titles anchor on `local:<strmPath>` without posting synthetic UUID progress to `activeServer`.
   - Skip network frame extraction in `LocalFileThumbView` when a `.strm` resolves to a remote URL, using local sidecars (`<basename>-thumb.jpg`, `poster.jpg`, `folder.jpg`) or clean placeholders instead.

## Rejected Alternatives
- **Custom FFmpeg `--enable-libbluray` fork**: High maintenance and CI build-time cost, and still lacks custom-AVIO `bd_open_stream` integration over Donby's `DKStreamBridge`.
- **macOS `hdiutil attach` virtual mounts**: Local-only, slow, leaks mounted Finder volumes on crash, and incompatible with `.strm -> https://.../disc.iso` or Emby DirectPlay `.iso`.

## Consequences
- Both local and HTTP/Turbo `.iso` (Blu-ray & DVD), `BDMV`/`VIDEO_TS` folders, and `.strm -> local/HTTP .iso` play natively with chapters, duration, seeking, and local thumbnails.
- Local `.strm` playback resumes reliably across Folder Browser, Recent Files, and Watch Records without network thumbnail storms or spurious Emby progress sync.
