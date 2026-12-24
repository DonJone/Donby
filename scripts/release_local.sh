#!/bin/zsh
set -euo pipefail

cd "$(dirname "$0")/.."

DEFAULT_VERSION="$(sed -n 's/^APP_VERSION="\${DONBY_VERSION:-\(.*\)}"$/\1/p' build_app.sh | head -n 1)"
ALLOW_DIRTY=0
SYNC_APP=1
CHANNEL="prerelease"
VERSION=""
RELEASE_TITLE=""
CI_RELEASE=0
FORCE_LOCAL_UPLOAD=0

while [ "$#" -gt 0 ]; do
    arg="$1"
    case "$arg" in
        --allow-dirty)
            ALLOW_DIRTY=1
            ;;
        --no-install)
            SYNC_APP=0
            ;;
        --stable)
            CHANNEL="stable"
            ;;
        --prerelease)
            CHANNEL="prerelease"
            ;;
        --title)
            shift
            if [ "$#" -eq 0 ] || [ -z "$1" ]; then
                echo "ERROR: --title requires a non-empty value." >&2
                exit 1
            fi
            RELEASE_TITLE="$1"
            ;;
        --ci)
            CI_RELEASE=1
            ;;
        --force-local-upload)
            FORCE_LOCAL_UPLOAD=1
            ;;
        -h|--help)
            echo "Usage: $0 [version] [--prerelease|--stable] [--title <title>] [--ci] [--allow-dirty] [--no-install]"
            echo "Builds Donby locally on macOS (or delegates release binaries to macOS 15 CI when host macOS > 15),"
            echo "syncs /Applications/Donby.app in-place, and publishes Release metadata/artifacts via gh CLI."
            echo "Default channel is --prerelease unless --stable is explicitly passed."
            exit 0
            ;;
        *)
            if [ -z "$VERSION" ]; then
                VERSION="$arg"
            else
                echo "ERROR: Unexpected argument: $arg" >&2
                exit 1
            fi
            ;;
    esac
    shift
done

VERSION="${VERSION:-$DEFAULT_VERSION}"
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
    echo "ERROR: Unable to determine Donby version." >&2
    exit 1
fi

TAG="v${VERSION}"
ARCH="${DONBY_ARCH:-$(uname -m)}"
DIST_DIR="dist"
DMG_PATH="${DIST_DIR}/Donby-${VERSION}-macOS-${ARCH}.dmg"
ZIP_PATH="${DIST_DIR}/Donby-${VERSION}-macOS-${ARCH}.app.zip"
MANIFEST_PATH="${DIST_DIR}/latest.json"
SUMS_PATH="${DIST_DIR}/SHA256SUMS.txt"

if ! command -v gh >/dev/null 2>&1; then
    echo "ERROR: GitHub CLI (gh) is required." >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "ERROR: gh is not authenticated. Run 'gh auth login' first." >&2
    exit 1
fi

if [ "$ALLOW_DIRTY" != "1" ] && [ -n "$(git status --porcelain)" ]; then
    echo "ERROR: Working tree has uncommitted changes. Commit first or pass --allow-dirty." >&2
    git status --short >&2
    exit 1
fi

HOST_MACOS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo "0.0")"
HOST_MACOS_MAJOR="${HOST_MACOS_VERSION%%.*}"
MAX_COMPAT_MAJOR="${DONBY_MAX_DYLIB_MINOS:-15}"
# Auto-select an installed isolated compat dependency prefix (from scripts/setup_compat_deps.sh)
# when running on a host newer than MAX_COMPAT_MAJOR so local packaging stays macOS 15-compatible
# while still enforcing DONBY_STRICT_DYLIB_COMPAT=1.
COMPAT_PREFIX_CANDIDATE="${DONBY_DEPS_PREFIX:-${DONBY_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-${ARCH}}/donby-prefix}"
HAS_COMPAT_PREFIX=0
if [ -f "${COMPAT_PREFIX_CANDIDATE}/include/libavcodec/avcodec.h" ] && [ -e "${COMPAT_PREFIX_CANDIDATE}/lib/libavcodec.dylib" ]; then
    HAS_COMPAT_PREFIX=1
