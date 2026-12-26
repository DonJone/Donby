#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")/.."

DEFAULT_VERSION="$(sed -n 's/^APP_VERSION="\${DONBY_VERSION:-\(.*\)}"$/\1/p' build_app.sh | head -n 1)"
VERSION="${DONBY_VERSION:-${DEFAULT_VERSION:-2.2.44}}"
HOST_ARCH="$(uname -m)"
ARCH="${DONBY_ARCH:-$HOST_ARCH}"
APP_NAME="Donby"
DIST_DIR="dist"
DMG_NAME="${APP_NAME}-${VERSION}-macOS-${ARCH}.dmg"
DMG_PATH="${DIST_DIR}/${DMG_NAME}"
ZIP_NAME="${APP_NAME}-${VERSION}-macOS-${ARCH}.app.zip"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"
MANIFEST_OUT="${DONBY_MANIFEST_OUT:-${DIST_DIR}/latest.json}"
SUMS_OUT="${DONBY_SUMS_OUT:-${DIST_DIR}/SHA256SUMS.txt}"

if [ -n "${CI:-}" ]; then
    STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/donby-dmg.XXXXXX")"
    trap 'rm -rf "$STAGING_DIR"' EXIT
    APP_DIR="${APP_NAME}.app"
else
    mkdir -p ".build/pkg-staging-${ARCH}"
    STAGING_DIR="$(mktemp -d "$(pwd)/.build/dmg-stage.XXXXXX")"
    trap 'rm -rf "$STAGING_DIR"' EXIT
    APP_DIR="$(pwd)/.build/pkg-staging-${ARCH}/${APP_NAME}.app"
    # Seed Frameworks/ from /Applications/Donby.app via Apple /bin/cp -cRp (APFS CoW
    # preserving mtimes) on first run so bundle_dylibs.py hits 100% cache with zero SSD writes.
    if [ ! -d "${APP_DIR}/Contents/Frameworks" ] && \
       [ "$ARCH" = "$HOST_ARCH" ] && \
       [ -d "/Applications/${APP_NAME}.app/Contents/Frameworks" ]; then
        mkdir -p "${APP_DIR}/Contents"
        /bin/cp -cRp "/Applications/${APP_NAME}.app/Contents/Frameworks" "${APP_DIR}/Contents/Frameworks" 2>/dev/null || true
    fi
fi

echo "==> [1/4] Building standalone ${APP_DIR} (v${VERSION}, ${ARCH})..."
STRICT_COMPAT="${DONBY_STRICT_DYLIB_COMPAT:-1}"
MAX_COMPAT_MAJOR="${DONBY_MAX_DYLIB_MINOS:-15}"
HOST_MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo "0.0")"
HOST_MACOS_MAJOR="${HOST_MACOS_VERSION%%.*}"
if [ -z "${CI:-}" ] && [ -z "${DONBY_DEPS_PREFIX:-}" ] && [ "${HOST_MACOS_MAJOR:-0}" -gt "$MAX_COMPAT_MAJOR" ]; then
    DEFAULT_COMPAT_PREFIX="${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${ARCH}}/donby-prefix"
    if [ -f "${DEFAULT_COMPAT_PREFIX}/include/libavcodec/avcodec.h" ] && [ -e "${DEFAULT_COMPAT_PREFIX}/lib/libavcodec.dylib" ]; then
        export DONBY_DEPS_PREFIX="${DEFAULT_COMPAT_PREFIX}"
        echo "==> Using isolated compat media deps prefix: ${DONBY_DEPS_PREFIX}"
    fi
fi
DONBY_ARCH="$ARCH" DONBY_VERSION="$VERSION" DONBY_APP_DIR="$APP_DIR" BUNDLE_DYLIBS=1 DONBY_STRICT_DYLIB_COMPAT="$STRICT_COMPAT" ./build_app.sh

echo "==> [1.5/4] Verifying arch slice & standalone dylib closure..."
BUILT_ARCHS="$(lipo -archs "${APP_DIR}/Contents/MacOS/Donby")"
if [ "$ARCH" != "universal" ] && [ "$BUILT_ARCHS" != "$ARCH" ]; then
    echo "ERROR: Expected arch slice '${ARCH}' but built '${BUILT_ARCHS}'!" >&2
    exit 1
