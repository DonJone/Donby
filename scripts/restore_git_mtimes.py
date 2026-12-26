#!/usr/bin/env python3
"""Restore deterministic Git commit mtimes on tracked files for CI incremental caching.

Run AFTER actions/checkout (with fetch-depth: 0) AND AFTER actions/cache restore:
1. Sets every tracked file's mtime to its last-modifying Git commit timestamp so
   unchanged files are <= cached .build / KernelRust/target object mtimes.
2. Reads `.build/.donby-cache-commit` (the SHA that produced the restored cache)
   and touches every file changed in `git diff --name-only <prev_sha> HEAD` to
   current wall-clock time so rebases, reverts, cherry-picks, or overlapping CI
   runs can NEVER skip recompiling a changed file due to timestamp skew.
"""
from __future__ import annotations

import os
import subprocess
import sys
import time


def restore_git_mtimes(repo_root: str, marker_rel: str) -> tuple[int, int, int]:
    tracked = set(
        p
        for p in subprocess.check_output(
            ["git", "ls-files", "-z"], cwd=repo_root
        )
        .decode("utf-8", errors="surrogateescape")
        .split("\0")
        if p
    )
    if not tracked:
        return 0, 0, 0

    mtimes: dict[str, int] = {}
    proc = subprocess.Popen(
        ["git", "log", "--format=%x00COMMIT:%ct", "--name-only", "-z"],
        cwd=repo_root,
        stdout=subprocess.PIPE,
    )
    assert proc.stdout is not None
    raw = proc.stdout.read()
    proc.wait()

    cur_ts: int | None = None
    remaining = set(tracked)
    for token_bytes in raw.split(b"\0"):
        if not token_bytes:
            continue
        token = token_bytes.decode("utf-8", errors="surrogateescape").lstrip("\n")
        if token.startswith("COMMIT:"):
            try:
                cur_ts = int(token.split(":", 1)[1].strip())
            except ValueError:
                cur_ts = None
            continue
        if cur_ts is not None and token in remaining:
            mtimes[token] = cur_ts
            remaining.remove(token)
            if not remaining:
                break

    updated = 0
    for rel_path, ts in mtimes.items():
        full_path = os.path.join(repo_root, rel_path)
        if os.path.exists(full_path) and not os.path.islink(full_path):
            try:
                os.utime(full_path, (ts, ts))
                updated += 1
            except OSError:
                pass

    touched_changed = 0
    marker_path = os.path.join(repo_root, marker_rel)
    if os.path.isfile(marker_path):
        with open(marker_path, encoding="utf-8") as f:
            prev_sha = f.read().strip()
        if prev_sha:
            res = subprocess.run(
                ["git", "diff", "--name-only", "-z", prev_sha, "HEAD"],
                cwd=repo_root,
                capture_output=True,
            )
            if res.returncode == 0:
                now = time.time()
                for rel_bytes in res.stdout.split(b"\0"):
                    if not rel_bytes:
                        continue
                    rel = rel_bytes.decode("utf-8", errors="surrogateescape")
                    full_path = os.path.join(repo_root, rel)
                    if os.path.exists(full_path) and not os.path.islink(full_path):
                        try:
                            os.utime(full_path, (now, now))
                            touched_changed += 1
                        except OSError:
                            pass
            else:
                # Cached commit not reachable in history: conservatively touch all tracked files
                # so no stale object can ever survive.
                now = time.time()
                for rel in tracked:
                    full_path = os.path.join(repo_root, rel)
                    if os.path.exists(full_path) and not os.path.islink(full_path):
                        try:
                            os.utime(full_path, (now, now))
                            touched_changed += 1
                        except OSError:
                            pass

    return updated, len(tracked), touched_changed


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    marker = sys.argv[2] if len(sys.argv) > 2 else ".build/.donby-cache-commit"
    updated, total, touched = restore_git_mtimes(root, marker)
    print(
        f"==> Restored Git commit mtimes for {updated}/{total} tracked files "
        f"(touched {touched} file(s) changed since cached build)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
