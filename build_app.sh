#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")"

FAST_INSTALL=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --fast)
            FAST_INSTALL=1
            ;;
        -h|--help)
            echo "Usage: $0 [--fast]"
            echo "  --fast   Reuse dev.sh Swift debug cache (with -O3 Release Rust/C11 kernel) for ~1.5s local hot-install."
            exit 0
            ;;
        *)
            echo "ERROR: Unexpected argument: $1" >&2
            exit 1
            ;;
    esac
    shift
done

APP_DIR="${DONBY_APP_DIR:-/Applications/Donby.app}"

validate_app_bundle_target() {
    local target="$1"
    if [ -z "$target" ]; then
        echo "ERROR: Application output path must not be empty." >&2
        return 1
    fi
    if [ -L "$target" ]; then
        echo "ERROR: Application output path must not be a symlink: ${target}" >&2
        return 1
    fi
    local norm_target=""
    norm_target="$(python3 -B - "$target" "$(pwd)" "${HOME:-}" <<'PY'
import os
import sys

raw_target, cwd, home = sys.argv[1:4]
norm_target = os.path.realpath(os.path.abspath(raw_target))
norm_cwd = os.path.realpath(os.path.abspath(cwd))
norm_home = os.path.realpath(os.path.abspath(home)) if home else ""

forbidden = {"/", "/Applications", "/System", "/Library", "/Users", "/tmp", "/private", "/private/tmp", "/var", "/usr", "/opt"}
if norm_target in forbidden or norm_target == norm_cwd or (norm_home and norm_target == norm_home):
    print(f"ERROR: Refusing unsafe application output path: {norm_target}", file=sys.stderr)
    sys.exit(1)
print(norm_target)
PY
)" || return 1

    if [ ! -e "$norm_target" ]; then
        return 0
    fi
    if [ ! -d "$norm_target" ]; then
        echo "ERROR: Application output path exists and is not a directory: ${norm_target}" >&2
        return 1
    fi
    local entries=("${norm_target}"/*(ND))
    if [ "${#entries[@]}" -eq 0 ]; then
        return 0
    fi
    local plist="${norm_target}/Contents/Info.plist"
    if [ ! -f "$plist" ] || [ -L "$plist" ]; then
        echo "ERROR: Refusing to overwrite non-empty directory without regular Contents/Info.plist: ${norm_target}" >&2
        return 1
    fi
    local bundle_id=""
    bundle_id="$(python3 -B - "$plist" <<'PY'
import plistlib
import sys

try:
    with open(sys.argv[1], "rb") as f:
        data = plistlib.load(f)
    bid = data.get("CFBundleIdentifier")
    if isinstance(bid, str):
        print(bid)
except Exception:
    sys.exit(1)
PY
)" || {
        echo "ERROR: Failed to parse CFBundleIdentifier from ${plist}" >&2
        return 1
    }
    if [ "$bundle_id" != "com.don.Donby" ]; then
        echo "ERROR: Refusing to overwrite foreign app bundle (CFBundleIdentifier='${bundle_id}' != 'com.don.Donby'): ${norm_target}" >&2
        return 1
    fi
    return 0
}

# Fail fast before building if DONBY_APP_DIR points at an unsafe or foreign bundle.
validate_app_bundle_target "$APP_DIR" || exit 1

if [ "$FAST_INSTALL" = "1" ]; then
    if [ -n "${CI:-}" ] || [ "${DONBY_STRICT_DYLIB_COMPAT:-0}" = "1" ]; then
        echo "ERROR: --fast (debug Swift hot-install) cannot be used in CI or strict release packaging." >&2
        exit 1
    fi
    DONBY_BUILD_CONFIG="debug"
    DONBY_STRIP_BINARY="0"
fi

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [ -n "${DONBY_SDK_PATH:-}" ] && [ -d "${DONBY_SDK_PATH}" ]; then
    SDK_PATH="${DONBY_SDK_PATH}"
elif [ "$DEV_DIR" = "/Library/Developer/CommandLineTools" ]; then
    SDK_PATH="$(xcrun --show-sdk-path)"
    CLT_PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins"
    FALLBACK_SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    if [ ! -f "${CLT_PLUGINS}/libSwiftUIMacros.dylib" ] && \
       grep -q "SwiftUIMacros" "${SDK_PATH}/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/"*.swiftinterface 2>/dev/null && \
       [ -d "$FALLBACK_SDK" ]; then
        echo "==> Note: CLT SDK $(basename "$SDK_PATH") requires SwiftUIMacros (Xcode plugin); using $(basename "$FALLBACK_SDK")"
        SDK_PATH="$FALLBACK_SDK"
    fi
else
    SDK_PATH="$(xcrun --show-sdk-path)"
fi
if [ ! -d "$SDK_PATH" ]; then
    echo "ERROR: Valid macOS SDK not found: $SDK_PATH" >&2
    exit 1
fi

HOST_ARCH="$(uname -m)"
export DONBY_ARCH="${DONBY_ARCH:-$HOST_ARCH}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"

# Auto-select an installed isolated compat deps prefix on macOS > DONBY_MAX_DYLIB_MINOS
# locally so ./build_app.sh, ./scripts/dev.sh, and ./scripts/package_dmg.sh always share the
# same Package.swift DonbyKernelC flags and never thrash the SwiftPM build cache or dylibs.
if [ -z "${CI:-}" ] && [ -z "${DONBY_DEPS_PREFIX:-}" ] && [ "$DONBY_ARCH" != "universal" ]; then
    HOST_MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo "0.0")"
    HOST_MACOS_MAJOR="${HOST_MACOS_VERSION%%.*}"
    MAX_COMPAT_MAJOR="${DONBY_MAX_DYLIB_MINOS:-15}"
    if [ "${HOST_MACOS_MAJOR:-0}" -gt "$MAX_COMPAT_MAJOR" ]; then
        DEFAULT_COMPAT_PREFIX="${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${DONBY_ARCH}}/donby-prefix"
        if [ -f "${DEFAULT_COMPAT_PREFIX}/include/libavcodec/avcodec.h" ] && [ -e "${DEFAULT_COMPAT_PREFIX}/lib/libavcodec.dylib" ]; then
            export DONBY_DEPS_PREFIX="${DEFAULT_COMPAT_PREFIX}"
        fi
    fi
fi

SWIFT_ARCH_ARGS=()
if [ "$DONBY_ARCH" = "universal" ]; then
    SWIFT_ARCH_ARGS=(--arch arm64 --arch x86_64)
elif [ "$DONBY_ARCH" != "$HOST_ARCH" ]; then
    SWIFT_ARCH_ARGS=(--arch "$DONBY_ARCH")
fi

# Isolate SwiftPM scratch-path for local cross-arch builds (e.g. x86_64 on arm64) so
# release.yaml / build.db never overwrite and invalidate the host arm64 incremental cache.
SCRATCH_DIR="$(pwd)/.build"
SCRATCH_ARGS=()
if [ -z "${CI:-}" ] && [ "$DONBY_ARCH" != "$HOST_ARCH" ]; then
    SCRATCH_DIR="$(pwd)/.build/scratch-${DONBY_ARCH}"
    SCRATCH_ARGS=(--scratch-path "$SCRATCH_DIR")
fi

BUILD_CONFIG="${DONBY_BUILD_CONFIG:-release}"
SWIFT_BUILD_HELP="$(swift build --help 2>/dev/null || true)"
BUILD_SYS_ARGS=()
if echo "$SWIFT_BUILD_HELP" | grep -q -- '--build-system'; then
    BUILD_SYS_ARGS=(--build-system "${DONBY_BUILD_SYSTEM:-native}")
fi

SWIFT_OPT_ARGS=()
if [ "$BUILD_CONFIG" = "release" ] && [ "${DONBY_WMO:-0}" != "1" ]; then
    # Multi-core incremental -O is faster on both cold and incremental builds and enables CI caching
    SWIFT_OPT_ARGS=(-Xswiftc -no-whole-module-optimization -Xswiftc -incremental)
fi

if [ "${DONBY_DEBUG_SYMBOLS:-0}" != "1" ]; then
    if echo "$SWIFT_BUILD_HELP" | grep -q -- '-debug-info-format'; then
        SWIFT_OPT_ARGS+=(-debug-info-format none)
    fi
    if echo "$SWIFT_BUILD_HELP" | grep -q -- '--disable-index-store'; then
        SWIFT_OPT_ARGS+=(--disable-index-store)
    fi
fi

MODULE_CACHE_DIR="$(pwd)/.build/ModuleCache-${DONBY_ARCH}"
mkdir -p "$MODULE_CACHE_DIR"
SWIFT_OPT_ARGS+=(
    -Xswiftc -module-cache-path -Xswiftc "$MODULE_CACHE_DIR"
    -Xcc "-fmodules-cache-path=${MODULE_CACHE_DIR}"
)

# Align debug SwiftPM flags with scripts/dev.sh so `--fast` / debug app builds reuse
# the exact .build/debug.yaml cache populated by `./scripts/dev.sh build` & `test`.
STRIP_DEV_RPATHS=()
if [ "$BUILD_CONFIG" = "debug" ] && [ "$DONBY_ARCH" = "$HOST_ARCH" ]; then
    CLT_FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
    if [ -d "${CLT_FW}/Testing.framework" ]; then
        SWIFT_OPT_ARGS+=(
            -Xswiftc -F -Xswiftc "$CLT_FW"
            -Xlinker -F -Xlinker "$CLT_FW"
            -Xlinker -rpath -Xlinker "$CLT_FW"
        )
        STRIP_DEV_RPATHS+=("$CLT_FW")
    fi
    if [ -n "${DONBY_DEPS_PREFIX:-}" ]; then
        COMPAT_ROOT="$(cd "$(dirname "${DONBY_DEPS_PREFIX}")" 2>/dev/null && pwd)"
        if [ -d "${COMPAT_ROOT}/lib" ]; then
            SWIFT_OPT_ARGS+=(-Xlinker -rpath -Xlinker "${COMPAT_ROOT}/lib")
            STRIP_DEV_RPATHS+=("${COMPAT_ROOT}/lib")
        fi
    fi
fi

echo "==> Building Rust playback kernel (build_kernel/${DONBY_ARCH}/libdonby_kernel.a)..."
./build_kernel.sh

# Derive SwiftPM bin dir directly to avoid an extra manifest parse (~1-6s per build).
BIN_DIR=""
if [ "$DONBY_ARCH" != "universal" ]; then
    BIN_DIR="${SCRATCH_DIR}/${DONBY_ARCH}-apple-macosx/${BUILD_CONFIG}"
fi
KERNEL_LIB="build_kernel/${DONBY_ARCH}/libdonby_kernel.a"
if [ -n "$BIN_DIR" ]; then
    BIN_PATH="${BIN_DIR}/Donby"
    if [ -f "$KERNEL_LIB" ] && [ -f "$BIN_PATH" ] && [ "$KERNEL_LIB" -nt "$BIN_PATH" ]; then
        echo "==> Kernel staticlib updated; forcing Donby executable relink..."
        rm -f "$BIN_PATH"
    fi
fi

echo "==> Building Donby (${BUILD_CONFIG}, arch=${DONBY_ARCH}) binary..."
swift build "${SCRATCH_ARGS[@]}" "${BUILD_SYS_ARGS[@]}" "${SWIFT_ARCH_ARGS[@]}" --sdk "$SDK_PATH" -c "$BUILD_CONFIG" "${SWIFT_OPT_ARGS[@]}"

if [ -z "$BIN_DIR" ] || [ ! -f "${BIN_DIR}/Donby" ]; then
    BIN_DIR="$(swift build "${SCRATCH_ARGS[@]}" "${BUILD_SYS_ARGS[@]}" "${SWIFT_ARCH_ARGS[@]}" --sdk "$SDK_PATH" -c "$BUILD_CONFIG" --show-bin-path)"
fi
BIN_PATH="${BIN_DIR}/Donby"
APP_DIR="${DONBY_APP_DIR:-/Applications/Donby.app}"

# Always remove any stray workspace ./Donby.app (only if verified as com.don.Donby)
# so LaunchServices & Dock never see two Donby.app bundles.
if [ "$APP_DIR" != "Donby.app" ] && [ "$APP_DIR" != "$(pwd)/Donby.app" ] && [ -e "Donby.app" ]; then
    if validate_app_bundle_target "$(pwd)/Donby.app" 2>/dev/null; then
        LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        if [ -x "$LSREGISTER" ]; then
            "$LSREGISTER" -u "$(pwd)/Donby.app" >/dev/null 2>&1 || true
        fi
        rm -rf "Donby.app"
    else
        echo "WARNING: Refusing to delete unverified workspace Donby.app" >&2
    fi
fi

# Re-verify APP_DIR identity immediately before mutating Contents/.
validate_app_bundle_target "$APP_DIR" || exit 1

# Update Contents/ in-place to preserve top-level /Applications/Donby.app inode (Dock) and cached Frameworks/
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
rm -rf "$APP_DIR/Contents/MacOS/Donby" "$APP_DIR/Contents/Resources"
mkdir -p "$APP_DIR/Contents/Resources"
if [ "${FORCE_BUNDLE_DYLIBS:-0}" = "1" ]; then
    rm -rf "$APP_DIR/Contents/Frameworks"
fi

# Explicitly invoke Apple /bin/cp so GNU coreutils `gcp` on PATH never breaks APFS CoW `-c`.
copy_cow() {
    /bin/cp -c "$1" "$2" 2>/dev/null || /bin/cp "$1" "$2"
}

copy_cow "$BIN_PATH" "$APP_DIR/Contents/MacOS/Donby"
chmod +x "$APP_DIR/Contents/MacOS/Donby"
if [ "$BUILD_CONFIG" = "release" ] && [ "${DONBY_STRIP_BINARY:-1}" = "1" ] && [ "${DONBY_DEBUG_SYMBOLS:-0}" != "1" ]; then
    strip -x "$APP_DIR/Contents/MacOS/Donby"
fi

NEED_ICON_REGEN=0
if [ ! -f "Resources/AppIcon.icns" ] || [ "${DONBY_REGEN_ICON:-0}" = "1" ]; then
    NEED_ICON_REGEN=1
elif [ -z "${CI:-}" ] && [ "scripts/generate_icon.swift" -nt "Resources/AppIcon.icns" ] && \
     [ -n "$(git status --porcelain -- scripts/generate_icon.swift 2>/dev/null || true)" ]; then
    NEED_ICON_REGEN=1
fi
if [ "$NEED_ICON_REGEN" = "1" ]; then
    echo "==> Generating native macOS AppIcon..."
    swift -sdk "$SDK_PATH" scripts/generate_icon.swift
fi
if [ -f "Resources/AppIcon.icns" ]; then
    copy_cow "Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi
for img in Resources/uhdnow_*.png(N); do
    copy_cow "$img" "$APP_DIR/Contents/Resources/$(basename "$img")"
done
if [ -f "Resources/silero_vad_16k.safetensors" ]; then
    copy_cow "Resources/silero_vad_16k.safetensors" "$APP_DIR/Contents/Resources/silero_vad_16k.safetensors"
fi
if [ -f "LICENSE" ]; then
    copy_cow "LICENSE" "$APP_DIR/Contents/Resources/LICENSE"
fi
if [ -f "THIRD_PARTY_LICENSES.txt" ]; then
    copy_cow "THIRD_PARTY_LICENSES.txt" "$APP_DIR/Contents/Resources/THIRD_PARTY_LICENSES.txt"
fi

LOCALIZATIONS_SRC="Sources/DonbyCore/Resources/Localizations"
if [ -d "$LOCALIZATIONS_SRC" ]; then
    echo "==> Copying UI localizations (*.lproj)..."
    for lproj in "$LOCALIZATIONS_SRC"/*.lproj(N/); do
        /bin/cp -cRp "$lproj" "$APP_DIR/Contents/Resources/" 2>/dev/null || /bin/cp -Rp "$lproj" "$APP_DIR/Contents/Resources/"
    done
fi

APP_VERSION="${DONBY_VERSION:-2.3.10}"
BUILD_NUMBER="${DONBY_BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
MIN_MACOS="${DONBY_MIN_MACOS:-13.0}"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
        <string>en</string>
        <string>ja</string>
        <string>ko</string>
        <string>de</string>
        <string>fr</string>
        <string>es</string>
        <string>pt-BR</string>
        <string>it</string>
        <string>ru</string>
        <string>nl</string>
        <string>tr</string>
        <string>ar</string>
        <string>vi</string>
        <string>th</string>
        <string>uk</string>
        <string>be</string>
        <string>kk</string>
        <string>uz</string>
        <string>az</string>
        <string>hy</string>
        <string>ka</string>
        <string>ky</string>
        <string>tg</string>
        <string>tk</string>
        <string>ro</string>
    </array>
    <key>CFBundleAllowMixedLocalizations</key>
    <true/>
    <key>CFBundleDisplayName</key>
    <string>Donby</string>
    <key>CFBundleExecutable</key>
    <string>Donby</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.don.Donby</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Donby</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Donby 需要访问本地网络以发现并向局域网内的 AirPlay 与 DLNA 设备投屏。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_airplay._tcp</string>
        <string>_raop._tcp</string>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.don.Donby.scheme</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>donby</string>
                <string>uhdnow</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo -n "APPL????" > "$APP_DIR/Contents/PkgInfo"

if [ "${BUNDLE_DYLIBS:-1}" = "1" ]; then
    echo "==> Bundling standalone FFmpeg, libass & libbluray dylibs..."
    python3 scripts/bundle_dylibs.py "$APP_DIR"
fi

# Strip dev-only host rpaths from the installed bundle binary after bundling dylibs
# so the app loads exclusively from Contents/Frameworks while .build/debug stays cache-hot.
if [ "${#STRIP_DEV_RPATHS[@]}" -gt 0 ]; then
    for rp in "${STRIP_DEV_RPATHS[@]}"; do
        install_name_tool -delete_rpath "$rp" "$APP_DIR/Contents/MacOS/Donby" 2>/dev/null || true
    done
fi

codesign --force --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
ABS_APP_DIR="$(cd "$(dirname "$APP_DIR")" && pwd)/$(basename "$APP_DIR")"
if [ -z "${CI:-}" ] && [ "$ABS_APP_DIR" != "/Applications/Donby.app" ]; then
    LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -u "$ABS_APP_DIR" >/dev/null 2>&1 || true
    fi
fi
echo "==> Packaged and signed: ${ABS_APP_DIR}"