fi
if otool -L "${APP_DIR}/Contents/MacOS/Donby" "${APP_DIR}/Contents/Frameworks/"*.dylib | grep -E "(/opt/homebrew|/usr/local|${HOME}/donby-deps|/usr/lib/libhvf\.dylib)"; then
    echo "ERROR: Found unbundled external Homebrew/compat-prefix or incompatible macOS 26+ dylib paths!" >&2
    exit 1
fi

echo "==> [2/4] Preparing DMG staging folder (APFS CoW)..."
mkdir -p "$DIST_DIR" "$(dirname "$MANIFEST_OUT")" "$(dirname "$SUMS_OUT")"
rm -f "$ZIP_PATH" "$DMG_PATH"

if [ -z "${CI:-}" ] && [ "${SYNC_INSTALLED_APP:-0}" = "1" ] && [ "$ARCH" = "$HOST_ARCH" ]; then
    echo "==> Syncing verified Donby.app in-place to /Applications/Donby.app (APFS CoW)..."
    mkdir -p "/Applications/Donby.app"
    rm -rf "/Applications/Donby.app/Contents"
    /bin/cp -cRp "${APP_DIR}/Contents" "/Applications/Donby.app/Contents" 2>/dev/null || ditto "${APP_DIR}/Contents" "/Applications/Donby.app/Contents"
    touch "/Applications/Donby.app"
    codesign --verify --deep --strict "/Applications/Donby.app"
fi

if [ "$APP_DIR" != "${STAGING_DIR}/${APP_NAME}.app" ]; then
    /bin/cp -cRp "$APP_DIR" "${STAGING_DIR}/${APP_NAME}.app" 2>/dev/null || /bin/cp -Rp "$APP_DIR" "${STAGING_DIR}/${APP_NAME}.app"
fi
ln -s /Applications "${STAGING_DIR}/Applications"
touch "${STAGING_DIR}/.metadata_never_index"

if [ -f "Resources/AppIcon.icns" ]; then
    /bin/cp -c "Resources/AppIcon.icns" "${STAGING_DIR}/.VolumeIcon.icns" 2>/dev/null || /bin/cp "Resources/AppIcon.icns" "${STAGING_DIR}/.VolumeIcon.icns"
    if command -v SetFile >/dev/null 2>&1; then
        SetFile -a C "$STAGING_DIR" || true
    elif [ -x "/usr/bin/SetFile" ]; then
        /usr/bin/SetFile -a C "$STAGING_DIR" || true
    fi
fi

DMG_FORMAT="${DONBY_DMG_FORMAT:-ULFO}"
DMG_FORMAT_ARGS=(-format "$DMG_FORMAT")
if [ "$DMG_FORMAT" = "UDZO" ]; then
    DMG_FORMAT_ARGS+=(-imagekey "zlib-level=${DONBY_DMG_ZLIB_LEVEL:-6}")
fi
echo "==> [3/4] Creating & verifying .app.zip and ${DMG_FORMAT} .dmg in parallel..."

# Run .app.zip archive+verify and HFS+ ULFO DMG create+verify concurrently so the ~6s zip
# phase executes completely behind the ~11s DMG phase.
(
    ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"
    unzip -tq "$ZIP_PATH" >/dev/null
) &
ZIP_PID=$!

(
    attempt=1
    until hdiutil create \
        -volname "$APP_NAME" \
        -srcfolder "$STAGING_DIR" \
        -fs HFS+ \
        -ov \
        "${DMG_FORMAT_ARGS[@]}" \
        "$DMG_PATH"; do
        if [ "$attempt" -ge 3 ]; then
            echo "ERROR: hdiutil failed after ${attempt} attempts" >&2
            exit 1
        fi
        echo "Retrying hdiutil create (attempt $((attempt + 1))/3)..."
        attempt=$((attempt + 1))
        sleep 2
    done

    sync
    verify_attempt=1
    until hdiutil verify "$DMG_PATH" >/dev/null; do
        if [ "$verify_attempt" -ge 5 ]; then
            echo "ERROR: hdiutil verify failed after ${verify_attempt} attempts" >&2
            exit 1
        fi
        echo "Retrying hdiutil verify (attempt $((verify_attempt + 1))/5)..."
        verify_attempt=$((verify_attempt + 1))
        sleep 2
    done
) &
DMG_PID=$!

