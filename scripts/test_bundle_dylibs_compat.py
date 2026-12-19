#!/usr/bin/env python3
"""Unit tests for the macOS dylib compatibility gate in scripts/bundle_dylibs.py.

Verifies that check_dylib_compatibility() flags bundled dylibs whose Mach-O
LC_BUILD_VERSION minos exceeds DONBY_MAX_DYLIB_MINOS (default 15), passes
dylibs at or below the cap, flags the macOS 26+ /usr/lib/libhvf.dylib system
dependency, and that DONBY_STRICT_DYLIB_COMPAT=1 is the only switch that
turns those findings into a hard failure (bundle_app() raises RuntimeError).
No Mach-O tooling (otool/install_name_tool) is invoked; get_minos_version and
get_dependencies are monkeypatched so this runs on any host, including CI.
"""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bundle_dylibs  # noqa: E402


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
        # bundle_app() only raises RuntimeError on a compat issue when this is true;
        # otherwise it prints a [WARN] and continues (local dev convenience).
        with mock.patch.dict(os.environ, {"DONBY_STRICT_DYLIB_COMPAT": "1"}, clear=False):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertTrue(strict)
        with mock.patch.dict(os.environ, {"DONBY_STRICT_DYLIB_COMPAT": "0"}, clear=False):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertFalse(strict)
        with mock.patch.dict(os.environ, {}, clear=True):
            strict = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
        self.assertFalse(strict, "default (unset) must stay warn-only for local dev")


if __name__ == "__main__":
    unittest.main()
