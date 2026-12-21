# ADR-008: Windows Port — Kernel Platform Abstraction Layer (PAL)

## Status
Proposed

## Context
Donby is today a macOS-only native 4K HDR media player (SwiftUI/AppKit UI, Metal EDR renderer, Rust + C11 playback kernel). A Windows port has been requested. A repository-wide scan (`KernelRust/src` 15,107 LOC; `Sources/DonbyKernelC` ~11,700 LOC across `dk_ffi_*.c`; `Sources/DonbyMetalRenderer` 2,929 LOC; Swift UI 91 files / ~48,800 LOC) shows the platform-specific surface inside the kernel is concentrated in a small number of places:

- Video frame handles and hardware decode (`CVPixelBufferRef` / VideoToolbox <-> Windows `ID3D11Texture2D` / D3D11VA)
- Thumbnail image handles (`CGImageRef` <-> a native BGRA buffer)
- Audio output (`AudioQueue` <-> WASAPI)
- Sparse-file cache I/O for `media.bin` (`SEEK_DATA`/`SEEK_HOLE` <-> `FSCTL_QUERY_ALLOCATED_RANGES` / `FSCTL_SET_SPARSE`)
- System memory query (`sysctlbyname` <-> `GlobalMemoryStatusEx`)
- TLS CA bundle resolution and environment setup
- Default CJK subtitle font and text case transform (`PingFang SC`/`CFStringTransform` <-> `Microsoft YaHei`/`LCMapStringEx`)
- POSIX C runtime calls with no MSVC equivalent (`dirent`, `strcasecmp`, `pthread_mutex_t`, `pthread_once_t`, `stat`, `malloc_zone_pressure_relief`)
- Local-path classification

The rest of the Rust kernel (demux, A/V sync, subtitle engine, 2A scheduling, slab cache) is platform-agnostic; platform types only pass through as opaque `*mut c_void` aliases. The much larger remaining cost of a full Windows port sits outside the kernel, in the Metal renderer and the SwiftUI/AppKit UI layer. This ADR covers only the kernel-side Platform Abstraction Layer (PAL) described below; the renderer/UI-layer port is intentionally not decided here (see "Non-Goals"), even though this filename anticipates that future work existing as its own ADR.

## Decision

### 1. Confinement Rule
All `cfg(target_os)` / `cfg(unix)` / `cfg(windows)` branching on the Rust side stays confined to `KernelRust/src/platform/` (`mod.rs` dispatches to `unix.rs` or `windows.rs`). All `__APPLE__` / `_WIN32` branching on the C side stays confined to `Sources/DonbyKernelC/platform/` (`dk_compat.h` today; `platform/apple/*.c` and `platform/windows/*.c` once those backends gain real implementations). No other file in either tree may contain this kind of conditional compilation — the same isolation discipline already applied to `DonbyUHDModule`.

### 2. Public ABI Freeze
`Sources/DonbyKernelC/include/donby_kernel.h` keeps its macOS binary layout unchanged; Swift call sites require zero changes from this work. Windows-only entry points (frame/image descriptor accessors, D3D11 device handoff) are additive and excluded from the Apple build.

### 3. Rust-side PAL (`crate::platform`)
Synchronous, no/low-allocation interface, implemented once per platform in `unix.rs` / `windows.rs`:

```rust
pub struct SparseFile { /* File + backend state */ }
impl SparseFile {
    pub fn open_or_create(path: &Path) -> io::Result<Self>;         // Windows: also calls FSCTL_SET_SPARSE
    pub fn read_at(&self, buf: &mut [u8], off: u64) -> io::Result<usize>;
    pub fn write_at(&self, buf: &[u8], off: u64) -> io::Result<usize>;
    pub fn set_len(&self, len: u64) -> io::Result<()>;
    pub fn is_range_allocated(&self, file_size: u64, off: u64, len: u64) -> Option<bool>;
    pub fn allocated_extents(&self, logical_size: u64) -> Option<Vec<(u64, u64)>>;
    pub fn file(&self) -> &File;
}
// None means the filesystem can't answer the query (exFAT/FAT32/network share);
// callers fall back to trusting the on-disk bitmap only.

pub fn physical_memory_bytes() -> Option<u64>;
pub fn is_local_path(s: &str) -> bool;                     // unix: leading '/'; Windows: drive letter, UNC, long-path prefix
pub fn ca_bundle_candidates() -> &'static [&'static str]; // Windows: empty when FFmpeg is built against schannel
pub fn set_process_env(key: &str, val: &str) -> bool;      // must be called before spawning other threads
pub fn default_cjk_font() -> &'static str;                 // "PingFang SC" / "Microsoft YaHei"
```

`net/mod.rs`, `disk_store.rs`, `disk_reconcile.rs`, `tls.rs`, `subtitle/*.rs`, and `lifecycle.rs` call through this module instead of the OS APIs directly.

### 4. C-side PAL (`dk_plat_*`)

#### 4.1 Frame handles
`DKNativeFrameRef` / `DKNativeImageRef` replace `CVPixelBufferRef` / `CGImageRef` in the public header, aliased to the existing CoreVideo/CoreGraphics types on Apple (`donby_kernel.h` byte-for-byte unchanged there) and to opaque `struct DKFrame*` / `struct DKImage*` elsewhere. `dk_frame_get_desc`/`dk_image_get_desc` expose a versioned descriptor (`struct_size` first field) so callers can read either a D3D11 texture handle + array slice or a CPU NV12/P010/BGRA plane set.

#### 4.2 Hardware decode backend
`dk_plat_hw_device_type`, `dk_plat_hw_pix_fmt`, `dk_plat_hw_device_create`, `dk_plat_frame_from_hw`, `dk_plat_frame_from_sw` move the VideoToolbox-specific logic in `dk_ffi_video.c` (`get_format`, device creation, the hw/sw frame branches in `process_video_frame`) behind a backend-neutral call. The `CVPixelBufferPool` buffer-pool logic moves to `platform/apple/`.

##### 4.2.1 Frame budget
D3D11VA's decode-surface pool is fixed-size, unlike VideoToolbox's on-demand `CVPixelBufferPool`. Opening a decoder must set `extra_hw_frames` from the *same* formula used for `player.rs`'s `max_video_frames()` (3 frames at >=1440p, 5 below), plus the kernel's own `last_frame`, plus however many frames the Windows renderer commits to holding onto at once (target: 0-1, by copying the frame to a renderer-owned texture via `CopySubresourceRegion` immediately on receipt, then releasing the `DKFrame`). This calculation must live in one shared function, not be duplicated at each call site.

#### 4.3 Color uniforms
`dk_ffi_video.c`'s HDR color-uniform derivation (today keyed off the pixel buffer's format and the `kCVImageBufferTransferFunctionKey` attachment) is refactored to derive PQ/HLG/color-range/bit-depth from `AVFrame`'s `color_trc`/`color_range`/`color_primaries`/`format` fields instead, so one implementation serves both platforms. This is a pure refactor and can land on macOS alone first, verified bit-for-bit against HDR10/HLG/Dolby Vision samples before any Windows code depends on it.

#### 4.4 Audio output
`dk_shim_aq_*` is renamed to the already-neutral `dk_plat_audio_*` (create/prime_and_start/start/pause/stop_reset/reset/dispose/set_rate/set_volume/current_sample_time); call order and `fill`-callback semantics are unchanged. Return codes become "0 = success, non-zero = platform error code" instead of a bare `OSStatus`.