fi
# Dylib-compat redline (non-bypassable): --force-local-upload or an isolated compat prefix
# may skip the proactive host-version delegation below, but never skip the actual safety gate --
# every local package_dmg.sh invocation always forces DONBY_STRICT_DYLIB_COMPAT=1, and a compat
# failure without --force-local-upload still falls back to CI delegation instead of uploading an incompatible bundle.
if [ "$CI_RELEASE" != "1" ] && [ "${HOST_MACOS_MAJOR:-0}" -gt "$MAX_COMPAT_MAJOR" ]; then
    if [ "$HAS_COMPAT_PREFIX" = "1" ]; then
        export DONBY_DEPS_PREFIX="${COMPAT_PREFIX_CANDIDATE}"
        echo "==> Host macOS ${HOST_MACOS_VERSION} > ${MAX_COMPAT_MAJOR}: using isolated compat deps prefix (${DONBY_DEPS_PREFIX}) with strict macOS ${MAX_COMPAT_MAJOR} dylib compat gate."
    elif [ "$FORCE_LOCAL_UPLOAD" != "1" ]; then
        echo "==> Host macOS ${HOST_MACOS_VERSION} > ${MAX_COMPAT_MAJOR}: no isolated compat deps prefix found; delegating release binary packaging to GitHub Actions (macos-15 + macos-15-intel) so bundled Homebrew dylibs stay compatible with macOS 15.x."
        echo "    Tip: run ./scripts/setup_compat_deps.sh to enable local macOS ${MAX_COMPAT_MAJOR}-compatible packaging."
        CI_RELEASE=1
    fi
fi

echo "==> [0/4] Running agent docs & source size gate..."
python3 ./scripts/check_agent_docs.py

if [ "$CI_RELEASE" = "1" ]; then
    if [ "$SYNC_APP" = "1" ]; then
        echo "==> [1/4] Syncing local /Applications/Donby.app (${TAG}, ${ARCH}) for host use..."
        DONBY_VERSION="$VERSION" ./build_app.sh
    else
        echo "==> [1/4] Skipping local DMG packaging (CI will build macOS 15-compatible arm64 + x86_64 binaries)..."
    fi
else
    echo "==> [1/4] Packaging local macOS build (${TAG}, ${ARCH}, dylib-compat strictly enforced)..."
    if DONBY_VERSION="$VERSION" SYNC_INSTALLED_APP="$SYNC_APP" DONBY_STRICT_DYLIB_COMPAT=1 ./scripts/package_dmg.sh; then
        for f in "$DMG_PATH" "$ZIP_PATH" "$MANIFEST_PATH" "$SUMS_PATH"; do
            if [ ! -f "$f" ]; then
                echo "ERROR: Missing expected artifact: $f" >&2
                exit 1
            fi
        done
    elif [ "$FORCE_LOCAL_UPLOAD" = "1" ]; then
        echo "ERROR: Local packaging failed with --force-local-upload (either the macOS ${MAX_COMPAT_MAJOR} dylib compat gate [DONBY_STRICT_DYLIB_COMPAT=1] rejected a bundled dylib, or a Swift/Rust build error occurred)." >&2
        echo "Fix the underlying error, or re-run without --force-local-upload to delegate arm64 to macos-15 CI instead." >&2
        exit 1
    else
        echo "==> Local packaging failed (macOS ${MAX_COMPAT_MAJOR} dylib compat gate or build error); delegating to GitHub Actions (macos-15) instead." >&2
        CI_RELEASE=1
        if [ "$SYNC_APP" = "1" ]; then
            echo "==> Syncing local /Applications/Donby.app (${TAG}, ${ARCH}) for host use (warn-only local dev build)..."
            DONBY_VERSION="$VERSION" ./build_app.sh
        fi
    fi
fi

TARGET_SHA="$(git rev-parse HEAD)"
BRANCH="$(git branch --show-current || true)"
if [ -n "$BRANCH" ]; then
    echo "==> [2/4] Pushing branch ${BRANCH} (${TARGET_SHA:0:7}) to origin..."
    git push origin "HEAD:${BRANCH}"
fi

