#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")/.."

if [ -d ".githooks" ] && [ "$(git config --local --get core.hooksPath 2>/dev/null || true)" != ".githooks" ]; then
    git config --local core.hooksPath .githooks 2>/dev/null || true
fi

resolve_sdk() {
    local dev_dir="$(xcode-select -p 2>/dev/null || true)"
    if [ -n "${DONBY_SDK_PATH:-}" ] && [ -d "${DONBY_SDK_PATH}" ]; then
        echo "${DONBY_SDK_PATH}"
        return
    fi
    local sdk="$(xcrun --show-sdk-path)"
    if [ "$dev_dir" = "/Library/Developer/CommandLineTools" ]; then
        local clt_plugins="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins"
        local fallback="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
        if [ ! -f "${clt_plugins}/libSwiftUIMacros.dylib" ] && \
           grep -q "SwiftUIMacros" "${sdk}/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/"*.swiftinterface 2>/dev/null && \
           [ -d "$fallback" ]; then
            echo "$fallback"
            return
        fi
    fi
    echo "$sdk"
}

SDK_PATH="$(resolve_sdk)"
HOST_ARCH="$(uname -m)"
export DONBY_ARCH="${DONBY_ARCH:-$HOST_ARCH}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
TARGET_ARCH="$DONBY_ARCH"

# Auto-select isolated compat deps prefix on macOS > DONBY_MAX_DYLIB_MINOS locally so
# dev/test/app/release builds share ONE Package.swift dependency prefix and ONE Cargo target dir.
COMPAT_LIB_RPATH_ARGS=()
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
if [ -n "${DONBY_DEPS_PREFIX:-}" ]; then
    COMPAT_ROOT="$(cd "$(dirname "${DONBY_DEPS_PREFIX}")" 2>/dev/null && pwd)"
    if [ -d "${COMPAT_ROOT}/lib" ]; then
        COMPAT_LIB_RPATH_ARGS=(-Xlinker -rpath -Xlinker "${COMPAT_ROOT}/lib")
    fi
    COMPAT_RUST_BIN=""
    if [ -x "${COMPAT_ROOT}/bin/cargo" ] && [ -x "${COMPAT_ROOT}/bin/rustc" ]; then
        COMPAT_RUST_BIN="${COMPAT_ROOT}/bin"
    elif [ -x "${COMPAT_ROOT}/host-rust/bin/cargo" ] && [ -x "${COMPAT_ROOT}/host-rust/bin/rustc" ]; then
        COMPAT_RUST_BIN="${COMPAT_ROOT}/host-rust/bin"
    elif [ "$TARGET_ARCH" != "$HOST_ARCH" ]; then
        HOST_COMPAT_ROOT="${DONBY_HOST_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${HOST_ARCH}}"
        if [ -x "${HOST_COMPAT_ROOT}/bin/cargo" ] && [ -x "${HOST_COMPAT_ROOT}/bin/rustc" ]; then
            COMPAT_RUST_BIN="${HOST_COMPAT_ROOT}/bin"
        fi
    fi
    if [ -n "$COMPAT_RUST_BIN" ]; then
        export PATH="${COMPAT_RUST_BIN}:${PATH}"
        if [ -z "${CARGO_TARGET_DIR:-}" ]; then
            export CARGO_TARGET_DIR="$(pwd)/KernelRust/target-compat"
        fi
    fi
fi

SWIFT_BUILD_HELP="$(swift build --help 2>/dev/null || true)"
BUILD_SYS_ARGS=()
if echo "$SWIFT_BUILD_HELP" | grep -q -- '--build-system'; then
    BUILD_SYS_ARGS=(--build-system "${DONBY_BUILD_SYSTEM:-native}")
fi

FAST_DEV_ARGS=()
if [ "${DONBY_DEBUG_SYMBOLS:-0}" != "1" ]; then
    if echo "$SWIFT_BUILD_HELP" | grep -q -- '-debug-info-format'; then
        FAST_DEV_ARGS+=(-debug-info-format none)
    fi
    if echo "$SWIFT_BUILD_HELP" | grep -q -- '--disable-index-store'; then
        FAST_DEV_ARGS+=(--disable-index-store)
    fi
fi

MODULE_CACHE_DIR="$(pwd)/.build/ModuleCache-${TARGET_ARCH}"
mkdir -p "$MODULE_CACHE_DIR"
FAST_DEV_ARGS+=(
    -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE_DIR"
    -Xcc "-fmodules-cache-path=${MODULE_CACHE_DIR}"
)

CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
COMMON_FW_ARGS=()
if [ -d "${CLT_FW}/Testing.framework" ]; then
    COMMON_FW_ARGS=(
        -Xswiftc -F -Xswiftc "$CLT_FW"
        -Xlinker -F -Xlinker "$CLT_FW"
        -Xlinker -rpath -Xlinker "$CLT_FW"
    )
fi

CMD="${1:-build}"
shift || true

case "$CMD" in
    build)
        ./build_kernel.sh
        exec swift build "${BUILD_SYS_ARGS[@]}" --sdk "$SDK_PATH" "${FAST_DEV_ARGS[@]}" "${COMMON_FW_ARGS[@]}" "${COMPAT_LIB_RPATH_ARGS[@]}" "$@"
        ;;
    test)
        python3 ./scripts/check_agent_docs.py
        ./build_kernel.sh
        cargo test --manifest-path KernelRust/Cargo.toml
        TMPHOME="$(mktemp -d)"
        trap 'rm -rf "$TMPHOME"' EXIT
        DONBY_HOME="$TMPHOME" swift test "${BUILD_SYS_ARGS[@]}" --sdk "$SDK_PATH" "${FAST_DEV_ARGS[@]}" "${COMMON_FW_ARGS[@]}" "${COMPAT_LIB_RPATH_ARGS[@]}" --disable-xctest "$@"
        ;;
    app)
        exec ./build_app.sh "$@"
        ;;
    release)
        exec ./scripts/release_local.sh "$@"
        ;;
    *)
        echo "Usage: $0 [build|test|app|release] [extra args...]" >&2
        exit 1
        ;;
esac