##### 4.4.1 Master clock semantics
The PAL contract for `dk_plat_audio_current_sample_time` is fixed as: *content sample count played since start, at 48 kHz, including samples substituted for underrun*. The Rust-side clock math in `audio.rs` does not change. A WASAPI backend at `rate != 1` needs a time-stretcher ahead of `GetBuffer` (FFmpeg `libavfilter` `atempo`, or a hand-written WSOLA as a zero-dependency fallback) and must map device-frame position to content-sample position through a small ring buffer of (cumulative device frames, cumulative content samples) pairs recorded at each `ReleaseBuffer`, rather than approximating with `consumed - padding * rate` — the latter jumps at rate changes.

#### 4.5 TLS
`dk_net_init_tls_ca` becomes a no-op returning success when `ca_bundle_candidates()` is empty (Windows FFmpeg built against schannel, using the OS certificate store). If an OpenSSL-based FFmpeg build is used instead, a bundled `cacert.pem` is added as the first Windows candidate. The open-failure classifier gains schannel-specific failure-text matches once real failure logs are available.

#### 4.6 Text transform & fonts
`dk_plat_text_transform(mode, src, dst, cap)` wraps `CFStringTransform` on Apple and `LCMapStringEx` on Windows for Han simplified/traditional conversion; outputs are expected to match but must be checked against the existing subtitle sample set. `default_cjk_font()` supplies the literal used at the 7 current `PingFang SC` call sites (including the 3 ASS Style header strings); libass on Windows is built with the DirectWrite font provider.

#### 4.7 C runtime compatibility layer (`dk_compat.h`)
`Sources/DonbyKernelC/platform/dk_compat.h` is the single header providing the small set of platform-neutral C primitives the shared disc/thumbnail/shim code needs in place of POSIX calls with no MSVC equivalent:

- `dk_plat_mutex_t` / `dk_plat_mutex_init/lock/unlock/destroy` — `pthread_mutex_t` <-> `SRWLOCK`
- `dk_plat_once_t` / `dk_plat_once` — `pthread_once` <-> `InitOnceExecuteOnce`
- `dk_plat_strcasecmp` / `dk_plat_strncasecmp` — `strcasecmp`/`strncasecmp` <-> `_stricmp`/`_strnicmp`
- `dk_plat_dir_find_ci` — case-insensitive direct-child lookup, matching `dk_ffi_disc.c`'s `dk_disc_find_child_dir_ci`: a name match that is not also a directory (checked via `S_ISDIR` on Apple, `FILE_ATTRIBUTE_DIRECTORY` on Windows) must not be accepted — a stray regular file named `BDMV` or `VIDEO_TS` must not be misclassified as the disc directory
- `dk_plat_dir_iter_t` / `dk_plat_dir_iter_open/next/close` — full-directory enumeration, matching `dk_ffi_disc_dvd.c`'s `VIDEO_TS` VOB scan
- `dk_plat_is_regular_file` — `stat`+`S_ISREG` <-> `_wstat64`
- `dk_plat_trim_heap` — `malloc_zone_pressure_relief` <-> `HeapCompact`

On Apple, every one of these maps directly onto the existing POSIX call with zero behavior change. On Windows, UTF-8 path arguments are converted to UTF-16 before calling `FindFirstFileW`/`_wstat64` so non-ASCII (e.g. CJK) paths behave correctly, and every fixed-size `_snwprintf`-style formatting call must guarantee NUL-termination on truncation (`_snwprintf_s(..., _TRUNCATE)` or an explicit return-value check), since a silently un-terminated wide buffer is undefined behavior for every subsequent wide-string call. This header is not wired into any existing call site yet — migrating `dk_ffi_disc.c`, `dk_ffi_disc_dvd.c`, `dk_ffi_shim.c`, and `dk_ffi_thumbnail.c` onto it is a separate, later change, and only after that migration lands does this header enter any build target.

#### 4.8 Build
The Rust kernel cross-compiles with `--target x86_64-pc-windows-msvc` (then `aarch64-pc-windows-msvc`) to `donby_kernel_rs.lib`, with no new crate dependencies. `DonbyKernelC` is built with CMake + clang-cl and linked with the Rust static lib and the FFmpeg/libass/libbluray import libraries into `donby_kernel.dll`, exporting `dk_*` via a `.def` file — SwiftPM is not used on Windows. FFmpeg is built with d3d11va, schannel, libass (DirectWrite), libbluray and libudfread. `build_kernel.sh` (macOS/zsh) is untouched; a separate `build_kernel.ps1` (or an MSYS bash script) is added for Windows.

