#!/bin/zsh
# Source-level regression guard for the macOS dylib-compat release gate in
# scripts/release_local.sh. Does NOT execute release_local.sh (it has real
# git/gh/build_app.sh/package_dmg.sh side effects); instead it asserts the
# Coordinator-Gate-approved safety invariants are present in source, and that
# the removed unsafe DONBY_STRICT_DYLIB_COMPAT=0 bypass never reappears.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILE="${ROOT}/scripts/release_local.sh"
fail() { echo "FAIL: $1" >&2; exit 1; }

zsh -n "$FILE" || fail "release_local.sh has a syntax error"

grep -q 'DONBY_STRICT_DYLIB_COMPAT=1 \./scripts/package_dmg\.sh' "$FILE" \
    || fail "release_local.sh no longer forces DONBY_STRICT_DYLIB_COMPAT=1 for local packaging"

if grep -qE 'DONBY_STRICT_DYLIB_COMPAT=0' "$FILE"; then
    fail "release_local.sh must never set DONBY_STRICT_DYLIB_COMPAT=0 on any code path"
fi

grep -q 'if DONBY_VERSION="\$VERSION" SYNC_INSTALLED_APP="\$SYNC_APP" DONBY_STRICT_DYLIB_COMPAT=1 \./scripts/package_dmg\.sh; then' "$FILE" \
    || fail "release_local.sh lost the strict-compat-gated package_dmg.sh invocation"

# --force-local-upload must FAIL LOUD on a local build/compat failure, never silently
# fall back to CI (that could mask a real Swift/Rust build error under --force-local-upload).
grep -q 'elif \[ "\$FORCE_LOCAL_UPLOAD" = "1" \]; then' "$FILE" \
    || fail "release_local.sh lost the --force-local-upload fail-loud branch"
grep -q 'Local packaging failed with --force-local-upload' "$FILE" \
    || fail "release_local.sh lost the --force-local-upload hard-failure message"

# Without --force-local-upload, a local build/compat failure must still fall back to CI
# delegation so the release still completes via macos-15 CI.
grep -q 'Local packaging failed (macOS \${MAX_COMPAT_MAJOR} dylib compat gate or build error); delegating' "$FILE" \
    || fail "release_local.sh lost the non-forced CI delegation fallback message"
grep -q 'CI_RELEASE=1' "$FILE" || fail "release_local.sh lost its CI delegation fallback"

echo "test_release_local_gate.sh: PASS (strict compat always forced; unsafe DONBY_STRICT_DYLIB_COMPAT=0 bypass absent; --force-local-upload fails loud; default path still delegates to CI on failure)"
