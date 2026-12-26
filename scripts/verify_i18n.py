#!/usr/bin/env python3
"""Verify Donby localization catalogs for syntax, key parity, format specifiers, and cleanliness."""
import json
import os
import re
import shutil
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


_SIMPLE_ESCAPES = {
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
    "\\": "\\",
    '"': '"',
    "'": "'",
}
_UNQUOTED_TOKEN_RE = re.compile(r"[A-Za-z0-9_.$:/-]+")


def parse_strings_file(path: str) -> dict[str, str]:
    """Pure-Python Apple .strings parser used on non-macOS CI where plutil is unavailable."""
    with open(path, "rb") as f:
        raw = f.read()

    if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
        text = raw.decode("utf-16")
    elif raw.startswith(b"\xef\xbb\xbf"):
        text = raw.decode("utf-8-sig")
    else:
        text = raw.decode("utf-8")

    n = len(text)
    i = 0

    def skip_ws_and_comments(idx: int) -> int:
        while idx < n:
            ch = text[idx]
            if ch in " \t\r\n":
                idx += 1
            elif text.startswith("//", idx):
                nl = text.find("\n", idx + 2)
                idx = n if nl == -1 else nl + 1
            elif text.startswith("/*", idx):
                end = text.find("*/", idx + 2)
                if end == -1:
                    raise ValueError(f"Unterminated block comment at offset {idx}")
                idx = end + 2
            else:
                break
        return idx

    def parse_atom(idx: int) -> tuple[str, int]:
        if idx >= n:
            raise ValueError(f"Unexpected EOF at offset {idx}")
        if text[idx] != '"':
            m = _UNQUOTED_TOKEN_RE.match(text, idx)
            if not m:
                raise ValueError(f"Expected string at offset {idx}, got {text[idx]!r}")
            return m.group(0), m.end()

        idx += 1
        out: list[str] = []
        while idx < n:
            ch = text[idx]
            if ch == '"':
                return "".join(out), idx + 1
            if ch == "\\":
                idx += 1
                if idx >= n:
                    raise ValueError("Unterminated escape sequence at EOF")
                esc = text[idx]
                if esc in _SIMPLE_ESCAPES:
                    out.append(_SIMPLE_ESCAPES[esc])
                    idx += 1
                elif esc in ("U", "u"):
                    hex_digits = text[idx + 1 : idx + 5]
                    if len(hex_digits) < 4 or not all(c in "0123456789abcdefABCDEF" for c in hex_digits):
                        raise ValueError(f"Invalid unicode escape at offset {idx}")
                    out.append(chr(int(hex_digits, 16)))
                    idx += 5
                elif "0" <= esc <= "7":
                    oct_end = idx + 1
                    while oct_end < min(n, idx + 3) and "0" <= text[oct_end] <= "7":
                        oct_end += 1
                    out.append(chr(int(text[idx:oct_end], 8)))
                    idx = oct_end
                else:
                    out.append(esc)
                    idx += 1
            else:
                out.append(ch)
                idx += 1
        raise ValueError("Unterminated quoted string at EOF")

    result: dict[str, str] = {}
    while True:
        i = skip_ws_and_comments(i)
        if i >= n:
            break
        key, i = parse_atom(i)
        i = skip_ws_and_comments(i)
        if i >= n:
            raise ValueError(f"Unexpected EOF after key {key!r}")
        if text[i] == ";":
            result[key] = key
            i += 1
            continue
        if text[i] != "=":
            raise ValueError(f"Expected '=' after key {key!r} at offset {i}, got {text[i]!r}")
        i = skip_ws_and_comments(i + 1)
        val, i = parse_atom(i)
        i = skip_ws_and_comments(i)
        if i >= n or text[i] != ";":
            got = text[i] if i < n else "EOF"
            raise ValueError(f"Expected ';' after value for {key!r} at offset {i}, got {got!r}")
        result[key] = val
        i += 1
    return result


def load_strings(path: str) -> dict[str, str]:
    plutil = None if os.environ.get("DONBY_VERIFY_I18N_NO_PLUTIL") == "1" else shutil.which("plutil")
    if plutil:
        subprocess.run([plutil, "-lint", path], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        raw = subprocess.check_output([plutil, "-convert", "json", "-o", "-", path])
        return json.loads(raw.decode("utf-8"))
    return parse_strings_file(path)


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
    except (ValueError, UnicodeDecodeError) as e:
        return [f"[{code}] .strings parse failed: {e}"]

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