### 5. Invariants Carried Over
| Existing invariant | Windows equivalent |
| :--- | :--- |
| `CVDisplayLink` callback never starts audio | Windows presentation thread never starts audio |
| `audio_queue_starting` serialization | WASAPI `Stop`/`Reset`/`Release` spin-wait the same way |
| Lock partial order | Unchanged; WASAPI render thread only touches `audio_buffers`-related locks, after `audio_codec_mtx` |
| PGS/DVD fast-probe bypass | Unchanged |
| URL redaction in logs | Unchanged; Windows local paths must also redact the user-name path segment |

## Non-Goals (Not in Scope for This ADR)
- The Metal renderer (`DonbyMetalRenderer`, 2,929 LOC) and the SwiftUI/AppKit UI layer (91 files, ~48,800 LOC) — by far the larger remaining Windows-port cost — are tracked separately, not decided by this ADR.
- WASAPI device-change handling (`IMMNotificationClient`, `AUDCLNT_E_DEVICE_INVALIDATED` recovery) is Windows-only state machinery to be designed and tested during the P2 implementation step, beyond the clock contract fixed in §4.4.1.
- Real D3D11VA / WASAPI backend implementations: everything under `platform/windows.rs` and the Windows branch of `dk_compat.h` is scaffolding only, not yet wired into any build target, until the staged rollout in "Implementation Order" below completes each step.
- `aarch64-pc-windows-msvc` target.

## Rejected Alternatives
- **Third-party cross-platform abstraction crates** (e.g. a generic VFS or audio crate): rejected in favor of staying zero-dependency — the actual platform surface (a dozen functions) is small enough to hand-write with `extern "system"` declarations.
- **Changing the public C ABI's pixel/image types outright**: rejected because it would force a simultaneous Swift-side change and lose the "macOS behavior and binary layout provably unchanged" property this port depends on for regression confidence; aliasing behind `DKNativeFrameRef`/`DKNativeImageRef` keeps the Apple build byte-for-byte identical.
- **Emulating the full `dirent`/POSIX surface on Windows**: rejected in favor of the two narrow `dk_plat_dir_find_ci` / `dk_plat_dir_iter_*` entry points that match the two actual call patterns in `dk_ffi_disc.c` / `dk_ffi_disc_dvd.c`; a general dirent emulation is both more code and a larger UTF-16-conversion attack surface.

## Implementation Order
Each step lands as its own commit per `AGENTS.md`.

1. **P0 (in progress)** — Extract today's macOS-only platform code behind the PAL on macOS, with no behavior change: `crate::platform` (Rust), `dk_compat.h` (C, unwired), `dk_shim_*` -> `dk_plat_*` renames. Verified by `./scripts/dev.sh test`, a `DONBY_PURE=1` build, and a real-server playback smoke test.
2. **P1** — `cargo check --target x86_64-pc-windows-msvc` passes; the Windows C backend starts with silent audio output and software-only decode; a CLI harness opens/decodes/seeks and prints timestamps.
3. **P2** — WASAPI audio with `atempo` rate-stretching, NTFS sparse `media.bin`, schannel TLS, D3D11VA hardware decode.

## Consequences
- A single, reviewable boundary (`platform/` on both sides) carries all OS-conditional code; every other kernel file stays platform-agnostic, matching the extension-isolation discipline already used for `DonbyUHDModule`.
- macOS behavior, the public C ABI, and binary layout are unchanged by this work; Swift call sites require no changes.
- The Windows-specific renderer and UI layer remain unscoped by this ADR and need their own design work before the kernel PAL becomes useful end-to-end.
