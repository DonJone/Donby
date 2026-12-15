#!/usr/bin/env python3
"""Verify Donby localization catalogs for syntax, key parity, format specifiers, and cleanliness."""
import json
import os
import re
import subprocess
import sys
from collections import Counter

LOC_ROOT = "Sources/DonbyCore/Resources/Localizations"
SUPPORTED_LOCALES = [
    "zh-Hans", "zh-Hant", "en", "ja", "ko",
    "de", "fr", "es", "pt-BR", "it",
    "ru", "nl", "tr", "ar", "vi", "th",
    "uk", "be", "kk", "uz", "az", "hy",
    "ka", "ky", "tg", "tk", "ro",
]

# Matches %% FIRST, then printf/NSString format specifiers like %@, %1$@, %d, %ld, %lld, %.1f, %+.2fs, %1$lld
FMT_RE = re.compile(r"%%|%(?:[0-9]+\$)?[-+#0 ]*(?:\*|[0-9]+)?(?:\.(?:\*|[0-9]+))?(?:hh|h|ll|l|q|L|z|t|j)?[@dDuUxXoOfeEgGcCsSpaAF]")
EMOJI_RE = re.compile(r"[\U0001F300-\U0001FAFF\u2600-\u27BF]")
HAN_RE = re.compile(r"[\u4e00-\u9fff]")


def load_strings(path: str) -> dict[str, str]:
    subprocess.run(["plutil", "-lint", path], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path])
    return json.loads(raw.decode("utf-8"))


def extract_specifiers(s: str) -> Counter:
    specs = []
    for m in FMT_RE.finditer(s):
        tok = m.group(0)
        if tok == "%%":
            continue
        # Normalize positional index so reordering (%2$@ %1$@ vs %1$@ %2$@) is allowed
        # while still checking exact type/count of every argument!
        norm = re.sub(r"^%[0-9]+\$", "%", tok)
        specs.append(norm)
    return Counter(specs)


def check_locale(code: str, master: dict[str, str]) -> list[str]:
    errors = []
    path = os.path.join(LOC_ROOT, f"{code}.lproj", "Localizable.strings")
    if not os.path.isfile(path):
        return [f"[{code}] Missing file: {path}"]
    try:
        data = load_strings(path)
    except subprocess.CalledProcessError as e:
        return [f"[{code}] plutil -lint failed: {e.stderr.decode('utf-8', 'ignore').strip()}"]

    master_keys = set(master.keys())
    loc_keys = set(data.keys())
    missing = sorted(master_keys - loc_keys)
    extra = sorted(loc_keys - master_keys)
    if missing:
        errors.append(f"[{code}] Missing {len(missing)} keys (sample: {missing[:5]})")
    if extra:
        errors.append(f"[{code}] Extra {len(extra)} keys (sample: {extra[:5]})")

    fmt_mismatches = []
    empty_vals = []
    emoji_vals = []
    han_leaks = []

    for k in sorted(master_keys & loc_keys):
        mv = master[k]
        lv = data[k]
        if not lv.strip():
            empty_vals.append(k)
        if EMOJI_RE.search(lv):
            emoji_vals.append(k)
        ms = extract_specifiers(mv)
        ls = extract_specifiers(lv)
        if ms != ls:
            fmt_mismatches.append((k, dict(ms), dict(ls)))
        if code not in ("zh-Hans", "zh-Hant", "ja") and HAN_RE.search(lv):
            # Allow explicit language/script names like 简中/繁中/简体/繁体 only if genuinely needed? No, translate them!
            han_leaks.append((k, lv))

    if empty_vals:
        errors.append(f"[{code}] Empty values ({len(empty_vals)}): {empty_vals[:5]}")
    if emoji_vals:
        errors.append(f"[{code}] Unicode emoji found ({len(emoji_vals)}): {emoji_vals[:5]}")
    if fmt_mismatches:
        sample = "; ".join(f"{k}: expected {ms}, got {ls}" for k, ms, ls in fmt_mismatches[:5])
        errors.append(f"[{code}] Format specifier mismatch ({len(fmt_mismatches)}): {sample}")
    if han_leaks:
        sample = "; ".join(f"{k}={v!r}" for k, v in han_leaks[:5])
        errors.append(f"[{code}] Untranslated Han characters ({len(han_leaks)}): {sample}")

    return errors


def main() -> int:
    targets = sys.argv[1:] if len(sys.argv) > 1 else SUPPORTED_LOCALES
    master_path = os.path.join(LOC_ROOT, "zh-Hans.lproj", "Localizable.strings")
    master = load_strings(master_path)
    print(f"Master zh-Hans: {len(master)} keys")

    all_errors = []
    for code in targets:
        errs = check_locale(code, master)
        if errs:
            all_errors.extend(errs)
            for e in errs:
                print("FAIL:", e)
        else:
            print(f"OK: {code} ({len(master)} keys verified)")

    if all_errors:
        print(f"\nVerification FAILED with {len(all_errors)} issue(s).")
        return 1
    print(f"\nAll {len(targets)} locale(s) PASSED 100% verification.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
