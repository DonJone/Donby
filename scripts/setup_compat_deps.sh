#!/bin/zsh
set -euo pipefail

# Provision an isolated, macOS 13+-compatible media dependency prefix
# (FFmpeg, libass, libudfread, libbluray) under ~/donby-deps-<arch> so local
# arm64/x86_64 release builds on macOS 26+/27+ hosts never pull host-versioned
# Homebrew dylibs (minos > 15 or /usr/lib/libhvf.dylib).
#
# Supports zero-Rosetta cross-provisioning (e.g. `--arch x86_64` on Apple Silicon):
# downloads host-native micromamba + meson/ninja/pkg-config, installs target
# conda-forge media dylibs, cross-compiles libudfread/libbluray with clang -arch,
# and installs noarch rust-std-<target> into the host compat Rust toolchain.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOST_ARCH="$(uname -m)"
ARCH="${DONBY_ARCH:-$HOST_ARCH}"
DEPS_ROOT=""
REBUILD=0
CHECK_ONLY=0
SKIP_RUST=0
LIBUDFREAD_VER="1.2.0"
LIBBLURAY_VER="1.5.0"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch)
            shift
            [ "$#" -gt 0 ] || { echo "ERROR: --arch requires a value (arm64 or x86_64)." >&2; exit 1; }
            ARCH="$1"
            ;;
        --prefix)
            shift
            [ "$#" -gt 0 ] || { echo "ERROR: --prefix requires a directory path." >&2; exit 1; }
            DEPS_ROOT="$1"
            ;;
        --rebuild)
            REBUILD=1
            ;;
        --check-only)
            CHECK_ONLY=1
            ;;
        --no-rust)
            SKIP_RUST=1
            ;;
        -h|--help)
            cat <<EOF
Usage: $0 [--arch arm64|x86_64] [--prefix <dir>] [--rebuild] [--check-only] [--no-rust]

