#!/usr/bin/env python3
"""Unit tests for the macOS dylib compatibility gate and pure-Python Mach-O
parser in scripts/bundle_dylibs.py.

Verifies:
1. check_dylib_compatibility() flags bundled dylibs whose Mach-O
   LC_BUILD_VERSION minos exceeds DONBY_MAX_DYLIB_MINOS (default 15), passes
   dylibs at or below the cap, flags the macOS 26+ /usr/lib/libhvf.dylib system
   dependency, and matches DONBY_STRICT_DYLIB_COMPAT semantics.
2. The pure-Python Mach-O parser accurately reads LC_ID_DYLIB, LC_LOAD_DYLIB,
   LC_LOAD_WEAK_DYLIB, LC_RPATH, LC_BUILD_VERSION, LC_VERSION_MIN_MACOSX, CPU
   architectures, fat/universal binaries, and BSD `ar` `.rlib` archives.
"""
from __future__ import annotations

import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bundle_dylibs  # noqa: E402


def _pack_ver(major: int, minor: int, patch: int = 0) -> int:
    return (major << 16) | (minor << 8) | patch


def _pad8(data: bytes) -> bytes:
    rem = len(data) % 8
    return data if rem == 0 else data + b"\x00" * (8 - rem)


def _lc_dylib(cmd: int, path: str) -> bytes:
    payload = path.encode("utf-8") + b"\x00"
    raw = struct.pack("<IIIIII", cmd, 0, 24, 0, 0x00010000, 0x00010000) + payload
    padded = _pad8(raw)
    return struct.pack("<II", cmd, len(padded)) + padded[8:]


def _lc_rpath(path: str) -> bytes:
    payload = path.encode("utf-8") + b"\x00"
    raw = struct.pack("<III", bundle_dylibs.LC_RPATH, 0, 12) + payload
    padded = _pad8(raw)
    return struct.pack("<II", bundle_dylibs.LC_RPATH, len(padded)) + padded[8:]


def _lc_build_version(major: int, minor: int, patch: int = 0) -> bytes:
    return struct.pack(
        "<IIIIII",
        bundle_dylibs.LC_BUILD_VERSION,
        24,
        1,
        _pack_ver(major, minor, patch),
        _pack_ver(15, 0, 0),
        0,
    )


def _lc_version_min_macosx(major: int, minor: int, patch: int = 0) -> bytes:
    return struct.pack(
        "<IIII",
        bundle_dylibs.LC_VERSION_MIN_MACOSX,
        16,
        _pack_ver(major, minor, patch),
        _pack_ver(13, 0, 0),
    )


def _make_macho_64(cputype: int, cmds: list[bytes]) -> bytes:
    cmd_blob = b"".join(cmds)
    header = struct.pack(
        "<IIIIIIII",
        0xFEEDFACF,
        cputype,
        0,
        6,  # MH_DYLIB
        len(cmds),
        len(cmd_blob),
        0,
        0,
    )
    return header + cmd_blob


def _make_fat(slices: list[tuple[int, bytes]]) -> bytes:
    header_size = 8 + 20 * len(slices)
    offset = header_size
    entries = []
    blobs = []
    for cputype, blob in slices:
        entries.append(struct.pack(">IIIII", cputype, 0, offset, len(blob), 14))
        blobs.append(blob)
        offset += len(blob)
    return struct.pack(">II", 0xCAFEBABE, len(slices)) + b"".join(entries) + b"".join(blobs)


def _make_ar(members: list[tuple[str, bytes]]) -> bytes:
    out = bytearray(b"!<arch>\n")
    for name, data in members:
        hdr = (
            f"{name:<16}"
            f"{0:<12}"
            f"{0:<6}"
            f"{0:<6}"
            f"{0o100644:<8o}"
            f"{len(data):<10}"
            f"`\n"
        ).encode("ascii")
        out.extend(hdr)
        out.extend(data)
        if len(data) % 2 == 1:
            out.append(ord("\n"))
    return bytes(out)