COMMIT_SUBJECT="$(git log -1 --format=%s "$TARGET_SHA" | sed 's/ *\[local-release\]$//')"
COMMIT_BODY="$(git log -1 --format=%b "$TARGET_SHA" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}')"

NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/donby-release-notes.XXXXXX")"
trap 'rm -f "$NOTES_FILE"' EXIT
{
    echo "### ${COMMIT_SUBJECT}"
    if [ -n "$COMMIT_BODY" ]; then
        echo ""
        echo "$COMMIT_BODY"
    fi
    echo ""
    cat <<'MD'
### 安装说明 (macOS 13.0+ · Apple Silicon & Intel x64)
1. 请按设备架构选择下载下方安装包（或通过应用内“关于 -> 检查更新”自动匹配升级）：
   - **Apple Silicon (`arm64`)**：`Donby-*-macOS-arm64.dmg`（M1 / M2 / M3 / M4 及更新机型）
   - **Intel Mac / x64 黑苹果 (`x86_64`)**：`Donby-*-macOS-x86_64.dmg`（由 GitHub Actions 自动构建并附加到同一 Release）
2. 安装包已内嵌全部 `FFmpeg` / `libass` 运行库，无需额外部署 Homebrew 环境。
3. 由于开源构建采用本地 Ad-hoc 签名（未接入付费 Apple Developer 公证），首次打开如提示“无法验证开发者”或“已损坏”，请在终端执行一次：
   ```bash
   sudo xattr -rd com.apple.quarantine /Applications/Donby.app
   ```
MD
} > "$NOTES_FILE"

echo "==> [3/4] Publishing GitHub Release ${TAG} (channel=${CHANNEL}, ci_binaries=${CI_RELEASE})..."
if [ "$CHANNEL" = "stable" ]; then
    CHANNEL_FLAGS=(--latest --prerelease=false)
else
    CHANNEL_FLAGS=(--prerelease --latest=false)
fi

UPLOAD_ARGS=()
if [ "$CI_RELEASE" != "1" ]; then
    UPLOAD_ARGS=("$DMG_PATH" "$ZIP_PATH" "$MANIFEST_PATH" "$SUMS_PATH")
fi

EFFECTIVE_TITLE="$RELEASE_TITLE"
if [ -z "$EFFECTIVE_TITLE" ]; then
    if [ "$CHANNEL" = "stable" ]; then
        EFFECTIVE_TITLE="$TAG"
    else
        EFFECTIVE_TITLE="${TAG} (Pre-release)"
    fi
fi

if gh release view "$TAG" >/dev/null 2>&1; then
    if [ "${#UPLOAD_ARGS[@]}" -gt 0 ]; then
        gh release upload "$TAG" "${UPLOAD_ARGS[@]}" --clobber
    fi
    gh release edit "$TAG" "${CHANNEL_FLAGS[@]}" --title "$EFFECTIVE_TITLE" --notes-file "$NOTES_FILE"
else
    RELEASE_NOTES="$(cat "$NOTES_FILE")"
    if [ "$CHANNEL" = "stable" ]; then
        gh release create "$TAG" \
            "${UPLOAD_ARGS[@]}" \
            --target "$TARGET_SHA" \
            --title "$EFFECTIVE_TITLE" \
            --generate-notes \
            --notes "$RELEASE_NOTES" \
            --latest
    else
        gh release create "$TAG" \
            "${UPLOAD_ARGS[@]}" \
            --target "$TARGET_SHA" \
            --title "$EFFECTIVE_TITLE" \
            --generate-notes \
            --notes "$RELEASE_NOTES" \
            --prerelease
    fi
fi

echo "==> [4/4] Syncing tag ${TAG} locally..."
git fetch origin "refs/tags/${TAG}:refs/tags/${TAG}" --force

if [ "$CI_RELEASE" = "1" ]; then
    echo "==> Release ${TAG} created; GitHub Actions (macos-15 + macos-15-intel) will build & attach arm64 + x86_64 assets:"
else
    echo "==> Release ${TAG} published successfully (local build, zero CI queue):"
fi
gh release view "$TAG" --json url,tagName,assets --jq '{url, tagName, assets: [.assets[].name]}'
