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
TARGET_ARCH_MODE="auto"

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
        --arch)
            shift
            if [ "$#" -eq 0 ] || [ -z "$1" ]; then
                echo "ERROR: --arch requires a value (auto|all|arm64|x86_64)." >&2
                exit 1
            fi
            TARGET_ARCH_MODE="$1"
            ;;
        --ci)
            CI_RELEASE=1
            ;;
        --force-local-upload)
            FORCE_LOCAL_UPLOAD=1
            ;;
        -h|--help)
            echo "Usage: $0 [version] [--prerelease|--stable] [--title <title>] [--arch auto|all|arm64|x86_64] [--ci] [--allow-dirty] [--no-install]"
            echo "Builds Donby locally on macOS (dual-arch arm64 + x86_64 when ~/donby-deps-x86_64 is provisioned,"
            echo "or delegates release binaries to GitHub Actions CI when host macOS > 15 without compat deps),"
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

case "$TARGET_ARCH_MODE" in
    auto|all|arm64|x86_64) ;;
    *)
        echo "ERROR: Unsupported --arch mode: ${TARGET_ARCH_MODE} (expected auto|all|arm64|x86_64)" >&2
        exit 1
        ;;
esac

VERSION="${VERSION:-$DEFAULT_VERSION}"
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
    echo "ERROR: Unable to determine Donby version." >&2
    exit 1
fi

TAG="v${VERSION}"
HOST_ARCH="$(uname -m)"
if [ "$TARGET_ARCH_MODE" = "arm64" ] || [ "$TARGET_ARCH_MODE" = "x86_64" ]; then
    ARCH="$TARGET_ARCH_MODE"
else
    ARCH="${DONBY_ARCH:-$HOST_ARCH}"
fi
export DONBY_ARCH="$ARCH"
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
        echo "==> Host macOS ${HOST_MACOS_VERSION} > ${MAX_COMPAT_MAJOR}: no isolated compat deps prefix found; delegating release binary packaging to GitHub Actions (macos-26 arm64 + x86_64) so bundled dylibs stay compatible with macOS ${MAX_COMPAT_MAJOR}.x."
        echo "    Tip: run ./scripts/setup_compat_deps.sh to enable local macOS ${MAX_COMPAT_MAJOR}-compatible packaging."
        CI_RELEASE=1
    fi
fi

# Detect optional local x86_64 cross-compile compat prefix on Apple Silicon so a single
# local release publishes BOTH arm64 and x86_64 with zero GitHub Actions macOS queue wait.
X86_COMPAT_ROOT="${DONBY_X86_COMPAT_DEPS_ROOT:-${HOME}/donby-deps-x86_64}"
X86_COMPAT_PREFIX="${X86_COMPAT_ROOT}/donby-prefix"
X86_DMG_PATH="${DIST_DIR}/Donby-${VERSION}-macOS-x86_64.dmg"
X86_ZIP_PATH="${DIST_DIR}/Donby-${VERSION}-macOS-x86_64.app.zip"
HAS_X86_COMPAT=0
if [ -f "${X86_COMPAT_PREFIX}/include/libavcodec/avcodec.h" ] && [ -e "${X86_COMPAT_PREFIX}/lib/libavcodec.dylib" ]; then
    X86_STD_CANDS=(
        "${HOME}/donby-deps-${HOST_ARCH}/lib/rustlib/x86_64-apple-darwin/lib"/libstd-*.rlib(N)
        "${X86_COMPAT_ROOT}/host-rust/lib/rustlib/x86_64-apple-darwin/lib"/libstd-*.rlib(N)
        "${X86_COMPAT_ROOT}/lib/rustlib/x86_64-apple-darwin/lib"/libstd-*.rlib(N)
    )
    if [ "${#X86_STD_CANDS[@]}" -gt 0 ]; then
        HAS_X86_COMPAT=1
    fi
fi

