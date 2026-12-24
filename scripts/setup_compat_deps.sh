#!/bin/zsh
set -euo pipefail

# Provision an isolated, macOS 13+-compatible media dependency prefix
# (FFmpeg, libass, libudfread, libbluray) under ~/donby-deps-<arch> so local
# arm64/x86_64 release builds on macOS 26+/27+ hosts never pull host-versioned
# Homebrew dylibs (minos > 15 or /usr/lib/libhvf.dylib).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ARCH="${DONBY_ARCH:-$(uname -m)}"
DEPS_ROOT=""
REBUILD=0
CHECK_ONLY=0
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
        -h|--help)
            cat <<EOF
Usage: $0 [--arch arm64|x86_64] [--prefix <dir>] [--rebuild] [--check-only]

Creates and verifies an isolated macOS 13+-compatible media dependency prefix
using conda-forge prebuilt FFmpeg/libass plus macOS-13-targeted libudfread and
libbluray, exposing only the 8 media libraries under <prefix>/donby-prefix.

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
        ;;
    x86_64|x64)
        ARCH="x86_64"
        CONDA_SUBDIR="osx-64"
        ;;
    *)
        echo "ERROR: Unsupported architecture: ${ARCH} (expected arm64 or x86_64)" >&2
        exit 1
        ;;
esac

DEPS_ROOT="${DEPS_ROOT:-${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${ARCH}}}"
SWIFT_PREFIX="${DEPS_ROOT}/donby-prefix"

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

    [ -x "${root}/bin/cargo" ] && [ -x "${root}/bin/rustc" ] || return 1

    python3 -B - "$REPO_ROOT" "$root" "$ARCH" "$max_minos" <<'PY'
from collections import deque
import os
import subprocess
import sys

repo_root, deps_root, arch, max_minos = sys.argv[1:5]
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
    archs = subprocess.check_output(["lipo", "-archs", cur], text=True).split()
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

rust_target = "aarch64-apple-darwin" if arch == "arm64" else "x86_64-apple-darwin"
rlib_dir = os.path.join(deps_root, "lib", "rustlib", rust_target, "lib")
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

print(f"==> Verified {len(seen)} transitive {arch} dylibs (highest minos={highest}, rust libstd minos={std_minos}, <= macOS {max_minos}, zero Homebrew/libhvf refs).")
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

echo "==> [1/4] Downloading micromamba (${CONDA_SUBDIR})..."
curl -fsSL "https://micro.mamba.pm/api/micromamba/${CONDA_SUBDIR}/latest" \
    | tar -xj -C "${WORK_DIR}" bin/micromamba
MAMBA_BIN="${WORK_DIR}/bin/micromamba"

echo "==> [2/4] Installing conda-forge ${CONDA_SUBDIR} ffmpeg, libass, pkg-config, meson, ninja, rust..."
"${MAMBA_BIN}" create -y --no-rc --override-channels \
    -p "${DEPS_ROOT}" \
    --platform "${CONDA_SUBDIR}" \
    -c conda-forge \
    ffmpeg libass pkg-config meson ninja rust

echo "==> [3/4] Building macOS 13.0-targeted libudfread ${LIBUDFREAD_VER} & libbluray ${LIBBLURAY_VER} (${ARCH})..."
SRC_WORK="${WORK_DIR}/videolan-src"
mkdir -p "${SRC_WORK}"

(
    # Strictly exclude /opt/homebrew and /usr/local so meson/pkg-config never touch host Homebrew.
    export PATH="${DEPS_ROOT}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    export PKG_CONFIG_PATH="${DEPS_ROOT}/lib/pkgconfig"
    export PKG_CONFIG_LIBDIR="${DEPS_ROOT}/lib/pkgconfig"
    export CC="/usr/bin/clang"
    export CXX="/usr/bin/clang++"
    export MACOSX_DEPLOYMENT_TARGET="13.0"
    export CFLAGS="-arch ${ARCH} -mmacosx-version-min=13.0"
    export LDFLAGS="-arch ${ARCH} -mmacosx-version-min=13.0 -Wl,-headerpad_max_install_names"

    curl -fsSL "https://code.videolan.org/videolan/libudfread/-/archive/${LIBUDFREAD_VER}/libudfread-${LIBUDFREAD_VER}.tar.gz" \
        -o "${SRC_WORK}/libudfread.tar.gz"
    tar -xzf "${SRC_WORK}/libudfread.tar.gz" -C "${SRC_WORK}"
    meson setup "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build" "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}" \
        --prefix="${DEPS_ROOT}" --libdir=lib --buildtype=release -Ddefault_library=shared
    meson compile -C "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build"
    meson install -C "${SRC_WORK}/libudfread-${LIBUDFREAD_VER}/build"

    curl -fsSL "https://download.videolan.org/pub/videolan/libbluray/${LIBBLURAY_VER}/libbluray-${LIBBLURAY_VER}.tar.xz" \
        -o "${SRC_WORK}/libbluray.tar.xz"
    tar -xf "${SRC_WORK}/libbluray.tar.xz" -C "${SRC_WORK}"
    meson setup "${SRC_WORK}/libbluray-${LIBBLURAY_VER}/build" "${SRC_WORK}/libbluray-${LIBBLURAY_VER}" \
        --prefix="${DEPS_ROOT}" --libdir=lib --buildtype=release -Ddefault_library=shared \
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
