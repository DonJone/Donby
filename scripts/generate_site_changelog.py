#!/usr/bin/env python3
"""Generate static version & release changelog JSON for the GitHub Pages site.

Reads Git tags matching `vX.Y.Z`, resolves each tag to its release commit, and
writes `site/changelog.json` with:
  - latest release metadata (version, tag, date, url)
  - chronological release entries using commit subject as title and commit body
    as description

Optionally (`--sync-html`) updates static fallback version strings and JSON-LD
`softwareVersion` in `site/index.html` and `site/en/index.html` at build time.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import pathlib
import re
import subprocess
import sys
from typing import Any

REPO_URL = "https://github.com/DonJone/Donby"
TAG_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
TRAILING_CI_TAG_RE = re.compile(r"(?:\s*\[(?:local-release|skip ci|ci skip)\])+\s*$", re.IGNORECASE)
INTERNAL_META_LINE_RE = re.compile(r"^(?:Doc-Sync|Signed-off-by|Co-authored-by):", re.IGNORECASE)


def run_git(repo_root: pathlib.Path, args: list[str]) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout


def parse_semver(tag: str) -> tuple[int, int, int] | None:
    match = TAG_RE.match(tag.strip())
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def clean_subject(raw_subject: str) -> str:
    subject = raw_subject.strip()
    subject = TRAILING_CI_TAG_RE.sub("", subject).strip()
    return subject


def clean_body(raw_body: str) -> str:
    lines = raw_body.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    filtered: list[str] = []
    skip_continuation = False
    for line in lines:
        stripped = line.strip()
        if INTERNAL_META_LINE_RE.match(stripped):
            skip_continuation = True
            continue
        if skip_continuation:
            if stripped == "":
                skip_continuation = False
            continue
        filtered.append(line.rstrip())

    # Collapse excessive blank lines and trim leading/trailing empties
    normalized: list[str] = []
    prev_blank = True
    for line in filtered:
        is_blank = line.strip() == ""
        if is_blank and prev_blank:
            continue
        normalized.append(line)
        prev_blank = is_blank

    while normalized and normalized[-1].strip() == "":
        normalized.pop()

    return "\n".join(normalized)


def collect_releases(repo_root: pathlib.Path, limit: int) -> list[dict[str, Any]]:
    raw_tags = run_git(repo_root, ["tag", "--list", "v*"]).splitlines()
    semver_tags: list[tuple[tuple[int, int, int], str]] = []
    for tag in raw_tags:
        parsed = parse_semver(tag)
        if parsed is not None:
            semver_tags.append((parsed, tag.strip()))

    semver_tags.sort(key=lambda item: item[0], reverse=True)
    selected = semver_tags[:limit] if limit > 0 else semver_tags

    releases: list[dict[str, Any]] = []
    for version_tuple, tag in selected:
        # Resolve both lightweight and annotated tags to the underlying commit
        fmt = "%H%x1f%h%x1f%cs%x1f%s%x1f%b"
        raw = run_git(repo_root, ["log", "-1", f"--format={fmt}", f"{tag}^{{commit}}"])
        parts = raw.split("\x1f", 4)
        if len(parts) < 5:
            continue
        full_sha, short_sha, commit_date, raw_subject, raw_body = parts
        version = ".".join(str(n) for n in version_tuple)
        title = clean_subject(raw_subject) or tag
        body = clean_body(raw_body)
        releases.append(
            {
                "version": version,
                "tag": tag,
                "date": commit_date.strip(),
                "sha": short_sha.strip(),
                "title": title,
                "body": body,
                "url": f"{REPO_URL}/releases/tag/{tag}",
                "commitUrl": f"{REPO_URL}/commit/{full_sha.strip()}",
            }
        )
    return releases


def sync_html_version(html_path: pathlib.Path, version: str) -> bool:
    if not html_path.is_file():
        return False
    original = html_path.read_text(encoding="utf-8")
    updated = original

    # Update JSON-LD softwareVersion
    updated = re.sub(
        r'("softwareVersion"\s*:\s*")\d+\.\d+\.\d+(")',
        rf"\g<1>{version}\g<2>",
        updated,
    )

    # Update elements annotated with data-latest-version
    def replace_version_span(match: re.Match[str]) -> str:
        open_tag = match.group("open")
        prefix_match = re.search(r'\bdata-version-prefix="([^"]*)"', open_tag)
        prefix = prefix_match.group(1) if prefix_match else ""
        return f"{open_tag}{prefix}{version}{match.group('close')}"

    updated = re.sub(
        r'(?P<open><span\b[^>]*\bdata-latest-version\b[^>]*>)[^<]*(?P<close></span>)',
        replace_version_span,
        updated,
    )

    if updated != original:
        html_path.write_text(updated, encoding="utf-8")
        return True
    return False


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate static site changelog.json from vX.Y.Z Git tags.")
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent.parent,
        help="Path to the Donby repository root.",
    )
    parser.add_argument(
        "--output",
        type=pathlib.Path,
        default=None,
        help="Output JSON path (default: <repo-root>/site/changelog.json).",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=30,
        help="Maximum number of tagged releases to include (0 for all, default: 30).",
    )
    parser.add_argument(
        "--sync-html",
        action="store_true",
        help="Also update fallback version strings in site/index.html and site/en/index.html.",
    )
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    output_path = (args.output or (repo_root / "site" / "changelog.json")).resolve()

    releases = collect_releases(repo_root, args.limit)
    if not releases:
        print("error: no vX.Y.Z tags found in repository", file=sys.stderr)
        return 1

    latest = releases[0]
    payload: dict[str, Any] = {
        "generatedAt": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "latest": {
            "version": latest["version"],
            "tag": latest["tag"],
            "date": latest["date"],
            "url": latest["url"],
        },
        "total": len(releases),
        "releases": releases,
    }

    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {output_path} ({len(releases)} releases, latest: {latest['tag']})")

    if args.sync_html:
        for rel_html in ("site/index.html", "site/en/index.html"):
            changed = sync_html_version(repo_root / rel_html, latest["version"])
            state = "updated" if changed else "unchanged"
            print(f"sync-html {rel_html}: {state} ({latest['version']})")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
