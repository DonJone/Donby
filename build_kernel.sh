#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"

HOST_ARCH="$(uname -m)"
TARGET_ARCH="${DONBY_ARCH:-$HOST_ARCH}"

# Auto-select an installed isolated compat deps prefix on macOS > DONBY_MAX_DYLIB_MINOS
# when running locally so dev, app, and release builds share ONE Rust toolchain and target cache.
if [ -z "${CI:-}" ] && [ -z "${DONBY_DEPS_PREFIX:-}" ] && [ "$TARGET_ARCH" != "universal" ]; then
    HOST_MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo "0.0")"
    HOST_MACOS_MAJOR="${HOST_MACOS_VERSION%%.*}"
    MAX_COMPAT_MAJOR="${DONBY_MAX_DYLIB_MINOS:-15}"
    if [ "${HOST_MACOS_MAJOR:-0}" -gt "$MAX_COMPAT_MAJOR" ]; then
        DEFAULT_COMPAT_PREFIX="${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${TARGET_ARCH}}/donby-prefix"
        if [ -f "${DEFAULT_COMPAT_PREFIX}/include/libavcodec/avcodec.h" ] && [ -e "${DEFAULT_COMPAT_PREFIX}/lib/libavcodec.dylib" ]; then
            export DONBY_DEPS_PREFIX="${DEFAULT_COMPAT_PREFIX}"
        fi
    fi
fi

# When building against an isolated compat deps prefix (e.g. ~/donby-deps-arm64/donby-prefix),
# prefer the prefix's conda-forge Rust toolchain (minos 11.0 libstd) over host Homebrew rustc
# (whose libstd tracks the host macOS version) and isolate its Cargo target directory so dev and
# release builds never invalidate each other's caches.
TARGET_BASE="KernelRust/target"
if [ -n "${DONBY_DEPS_PREFIX:-}" ]; then
    COMPAT_BIN_DIR="$(cd "$(dirname "${DONBY_DEPS_PREFIX}")" 2>/dev/null && pwd)/bin"
    if [ -x "${COMPAT_BIN_DIR}/cargo" ] && [ -x "${COMPAT_BIN_DIR}/rustc" ]; then
        export PATH="${COMPAT_BIN_DIR}:${PATH}"
        if [ -z "${CARGO_TARGET_DIR:-}" ]; then
            export CARGO_TARGET_DIR="$(pwd)/KernelRust/target-compat"
        fi
    fi
fi
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    TARGET_BASE="${CARGO_TARGET_DIR}"
fi

PROFILE="${DONBY_RUST_PROFILE:-release}"
CARGO_ARGS=(--manifest-path KernelRust/Cargo.toml)
PROFILE_DIR="debug"
if [ "$PROFILE" = "release" ]; then
    CARGO_ARGS+=(--release)
    PROFILE_DIR="release"
fi

rust_target_for_arch() {
    case "$1" in
        arm64|aarch64) echo "aarch64-apple-darwin" ;;
        x86_64|x64) echo "x86_64-apple-darwin" ;;
        *)
            echo "ERROR: Unsupported target architecture: $1" >&2
            exit 1
            ;;
    esac
}

mkdir -p build_kernel
OUT_LIB="build_kernel/libdonby_kernel.a"

if [ "$TARGET_ARCH" = "universal" ]; then
    cargo build "${CARGO_ARGS[@]}" --target aarch64-apple-darwin
    cargo build "${CARGO_ARGS[@]}" --target x86_64-apple-darwin
    TMP_LIB="$(mktemp "${TMPDIR:-/tmp}/libdonby_kernel.XXXXXX.a")"
    trap 'rm -f "$TMP_LIB"' EXIT
    lipo -create \
        "${TARGET_BASE}/aarch64-apple-darwin/${PROFILE_DIR}/libdonby_kernel_rs.a" \
        "${TARGET_BASE}/x86_64-apple-darwin/${PROFILE_DIR}/libdonby_kernel_rs.a" \
        -output "$TMP_LIB"
    RUST_OUT="$TMP_LIB"
elif [ "$TARGET_ARCH" = "$HOST_ARCH" ]; then
    cargo build "${CARGO_ARGS[@]}"
    RUST_OUT="${TARGET_BASE}/${PROFILE_DIR}/libdonby_kernel_rs.a"
else
    RUST_TARGET="$(rust_target_for_arch "$TARGET_ARCH")"
    cargo build "${CARGO_ARGS[@]}" --target "$RUST_TARGET"
    RUST_OUT="${TARGET_BASE}/${RUST_TARGET}/${PROFILE_DIR}/libdonby_kernel_rs.a"
fi

if [ ! -f "$OUT_LIB" ] || ! cmp -s "$RUST_OUT" "$OUT_LIB"; then
    cp "$RUST_OUT" "$OUT_LIB"
fi