ZIP_RC=0
DMG_RC=0
wait "$ZIP_PID" || ZIP_RC=$?
wait "$DMG_PID" || DMG_RC=$?
if [ "$ZIP_RC" -ne 0 ] || [ "$DMG_RC" -ne 0 ]; then
    echo "ERROR: Packaging failed (zip_rc=${ZIP_RC}, dmg_rc=${DMG_RC})" >&2
    exit 1
fi

echo "==> [4/4] Computing single-pass SHA256 & writing manifests..."
python3 - "$VERSION" "$ARCH" "$DMG_PATH" "$ZIP_PATH" "$MANIFEST_OUT" "$SUMS_OUT" <<'PY'
import hashlib, json, os, sys
from datetime import datetime, timezone

version, arch, dmg_path, zip_path, manifest_out, sums_out = sys.argv[1:7]

def file_info(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while chunk := f.read(1048576):
            h.update(chunk)
    return h.hexdigest(), os.path.getsize(p)

dmg_sha, dmg_size = file_info(dmg_path)
zip_sha, zip_size = file_info(zip_path)
dmg_name = os.path.basename(dmg_path)
zip_name = os.path.basename(zip_path)

with open(sums_out, "w", encoding="utf-8") as f:
    f.write(f"{dmg_sha}  {dmg_name}\n")
    f.write(f"{zip_sha}  {zip_name}\n")

platform_entry = {
    "dmg_name": dmg_name,
    "dmg_sha256": dmg_sha,
    "dmg_size": dmg_size,
    "zip_name": zip_name,
    "zip_sha256": zip_sha,
    "zip_size": zip_size,
}
manifest = {
    "version": version,
    "tag_name": f"v{version}",
    "published_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "arch": arch,
    **platform_entry,
    "platforms": {
        arch: platform_entry,
    },
}
with open(manifest_out, "w", encoding="utf-8") as f:
    json.dump(manifest, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

echo "==> Successfully packaged DMG & .app.zip (${ARCH}):"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$SUMS_OUT" "$MANIFEST_OUT"
cat "$SUMS_OUT"

KEEP_VERSIONS="${DONBY_DIST_KEEP_VERSIONS:-3}"
if [ -z "${CI:-}" ] && [ "${KEEP_VERSIONS}" -gt 0 ] 2>/dev/null; then
    python3 - "$DIST_DIR" "$VERSION" "$KEEP_VERSIONS" <<'PY'
import os, re, sys

dist_dir, current_ver, keep_n = sys.argv[1], sys.argv[2], int(sys.argv[3])
pat = re.compile(r"^Donby-(.+)-macOS-[^-]+\.(?:dmg|app\.zip)$")
by_ver: dict[str, list[str]] = {}
for name in os.listdir(dist_dir):
    m = pat.match(name)
    if m:
        by_ver.setdefault(m.group(1), []).append(name)

def ver_key(v: str):
    return tuple(int(x) for x in re.findall(r"\d+", v)), v

ordered = sorted(by_ver, key=ver_key, reverse=True)
keep = set(ordered[:keep_n])
keep.add(current_ver)
removed_files = 0
removed_bytes = 0
for ver, names in by_ver.items():
    if ver in keep:
        continue
    for name in names:
        p = os.path.join(dist_dir, name)
        try:
            removed_bytes += os.path.getsize(p)
            os.remove(p)
            removed_files += 1
        except OSError:
            pass
if removed_files:
    print(f"==> Pruned {removed_files} old dist/ artifact(s) ({removed_bytes / (1024 * 1024):.1f} MB freed; keeping latest {keep_n} versions).")
PY
fi
