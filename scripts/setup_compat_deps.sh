#!/bin/zsh
set -euo pipefail

# Provision an isolated, macOS 13.0+-compatible, pure-LGPLv3 media dependency
# prefix (FFmpeg, libass, libudfread, libbluray) under ~/donby-deps-<arch> from
# prebuilt DonJone/donby-deps GitHub Releases (SHA-256 verified), eliminating
# GPLv3 conda-forge dependencies and host Homebrew / macOS 26+ libhvf.dylib leaks.
#
# When --no-rust is omitted on local hosts, also provisions or reuses a compact
# macOS-13-compatible Rust toolchain under ~/donby-deps-<host_arch>/host-rust
# (with noarch rust-std-x86_64-apple-darwin for zero-Rosetta cross-arch builds).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOST_ARCH="$(uname -m)"
ARCH="${DONBY_ARCH:-$HOST_ARCH}"
DEPS_ROOT=""
REBUILD=0
CHECK_ONLY=0
SKIP_RUST=0

DONBY_DEPS_REPO="${DONBY_DEPS_REPO:-DonJone/donby-deps}"
DONBY_DEPS_VERSION="${DONBY_DEPS_VERSION:-2026.12.27-ffmpeg9.1}"
DONBY_DEPS_SHA256_ARM64="db101f448645b557d86ee8481220eb8c8aec59663bdfe2f54ce4f59d835694ca"
DONBY_DEPS_SHA256_X86_64="0d217d438aa8df5f8343b012c4518a220aa61dad75db745495b9547a91e105f9"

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