BUILD_X86_LOCAL=0
if [ "$CI_RELEASE" != "1" ] && [ "$HOST_ARCH" = "arm64" ] && [ "$ARCH" = "arm64" ]; then
    if [ "$TARGET_ARCH_MODE" = "all" ]; then
        if [ "$HAS_X86_COMPAT" != "1" ]; then
            echo "ERROR: --arch all requires local x86_64 compat deps (${X86_COMPAT_PREFIX}) and rust-std-x86_64-apple-darwin." >&2
            echo "       Run: ./scripts/setup_compat_deps.sh --arch x86_64" >&2
            exit 1
        fi
        BUILD_X86_LOCAL=1
    elif [ "$TARGET_ARCH_MODE" = "auto" ] && [ "$HAS_X86_COMPAT" = "1" ]; then
        BUILD_X86_LOCAL=1
        echo "==> Detected local x86_64 compat deps (${X86_COMPAT_PREFIX}): enabling local dual-arch (arm64 + x86_64) release with zero macOS CI queue."
    fi
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/donby-release.XXXXXX")"
NOTES_FILE="${WORK_TMP}/release-notes.md"
trap 'rm -rf "$WORK_TMP"' EXIT

echo "==> [0/4] Running agent docs & source size gate..."
python3 ./scripts/check_agent_docs.py

UPLOADED_BOTH_ARCHES=0
UPLOAD_ARGS=()

if [ "$CI_RELEASE" = "1" ]; then
    if [ "$SYNC_APP" = "1" ]; then
        echo "==> [1/4] Syncing local /Applications/Donby.app (${TAG}, ${HOST_ARCH}) for host use..."
        DONBY_VERSION="$VERSION" ./build_app.sh
    else
        echo "==> [1/4] Skipping local DMG packaging (CI will build macOS ${MAX_COMPAT_MAJOR}-compatible arm64 + x86_64 binaries)..."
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
        /bin/cp "$MANIFEST_PATH" "${WORK_TMP}/latest-${ARCH}.json"
        /bin/cp "$SUMS_PATH" "${WORK_TMP}/SHA256SUMS-${ARCH}.txt"
        UPLOAD_ARGS=("$DMG_PATH" "$ZIP_PATH")
    elif [ "$FORCE_LOCAL_UPLOAD" = "1" ]; then
        echo "ERROR: Local packaging failed with --force-local-upload (either the macOS ${MAX_COMPAT_MAJOR} dylib compat gate [DONBY_STRICT_DYLIB_COMPAT=1] rejected a bundled dylib, or a Swift/Rust build error occurred)." >&2
        echo "Fix the underlying error, or re-run without --force-local-upload to delegate arm64 to macOS CI instead." >&2
        exit 1
    else
        echo "==> Local packaging failed (macOS ${MAX_COMPAT_MAJOR} dylib compat gate or build error); delegating to GitHub Actions instead." >&2
        CI_RELEASE=1
        BUILD_X86_LOCAL=0
        if [ "$SYNC_APP" = "1" ]; then
            echo "==> Syncing local /Applications/Donby.app (${TAG}, ${HOST_ARCH}) for host use (warn-only local dev build)..."
            DONBY_VERSION="$VERSION" ./build_app.sh
        fi
    fi

    if [ "$CI_RELEASE" != "1" ] && [ "$BUILD_X86_LOCAL" = "1" ]; then
        echo "==> [1b/4] Cross-packaging local macOS x86_64 build (${TAG}, dylib-compat strictly enforced)..."
        if DONBY_ARCH="x86_64" \
           DONBY_DEPS_PREFIX="${X86_COMPAT_PREFIX}" \
           DONBY_VERSION="$VERSION" \
           SYNC_INSTALLED_APP=0 \
           DONBY_MANIFEST_OUT="${WORK_TMP}/latest-x86_64.json" \
           DONBY_SUMS_OUT="${WORK_TMP}/SHA256SUMS-x86_64.txt" \
           DONBY_STRICT_DYLIB_COMPAT=1 \
           ./scripts/package_dmg.sh; then
            for f in "$X86_DMG_PATH" "$X86_ZIP_PATH" "${WORK_TMP}/latest-x86_64.json" "${WORK_TMP}/SHA256SUMS-x86_64.txt"; do
                if [ ! -f "$f" ]; then
                    echo "ERROR: Missing expected x86_64 artifact: $f" >&2
                    exit 1
                fi
            done
            python3 - "$VERSION" "$TAG" "$WORK_TMP" "$MANIFEST_PATH" "$SUMS_PATH" <<'PY'
import glob, json, os, sys

ver, tag, work_tmp, manifest_out, sums_out = sys.argv[1:6]