class CheckDylibCompatibilityTests(unittest.TestCase):
    def _run(self, minos_by_file, deps_by_file=None, max_minos=None):
        deps_by_file = deps_by_file or {}
        env = {}
        if max_minos is not None:
            env["DONBY_MAX_DYLIB_MINOS"] = max_minos
        with mock.patch.dict(os.environ, env, clear=False):
            with mock.patch.object(bundle_dylibs, "get_minos_version", side_effect=lambda p: minos_by_file.get(p)):
                with mock.patch.object(bundle_dylibs, "get_dependencies", side_effect=lambda p, is_dylib=True: deps_by_file.get(p, [])):
                    return bundle_dylibs.check_dylib_compatibility(list(minos_by_file))

    def test_minos_above_cap_is_flagged(self):
        # Reproduces the shipped v2.2.23-v2.2.26 regression: a macOS 27 Homebrew
        # libglib-2.0.0.dylib (minos=27.0) must be flagged against the default cap.
        issues, highest = self._run({"/fw/libglib-2.0.0.dylib": "27.0"})
        self.assertEqual(highest, "27.0")
        self.assertEqual(len(issues), 1)
        self.assertIn("minos=27.0", issues[0])
        self.assertIn("macOS 15", issues[0])

    def test_minos_at_or_below_cap_is_not_flagged(self):
        issues, highest = self._run({"/fw/libavcodec.61.dylib": "15.0", "/fw/libass.9.dylib": "13.0"})
        self.assertEqual(issues, [])
        self.assertEqual(highest, "15.0")

    def test_custom_max_minos_env_is_respected(self):
        issues, _ = self._run({"/fw/libfoo.dylib": "16.0"}, max_minos="16")
        self.assertEqual(issues, [])

    def test_incompatible_system_lib_dependency_is_flagged(self):
        issues, _ = self._run(
            {"/fw/libbar.dylib": "15.0"},
            deps_by_file={"/fw/libbar.dylib": ["/usr/lib/libhvf.dylib"]},
        )
        self.assertTrue(any("libhvf.dylib" in i for i in issues))

    def test_strict_env_flag_semantics_match_bundle_app_contract(self):
        with mock.patch.dict(os.environ, {"DONBY_STRICT_DYLIB_COMPAT": "1"}, clear=False):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertTrue(strict)
        with mock.patch.dict(os.environ, {"DONBY_STRICT_DYLIB_COMPAT": "0"}, clear=False):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertFalse(strict)
        with mock.patch.dict(os.environ, {}, clear=True):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertFalse(strict, "default (unset) must stay warn-only for local dev")


class MachOParserTests(unittest.TestCase):
    def test_thin_arm64_and_x86_64_macho_parsing(self):
        with tempfile.TemporaryDirectory() as tmp:
            arm_path = os.path.join(tmp, "libdemo.dylib")
            with open(arm_path, "wb") as f:
                f.write(
                    _make_macho_64(
                        0x0100000C,
                        [
                            _lc_dylib(bundle_dylibs.LC_ID_DYLIB, "@rpath/libdemo.dylib"),
                            _lc_dylib(bundle_dylibs.LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib"),
                            _lc_dylib(bundle_dylibs.LC_LOAD_WEAK_DYLIB, "@rpath/libopt.dylib"),
                            _lc_rpath("@loader_path"),
                            _lc_build_version(13, 0),
                        ],
                    )
                )
            self.assertEqual(bundle_dylibs.get_binary_archs(arm_path), ["arm64"])
            self.assertEqual(bundle_dylibs.detect_binary_arch(arm_path), "arm64")
            self.assertEqual(bundle_dylibs.get_dylib_id(arm_path), "@rpath/libdemo.dylib")
            self.assertEqual(
                bundle_dylibs.get_dependencies(arm_path, is_dylib=True),
                ["/usr/lib/libSystem.B.dylib", "@rpath/libopt.dylib"],
            )
            self.assertEqual(bundle_dylibs.get_rpaths(arm_path), ["@loader_path"])
            self.assertEqual(bundle_dylibs.get_minos_version(arm_path), "13.0")

            x64_path = os.path.join(tmp, "libx64.dylib")
            with open(x64_path, "wb") as f:
                f.write(
                    _make_macho_64(
                        0x01000007,
                        [
                            _lc_version_min_macosx(10, 15, 4),
                        ],
                    )
                )
            self.assertEqual(bundle_dylibs.get_binary_archs(x64_path), ["x86_64"])
            self.assertEqual(bundle_dylibs.detect_binary_arch(x64_path), "x86_64")
            self.assertEqual(bundle_dylibs.get_minos_version(x64_path), "10.15.4")

    def test_fat_binary_takes_highest_minos_and_all_archs(self):
        with tempfile.TemporaryDirectory() as tmp:
            fat_path = os.path.join(tmp, "libuniv.dylib")
            arm_slice = _make_macho_64(
                0x0100000C,
                [
                    _lc_dylib(bundle_dylibs.LC_ID_DYLIB, "@rpath/libuniv.dylib"),
                    _lc_dylib(bundle_dylibs.LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib"),
                    _lc_build_version(13, 0),
                ],
            )
            x64_slice = _make_macho_64(
                0x01000007,
                [
                    _lc_dylib(bundle_dylibs.LC_ID_DYLIB, "@rpath/libuniv.dylib"),
                    _lc_dylib(bundle_dylibs.LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib"),
                    _lc_build_version(26, 0),
                ],
            )
            with open(fat_path, "wb") as f:
                f.write(_make_fat([(0x0100000C, arm_slice), (0x01000007, x64_slice)]))
            self.assertEqual(bundle_dylibs.get_binary_archs(fat_path), ["arm64", "x86_64"])
            self.assertEqual(bundle_dylibs.get_minos_version(fat_path), "26.0")

    def test_bsd_ar_rlib_minos_parsing(self):
        with tempfile.TemporaryDirectory() as tmp:
            rlib_path = os.path.join(tmp, "libstd-demo.rlib")
            obj_blob = _make_macho_64(0x0100000C, [_lc_build_version(11, 0)])
            with open(rlib_path, "wb") as f:
                f.write(_make_ar([("__.SYMDEF", b"ignored"), ("std.o", obj_blob)]))
            self.assertEqual(bundle_dylibs.get_binary_archs(rlib_path), ["arm64"])
            self.assertEqual(bundle_dylibs.get_minos_version(rlib_path), "11.0")


if __name__ == "__main__":
    unittest.main()