Downloads and verifies the isolated macOS 13.0+ pure-LGPLv3 media dependency
prefix from https://github.com/${DONBY_DEPS_REPO}/releases/tag/v${DONBY_DEPS_VERSION},
exposing the 8 media libraries under <prefix>/donby-prefix (zero GPL, zero
Homebrew, zero macOS 26+ libhvf.dylib).
Pass \`--no-rust\` (used by CI with official rustup) to skip local compat Rust setup.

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
        RUST_TARGET="aarch64-apple-darwin"
        EXPECTED_SHA256="${DONBY_DEPS_SHA256_ARM64}"
        ;;
    x86_64|x64)
        ARCH="x86_64"
        RUST_TARGET="x86_64-apple-darwin"
        EXPECTED_SHA256="${DONBY_DEPS_SHA256_X86_64}"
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
validate_deps_root_path() {
    local raw_root="$1"
    if [ -z "$raw_root" ]; then
        echo "ERROR: Dependency root path must not be empty." >&2
        exit 1
    fi
    if [ -L "$raw_root" ]; then
        echo "ERROR: Dependency root path must not be a symlink: ${raw_root}" >&2
        exit 1
    fi
    local resolved=""
    resolved="$(python3 -B - "$raw_root" "$REPO_ROOT" "${HOME:-}" <<'PY'
import os
import sys

raw_root, repo_root, home = sys.argv[1:4]
norm_root = os.path.realpath(os.path.abspath(raw_root))
norm_repo = os.path.realpath(os.path.abspath(repo_root))
norm_home = os.path.realpath(os.path.abspath(home)) if home else ""

forbidden = {
    "/",
    "/Applications",
    "/System",
    "/Library",
    "/Users",
    "/bin",
    "/sbin",
    "/usr",
    "/etc",
    "/var",
    "/tmp",
    "/private",
    "/private/tmp",
    "/private/var",
    "/opt",
}
if norm_root in forbidden:
    print(f"ERROR: Refusing unsafe dependency root directory: {norm_root}", file=sys.stderr)
    sys.exit(1)
if norm_home and norm_root == norm_home:
    print(f"ERROR: Refusing home directory as dependency root: {norm_root}", file=sys.stderr)
    sys.exit(1)
if norm_root == norm_repo or norm_repo.startswith(norm_root.rstrip("/") + "/"):
    print(f"ERROR: Refusing repository root or ancestor as dependency root: {norm_root}", file=sys.stderr)
    sys.exit(1)
print(norm_root)
PY
)" || exit 1
    DEPS_ROOT="$resolved"
}

validate_existing_deps_root_ownership() {
    local root="$1"
    [ -e "$root" ] || return 0
    if [ -L "$root" ] || [ ! -d "$root" ]; then
        echo "ERROR: Dependency root exists and is not a regular directory: ${root}" >&2
        exit 1
    fi
    local entries=("${root}"/*(ND))
    if [ "${#entries[@]}" -eq 0 ]; then
        return 0
    fi
    local marker="${root}/.donby-deps-version"
    if [ ! -f "$marker" ] || [ -L "$marker" ]; then
        echo "ERROR: Refusing to modify non-empty unowned directory (missing regular .donby-deps-version marker): ${root}" >&2
        exit 1
    fi
}

validate_deps_root_path "$DEPS_ROOT"
SWIFT_PREFIX="${DEPS_ROOT}/donby-prefix"
HOST_COMPAT_ROOT="${DONBY_HOST_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${HOST_ARCH}}"
EXPECTED_STAMP="${DONBY_DEPS_VERSION}:${ARCH}:${EXPECTED_SHA256}"

find_rust_root() {
    local root="$1"
    local cand=""
    for cand in "${root}/host-rust" "${root}" "${HOST_COMPAT_ROOT}/host-rust" "${HOST_COMPAT_ROOT}"; do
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

    [ -f "${root}/.donby-deps-version" ] || return 1
    [ "$(cat "${root}/.donby-deps-version")" = "${EXPECTED_STAMP}" ] || return 1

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
forbidden_gpl: list[str] = []
while queue:
    cur = queue.popleft()
    base = os.path.basename(cur)
    if base.startswith(("libx264", "libx265")):
        forbidden_gpl.append(base)
    archs = bundle_dylibs.get_binary_archs(cur)
    if arch not in archs:
        bad_arch.append(f"{base} ({','.join(archs)})")
    rpaths = bundle_dylibs.get_rpaths(cur)
    for dep in bundle_dylibs.get_dependencies(cur, is_dylib=True):
        if dep.startswith(("/opt/homebrew/", "/usr/local/")):
            leaked.append(f"{base} -> {dep}")
            continue
        if bundle_dylibs.is_system_lib(dep):
            continue
        resolved = bundle_dylibs.resolve_dep_path(
            dep, cur, lib_dir, rpaths, fallback_lib_dirs=(lib_dir,)
        )
        if resolved.startswith(("/opt/homebrew/", "/usr/local/")):
            leaked.append(f"{base} -> {resolved}")
            continue
        if resolved not in seen:
            seen.add(resolved)
            queue.append(resolved)

if forbidden_gpl:
    print("Forbidden GPL libraries detected:\n  " + "\n  ".join(forbidden_gpl), file=sys.stderr)
    sys.exit(1)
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
        f"==> Verified {len(seen)} transitive {arch} LGPLv3 dylibs "
        f"(highest minos={highest}, rust libstd minos={std_minos} via {rust_root}, "
        f"<= macOS {max_minos}, zero GPL/Homebrew/libhvf refs)."
    )
else:
    print(
        f"==> Verified {len(seen)} transitive {arch} LGPLv3 dylibs "
        f"(highest minos={highest}, <= macOS {max_minos}, zero GPL/Homebrew/libhvf refs)."
    )
PY
}

ensure_local_compat_rust() {
    local rust_dest="${HOST_COMPAT_ROOT}/host-rust"
    if [ "${DEPS_ROOT}" != "${HOST_COMPAT_ROOT}" ] && [ ! -d "${HOST_COMPAT_ROOT}" ]; then
        rust_dest="${DEPS_ROOT}/host-rust"
    fi

    if find_rust_root "${DEPS_ROOT}" >/dev/null 2>&1; then
        local found_rust
        found_rust="$(find_rust_root "${DEPS_ROOT}")"
        if [ "${found_rust}" != "${DEPS_ROOT}/host-rust" ] && [ "${found_rust}" != "${DEPS_ROOT}" ]; then
            ln -sfn "${found_rust}" "${DEPS_ROOT}/host-rust"
        fi
        echo "==> Reusing verified compat Rust toolchain at ${found_rust} (${RUST_TARGET})."
        return 0
    fi

    echo "==> Provisioning isolated macOS-compatible Rust toolchain into ${rust_dest}..."
    local mamba_work="${WORK_DIR}/mamba"
    mkdir -p "${mamba_work}/root"
    export MAMBA_ROOT_PREFIX="${mamba_work}/root"
    curl -fsSL "https://micro.mamba.pm/api/micromamba/${HOST_CONDA_SUBDIR}/latest" \
        | tar -xj -C "${mamba_work}" bin/micromamba
    local mamba_bin="${mamba_work}/bin/micromamba"

    if [ -x "${rust_dest}/bin/rustc" ] && [ -x "${rust_dest}/bin/cargo" ]; then
        local rustc_ver
        rustc_ver="$("${rust_dest}/bin/rustc" --version | awk '{print $2}')"
        echo "==> Adding noarch rust-std-${RUST_TARGET}==${rustc_ver} to ${rust_dest}..."
        "${mamba_bin}" install -y --no-rc --override-channels --freeze-installed \
            -p "${rust_dest}" \
            --platform "${HOST_CONDA_SUBDIR}" \
            -c conda-forge \
            "rust-std-${RUST_TARGET}==${rustc_ver}"
    else
        mkdir -p "$(dirname "${rust_dest}")"
        if [ "$IS_CROSS" = "1" ]; then
            "${mamba_bin}" create -y --no-rc --override-channels \
                -p "${rust_dest}" \
                --platform "${HOST_CONDA_SUBDIR}" \
                -c conda-forge \
                rust "rust-std-${RUST_TARGET}"
        else
            "${mamba_bin}" create -y --no-rc --override-channels \
                -p "${rust_dest}" \
                --platform "${HOST_CONDA_SUBDIR}" \
                -c conda-forge \
                rust
        fi
    fi

    if [ "${rust_dest}" != "${DEPS_ROOT}/host-rust" ]; then
        ln -sfn "${rust_dest}" "${DEPS_ROOT}/host-rust"
    fi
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
    echo "==> Existing prefix at ${DEPS_ROOT} is outdated or failed verification; updating cleanly..."
fi

# Enforce directory ownership before downloading or modifying DEPS_ROOT (even on --rebuild).
validate_existing_deps_root_ownership "${DEPS_ROOT}"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/donby-compat-deps.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

ARCHIVE_NAME="donby-deps-${DONBY_DEPS_VERSION}-macos-${ARCH}.tar.xz"
ARCHIVE_URL="https://github.com/${DONBY_DEPS_REPO}/releases/download/v${DONBY_DEPS_VERSION}/${ARCHIVE_NAME}"
ARCHIVE_PATH="${WORK_DIR}/${ARCHIVE_NAME}"

echo "==> [1/3] Downloading pure-LGPLv3 ${ARCHIVE_NAME}..."
curl -fsSL --retry 3 --retry-delay 2 "${ARCHIVE_URL}" -o "${ARCHIVE_PATH}"

ACTUAL_SHA256="$(shasum -a 256 "${ARCHIVE_PATH}" | awk '{print $1}')"
if [ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]; then
    echo "ERROR: SHA-256 mismatch for ${ARCHIVE_NAME}!" >&2
    echo "  expected: ${EXPECTED_SHA256}" >&2
    echo "  actual:   ${ACTUAL_SHA256}" >&2
    exit 1
fi
echo "==>       SHA-256 verified (${ACTUAL_SHA256})."

# Re-check ownership immediately before mutating DEPS_ROOT, and never rm -rf DEPS_ROOT itself.
validate_existing_deps_root_ownership "${DEPS_ROOT}"
mkdir -p "${DEPS_ROOT}"

EXTRACT_DIR="${WORK_DIR}/extracted"
mkdir -p "${EXTRACT_DIR}"
echo "==> [2/3] Extracting ${ARCHIVE_NAME} into staging directory..."
tar -xf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"

# Replace only managed entries inside DEPS_ROOT while preserving host-rust in place.
for existing_entry in "${DEPS_ROOT}"/*(ND); do
    base_name="$(basename "$existing_entry")"
    if [ "$base_name" = "host-rust" ]; then
        continue
    fi
    rm -rf "$existing_entry"
done

for staged_entry in "${EXTRACT_DIR}"/*(ND); do
    base_name="$(basename "$staged_entry")"
    if [ "$base_name" = "host-rust" ] && [ -e "${DEPS_ROOT}/host-rust" ]; then
        continue
    fi
    mv "$staged_entry" "${DEPS_ROOT}/${base_name}"
done
printf '%s\n' "${EXPECTED_STAMP}" > "${DEPS_ROOT}/.donby-deps-version"

if [ "$SKIP_RUST" != "1" ]; then
    ensure_local_compat_rust
fi

echo "==> [3/3] Running Mach-O compatibility & LGPLv3 verification..."
verify_prefix "${DEPS_ROOT}"

echo "==> Compat dependency prefix ready ($(du -sh "${DEPS_ROOT}" | awk '{print $1}')):"
echo "    DONBY_DEPS_PREFIX=${SWIFT_PREFIX}"