Creates and verifies an isolated macOS 13+-compatible media dependency prefix
using conda-forge prebuilt FFmpeg/libass plus macOS-13-targeted libudfread and
libbluray, exposing only the 8 media libraries under <prefix>/donby-prefix.
On Apple Silicon, \`--arch x86_64\` cross-provisions with zero Rosetta emulation
and installs noarch \`rust-std-x86_64-apple-darwin\` into ~/donby-deps-arm64 (or
<prefix>/host-rust if no host compat prefix exists). Pass \`--no-rust\` (used by
CI with official rustup) to skip conda-forge Rust and keep build tools ephemeral.

Defaults:
  --arch   \${DONBY_ARCH:-\$(uname -m)} (current: ${ARCH})
  --prefix \${DONBY_COMPAT_DEPS_ROOT:-\$HOME/donby-deps-<arch>}
EOF
            exit 0
            ;;
        *)
            echo "ERROR: Unexpected argument: $1" >&2
            exit 1
            ;;
    esac
    shift
done

case "$ARCH" in
    arm64|aarch64)
        ARCH="arm64"
        CONDA_SUBDIR="osx-arm64"
        RUST_TARGET="aarch64-apple-darwin"
        ;;
    x86_64|x64)
        ARCH="x86_64"
        CONDA_SUBDIR="osx-64"
        RUST_TARGET="x86_64-apple-darwin"
        ;;
    *)
        echo "ERROR: Unsupported architecture: ${ARCH} (expected arm64 or x86_64)" >&2
        exit 1
        ;;
esac

case "$HOST_ARCH" in
    arm64|aarch64)
        HOST_ARCH="arm64"
        HOST_CONDA_SUBDIR="osx-arm64"
        ;;
    x86_64|x64)
        HOST_ARCH="x86_64"
        HOST_CONDA_SUBDIR="osx-64"
        ;;
    *)
        echo "ERROR: Unsupported host architecture: ${HOST_ARCH}" >&2
        exit 1
        ;;
esac

IS_CROSS=0
if [ "$ARCH" != "$HOST_ARCH" ]; then
    IS_CROSS=1
fi

DEPS_ROOT="${DEPS_ROOT:-${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${ARCH}}}"
SWIFT_PREFIX="${DEPS_ROOT}/donby-prefix"
HOST_COMPAT_ROOT="${DONBY_HOST_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${HOST_ARCH}}"

find_rust_root() {
    local root="$1"
    local cand=""
    for cand in "${root}" "${root}/host-rust" "${HOST_COMPAT_ROOT}"; do
        if [ -x "${cand}/bin/cargo" ] && [ -x "${cand}/bin/rustc" ] && \
           [ -d "${cand}/lib/rustlib/${RUST_TARGET}/lib" ]; then
            local rlibs=("${cand}/lib/rustlib/${RUST_TARGET}/lib"/libstd-*.rlib(N))
            if [ "${#rlibs[@]}" -gt 0 ]; then
                echo "${cand}"
                return 0
            fi
        fi
    done
    return 1
}

verify_prefix() {
    local root="$1"
    local swift_prefix="${root}/donby-prefix"
    local max_minos="${DONBY_MAX_DYLIB_MINOS:-15}"

    for h in \
        libavformat/avformat.h \
        libavcodec/avcodec.h \
        libavutil/avutil.h \
        libswresample/swresample.h \
        libswscale/swscale.h \
        ass/ass.h \
        libbluray/bluray.h \
        udfread/udfread.h; do
        [ -f "${swift_prefix}/include/${h}" ] || return 1
    done

    for l in avformat avcodec avutil swresample swscale ass bluray udfread; do
        [ -e "${swift_prefix}/lib/lib${l}.dylib" ] || return 1
    done

    local rust_root=""
    if [ "$SKIP_RUST" != "1" ]; then
        rust_root="$(find_rust_root "${root}")" || return 1
    fi

    python3 -B - "$REPO_ROOT" "$root" "$rust_root" "$ARCH" "$RUST_TARGET" "$max_minos" <<'PY'
from collections import deque
import os
import sys

repo_root, deps_root, rust_root, arch, rust_target, max_minos = sys.argv[1:7]
os.environ["DONBY_MAX_DYLIB_MINOS"] = max_minos
sys.path.insert(0, os.path.join(repo_root, "scripts"))
import bundle_dylibs  # noqa: E402

lib_dir = os.path.join(deps_root, "lib")
roots = [
    os.path.join(deps_root, "donby-prefix", "lib", f"lib{name}.dylib")
    for name in ("avformat", "avcodec", "avutil", "swresample", "swscale", "ass", "bluray", "udfread")
]

seen: set[str] = set()
queue: deque[str] = deque()
for p in roots:
    rp = os.path.realpath(p)
    if not os.path.isfile(rp):
        print(f"Missing real library: {p}", file=sys.stderr)
        sys.exit(1)
    if rp not in seen:
        seen.add(rp)
        queue.append(rp)

leaked: list[str] = []
bad_arch: list[str] = []
while queue:
    cur = queue.popleft()
    archs = bundle_dylibs.get_binary_archs(cur)
    if arch not in archs:
        bad_arch.append(f"{os.path.basename(cur)} ({','.join(archs)})")
    rpaths = bundle_dylibs.get_rpaths(cur)
    for dep in bundle_dylibs.get_dependencies(cur, is_dylib=True):
        if dep.startswith(("/opt/homebrew/", "/usr/local/")):
            leaked.append(f"{os.path.basename(cur)} -> {dep}")
            continue
        if bundle_dylibs.is_system_lib(dep):
            continue
        resolved = bundle_dylibs.resolve_dep_path(
            dep, cur, lib_dir, rpaths, fallback_lib_dirs=(lib_dir,)
        )
        if resolved.startswith(("/opt/homebrew/", "/usr/local/")):
            leaked.append(f"{os.path.basename(cur)} -> {resolved}")
            continue
        if resolved not in seen:
            seen.add(resolved)
            queue.append(resolved)

if bad_arch:
    print("Architecture mismatch:\n  " + "\n  ".join(bad_arch), file=sys.stderr)
    sys.exit(1)
if leaked:
    print("External Homebrew/local refs detected:\n  " + "\n  ".join(leaked), file=sys.stderr)
    sys.exit(1)

issues, highest = bundle_dylibs.check_dylib_compatibility(sorted(seen))
if issues:
    preview = "\n  ".join(issues[:15])
    print(f"Dylib compatibility check failed ({len(issues)} issue(s), highest minos={highest}):\n  {preview}", file=sys.stderr)
    sys.exit(1)

if rust_root:
    rlib_dir = os.path.join(rust_root, "lib", "rustlib", rust_target, "lib")
    rlibs = [
        os.path.join(rlib_dir, f)
        for f in os.listdir(rlib_dir)
        if f.startswith("libstd-") and f.endswith(".rlib")
    ] if os.path.isdir(rlib_dir) else []
    if not rlibs:
        print(f"Missing compat rust libstd for {rust_target} under {rlib_dir}", file=sys.stderr)
        sys.exit(1)
    std_minos = bundle_dylibs.get_minos_version(rlibs[0])
    if not std_minos or int(std_minos.split(".")[0]) > int(max_minos):
        print(f"Compat rust libstd minos={std_minos} exceeds macOS {max_minos}", file=sys.stderr)
        sys.exit(1)
    print(
        f"==> Verified {len(seen)} transitive {arch} dylibs "
        f"(highest minos={highest}, rust libstd minos={std_minos} via {rust_root}, "
        f"<= macOS {max_minos}, zero Homebrew/libhvf refs)."
    )
else:
    print(
        f"==> Verified {len(seen)} transitive {arch} dylibs "
        f"(highest minos={highest}, <= macOS {max_minos}, zero Homebrew/libhvf refs)."
    )
PY
}

refresh_swift_prefix() {
    local root="$1"
    local swift_prefix="${root}/donby-prefix"
    rm -rf "${swift_prefix}"
    mkdir -p "${swift_prefix}/include" "${swift_prefix}/lib"
    for d in libavformat libavcodec libavutil libswresample libswscale ass libbluray udfread; do
        ln -s "${root}/include/${d}" "${swift_prefix}/include/${d}"
    done
    for l in avformat avcodec avutil swresample swscale ass bluray udfread; do
        for f in "${root}/lib/lib${l}"*.dylib(N); do
            ln -s "${f}" "${swift_prefix}/lib/$(basename "${f}")"
        done
    done
}

if [ "$CHECK_ONLY" = "1" ]; then
    if verify_prefix "${DEPS_ROOT}"; then
        echo "DONBY_DEPS_PREFIX=${SWIFT_PREFIX}"
        exit 0
    fi
    exit 1
fi

if [ "$REBUILD" != "1" ] && [ -d "${DEPS_ROOT}" ]; then
    if verify_prefix "${DEPS_ROOT}" 2>/dev/null; then
        echo "==> Compat dependency prefix already valid (zero disk writes): ${SWIFT_PREFIX}"
        exit 0
    fi
    echo "==> Existing prefix at ${DEPS_ROOT} is incomplete or failed verification; rebuilding cleanly..."
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/donby-compat-deps.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

# Isolate micromamba cache inside WORK_DIR so no package tarballs persist on SSD.
export MAMBA_ROOT_PREFIX="${WORK_DIR}/mamba-root"
mkdir -p "${MAMBA_ROOT_PREFIX}"

rm -rf "${DEPS_ROOT}"
mkdir -p "$(dirname "${DEPS_ROOT}")"

echo "==> [1/4] Downloading host-native micromamba (${HOST_CONDA_SUBDIR})..."
curl -fsSL "https://micro.mamba.pm/api/micromamba/${HOST_CONDA_SUBDIR}/latest" \
    | tar -xj -C "${WORK_DIR}" bin/micromamba
MAMBA_BIN="${WORK_DIR}/bin/micromamba"

if [ "$IS_CROSS" = "0" ] && [ "$SKIP_RUST" != "1" ]; then
    echo "==> [2/4] Installing conda-forge ${CONDA_SUBDIR} ffmpeg, libass, pkg-config, meson, ninja, rust..."
    "${MAMBA_BIN}" create -y --no-rc --override-channels \
        -p "${DEPS_ROOT}" \
        --platform "${CONDA_SUBDIR}" \
        -c conda-forge \
        ffmpeg libass pkg-config meson ninja rust
    BUILD_TOOLS_BIN="${DEPS_ROOT}/bin"
else
    if [ "$IS_CROSS" = "1" ]; then
        echo "==> [2/4] Cross-provisioning conda-forge ${CONDA_SUBDIR} ffmpeg & libass (zero Rosetta)..."
    else
        echo "==> [2/4] Installing conda-forge ${CONDA_SUBDIR} ffmpeg & libass (skipping conda rust)..."
    fi
    "${MAMBA_BIN}" create -y --no-rc --override-channels \
        -p "${DEPS_ROOT}" \
        --platform "${CONDA_SUBDIR}" \
        -c conda-forge \
        ffmpeg libass

    HOST_TOOLS="${WORK_DIR}/host-tools"
    echo "==>       Installing ephemeral host-native (${HOST_CONDA_SUBDIR}) meson, ninja, pkg-config..."
    "${MAMBA_BIN}" create -y --no-rc --override-channels \
        -p "${HOST_TOOLS}" \
        --platform "${HOST_CONDA_SUBDIR}" \
        -c conda-forge \
        pkg-config meson ninja
    BUILD_TOOLS_BIN="${HOST_TOOLS}/bin"

    if [ "$SKIP_RUST" = "1" ]; then
        echo "==>       Skipping conda-forge Rust installation (--no-rust)."
    elif [ -x "${HOST_COMPAT_ROOT}/bin/rustc" ] && [ -x "${HOST_COMPAT_ROOT}/bin/cargo" ]; then
        HOST_RUSTC_VER="$("${HOST_COMPAT_ROOT}/bin/rustc" --version | awk '{print $2}')"
        EXISTING_RLIBS=("${HOST_COMPAT_ROOT}/lib/rustlib/${RUST_TARGET}/lib"/libstd-*.rlib(N))
        if [ "${#EXISTING_RLIBS[@]}" -eq 0 ]; then
            echo "==>       Installing noarch rust-std-${RUST_TARGET}==${HOST_RUSTC_VER} into ${HOST_COMPAT_ROOT}..."
            "${MAMBA_BIN}" install -y --no-rc --override-channels --freeze-installed \
                -p "${HOST_COMPAT_ROOT}" \
                --platform "${HOST_CONDA_SUBDIR}" \
                -c conda-forge \
                "rust-std-${RUST_TARGET}==${HOST_RUSTC_VER}"
        else
            echo "==>       Reusing existing rust-std-${RUST_TARGET} in ${HOST_COMPAT_ROOT} (${HOST_RUSTC_VER})."
        fi
    else
        echo "==>       Installing standalone host-native rust + rust-std-${RUST_TARGET} into ${DEPS_ROOT}/host-rust..."
        "${MAMBA_BIN}" create -y --no-rc --override-channels \
            -p "${DEPS_ROOT}/host-rust" \
            --platform "${HOST_CONDA_SUBDIR}" \
            -c conda-forge \
            rust "rust-std-${RUST_TARGET}"
    fi
fi

echo "==> [3/4] Building macOS 13.0-targeted libudfread ${LIBUDFREAD_VER} & libbluray ${LIBBLURAY_VER} (${ARCH})..."
SRC_WORK="${WORK_DIR}/videolan-src"
mkdir -p "${SRC_WORK}"

(
    # Strictly exclude /opt/homebrew and /usr/local so meson/pkg-config never touch host Homebrew.
    export PATH="${BUILD_TOOLS_BIN}:/usr/bin:/bin:/usr/sbin:/sbin"
    export PKG_CONFIG_PATH="${DEPS_ROOT}/lib/pkgconfig"
    export PKG_CONFIG_LIBDIR="${DEPS_ROOT}/lib/pkgconfig"
    export MACOSX_DEPLOYMENT_TARGET="13.0"

    MESON_CROSS_ARGS=()
    if [ "$IS_CROSS" = "1" ]; then
        CROSS_FILE="${SRC_WORK}/macos-${ARCH}.cross"
        cat > "${CROSS_FILE}" <<CROSS
[binaries]
c = ['/usr/bin/clang', '-arch', '${ARCH}', '-mmacosx-version-min=13.0']
cpp = ['/usr/bin/clang++', '-arch', '${ARCH}', '-mmacosx-version-min=13.0']
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
pkg-config = '${BUILD_TOOLS_BIN}/pkg-config'

[built-in options]
c_link_args = ['-arch', '${ARCH}', '-mmacosx-version-min=13.0', '-Wl,-headerpad_max_install_names']
cpp_link_args = ['-arch', '${ARCH}', '-mmacosx-version-min=13.0', '-Wl,-headerpad_max_install_names']

[host_machine]
system = 'darwin'
cpu_family = '${ARCH}'
cpu = '${ARCH}'
endian = 'little'
CROSS
        MESON_CROSS_ARGS=(--cross-file "${CROSS_FILE}")
    else
        export CC="/usr/bin/clang"
        export CXX="/usr/bin/clang++"
        export CFLAGS="-arch ${ARCH} -mmacosx-version-min=13.0"
        export LDFLAGS="-arch ${ARCH} -mmacosx-version-min=13.0 -Wl,-headerpad_max_install_names"
    fi

    curl -fsSL "https://code.videolan.org/videolan/libudfread/-/archive/${LIBUDFREAD_VER}/libudfread-${LIBUDFREAD_VER}.tar.gz" \
        -o "${SRC_WORK}/libudfread.tar.gz"
    tar -xzf "${SRC_WORK}/libudfread.tar.gz" -C "${SRC_WORK}"
    meson setup "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build" "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}" \
        "${MESON_CROSS_ARGS[@]}" --prefix="${DEPS_ROOT}" --libdir=lib --buildtype=release -Ddefault_library=shared
    meson compile -C "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build"
    meson install -C "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build"

    curl -fsSL "https://download.videolan.org/pub/videolan/libbluray/${LIBBLURAY_VER}/libbluray-${LIBBLURAY_VER}.tar.xz" \
        -o "${SRC_WORK}/libbluray.tar.xz"
    tar -xf "${SRC_WORK}/libbluray.tar.xz" -C "${SRC_WORK}"
    meson setup "${SRC_WORK}/libbluray-${LIBBLURAY_VER}/build" "${SRC_WORK}/libbluray-${LIBBLURAY_VER}" \
        "${MESON_CROSS_ARGS[@]}" --prefix="${DEPS_ROOT}" --libdir=lib --buildtype=release -Ddefault_library=shared \
        -Denable_tools=false -Denable_examples=false -Denable_docs=false -Dbdj_jar=disabled \
        -Dembed_udfread=false -Dfreetype=disabled -Dfontconfig=disabled -Dlibxml2=disabled
    meson compile -C "${SRC_WORK}/libbluray-${LIBBLURAY_VER}/build"
    meson install -C "${SRC_WORK}/libbluray-${LIBBLURAY_VER}/build"
)

echo "==> [4/4] Finalizing isolated SwiftPM prefix and running Mach-O compatibility verification..."
refresh_swift_prefix "${DEPS_ROOT}"
verify_prefix "${DEPS_ROOT}"

echo "==> Compat dependency prefix ready ($(du -sh "${DEPS_ROOT}" | awk '{print $1}')):"
echo "    DONBY_DEPS_PREFIX=${SWIFT_PREFIX}"