sums = {}
for sum_path in sorted(glob.glob(os.path.join(work_tmp, "SHA256SUMS-*.txt"))):
    with open(sum_path, encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split()
            if len(parts) >= 2:
                name = os.path.basename(parts[-1])
                sums[name] = f"{parts[0]}  {name}"
with open(sums_out, "w", encoding="utf-8") as f:
    for name in sorted(sums):
        f.write(sums[name] + "\n")

merged_platforms = {}
published_at = ""
for mf_path in sorted(glob.glob(os.path.join(work_tmp, "latest-*.json"))):
    with open(mf_path, encoding="utf-8") as f:
        data = json.load(f)
    if data.get("published_at"):
        published_at = data["published_at"]
    for k, v in (data.get("platforms") or {}).items():
        if isinstance(v, dict):
            merged_platforms[k] = v

primary_arch = "arm64" if "arm64" in merged_platforms else next(iter(merged_platforms), "x86_64")
primary_entry = merged_platforms.get(primary_arch, {})
out_manifest = {
    "version": ver,
    "tag_name": tag,
    "published_at": published_at,
    "arch": primary_arch,
    **primary_entry,
    "platforms": merged_platforms,
}
with open(manifest_out, "w", encoding="utf-8") as f:
    json.dump(out_manifest, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
            UPLOAD_ARGS+=("$X86_DMG_PATH" "$X86_ZIP_PATH")
            UPLOADED_BOTH_ARCHES=1
            echo "==> Merged dual-arch manifests (arm64 + x86_64):"
            cat "$SUMS_PATH"
        elif [ "$FORCE_LOCAL_UPLOAD" = "1" ] || [ "$TARGET_ARCH_MODE" = "all" ]; then
            echo "ERROR: Local x86_64 cross-packaging failed." >&2
            exit 1
        else
            echo "==> [WARN] Local x86_64 cross-packaging failed; uploading verified arm64 assets and letting GitHub Actions CI attach x86_64." >&2
        fi
    fi

    if [ "$CI_RELEASE" != "1" ]; then
        UPLOAD_ARGS+=("$MANIFEST_PATH" "$SUMS_PATH")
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

X86_NOTE_SUFFIX="（由 GitHub Actions 自动构建并附加到同一 Release）"
if [ "$UPLOADED_BOTH_ARCHES" = "1" ]; then
    X86_NOTE_SUFFIX="（已随本版同步打包发布）"
fi

{
    echo "### ${COMMIT_SUBJECT}"
    if [ -n "$COMMIT_BODY" ]; then
        echo ""
        echo "$COMMIT_BODY"
    fi
    echo ""
    cat <<MD
### 安装说明 (macOS 13.0+ · Apple Silicon & Intel x64)
1. 请按设备架构选择下载下方安装包（或通过应用内“关于 -> 检查更新”自动匹配升级）：
   - **Apple Silicon (\`arm64\`)**：\`Donby-*-macOS-arm64.dmg\`（M1 / M2 / M3 / M4 及更新机型）
   - **Intel Mac / x64 黑苹果 (\`x86_64\`)**：\`Donby-*-macOS-x86_64.dmg\`${X86_NOTE_SUFFIX}
2. 安装包已内嵌全部 \`FFmpeg\` / \`libass\` 运行库，无需额外部署 Homebrew 环境。
3. 由于开源构建采用本地 Ad-hoc 签名（未接入付费 Apple Developer 公证），首次打开如提示“无法验证开发者”或“已损坏”，请在终端执行一次：
   \`\`\`bash
   sudo xattr -rd com.apple.quarantine /Applications/Donby.app
   \`\`\`
MD
} > "$NOTES_FILE"

echo "==> [3/4] Publishing GitHub Release ${TAG} (channel=${CHANNEL}, ci_binaries=${CI_RELEASE}, dual_arch_local=${UPLOADED_BOTH_ARCHES})..."
if [ "$CHANNEL" = "stable" ]; then
    CHANNEL_FLAGS=(--latest --prerelease=false)
else
    CHANNEL_FLAGS=(--prerelease --latest=false)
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
    echo "==> Release ${TAG} created; GitHub Actions (macos-26 arm64 + x86_64) will build & attach arm64 + x86_64 assets:"
elif [ "$UPLOADED_BOTH_ARCHES" = "1" ]; then
    echo "==> Release ${TAG} published successfully (local dual-arch arm64 + x86_64, zero macOS CI queue):"
else
    echo "==> Release ${TAG} published successfully (local ${ARCH} build, zero local CI queue):"
fi
gh release view "$TAG" --json url,tagName,assets --jq '{url, tagName, assets: [.assets[].name]}'
