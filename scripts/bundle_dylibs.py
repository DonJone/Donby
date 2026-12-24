#!/usr/bin/env python3
"""
Recursively bundle non-system Homebrew dylibs (FFmpeg, libass, etc.) into
Donby.app/Contents/Frameworks and rewrite Mach-O install names to @rpath.
"""

from collections import deque
from concurrent.futures import ThreadPoolExecutor
import os
import re
import shutil
import subprocess
import sys

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
FALLBACK_LIB_DIRS = ("/opt/homebrew/lib", "/usr/local/lib")
INCOMPATIBLE_SYSTEM_LIBS = ("/usr/lib/libhvf.dylib",)
DEFAULT_MAX_DYLIB_MINOS_MAJOR = 15


def run_cmd(cmd: list[str]) -> str:
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    return res.stdout


def is_system_lib(path: str) -> bool:
    return path.startswith(SYSTEM_PREFIXES)


def get_rpaths(binary_path: str) -> list[str]:
    out = run_cmd(["otool", "-l", binary_path])
    rpaths: list[str] = []
    lines = out.splitlines()
    for idx, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for sub in lines[idx + 1 : idx + 6]:
                sub = sub.strip()
                if sub.startswith("path "):
                    rpath = sub.split(" ", 1)[1].rsplit(" (offset", 1)[0].strip()
                    rpaths.append(rpath)
                    break
    return rpaths


def get_dependencies(binary_path: str, is_dylib: bool) -> list[str]:
    out = run_cmd(["otool", "-L", binary_path])
    lines = [ln.strip() for ln in out.splitlines()[1:] if ln.strip()]
    deps: list[str] = []
    for idx, line in enumerate(lines):
        raw = line.split(" (", 1)[0].strip()
        if is_dylib and idx == 0:
            # First entry of a dylib's otool -L output is LC_ID_DYLIB.
            continue
        deps.append(raw)
    return deps


def detect_binary_arch(binary_path: str) -> str:
    try:
        out = run_cmd(["file", binary_path])
        if "x86_64" in out and "arm64" not in out:
            return "x86_64"
    except Exception:
        pass
    return "arm64"


def get_fallback_lib_dirs(main_bin: str) -> tuple[str, ...]:
    dirs: list[str] = []
    explicit = os.environ.get("DONBY_DEPS_PREFIX") or os.environ.get("HOMEBREW_PREFIX")
    if explicit:
        dirs.append(os.path.join(explicit, "lib"))
    if detect_binary_arch(main_bin) == "x86_64":
        dirs.extend(["/usr/local/lib", "/opt/homebrew/lib"])
    else:
        dirs.extend(["/opt/homebrew/lib", "/usr/local/lib"])
    return tuple(dict.fromkeys(dirs))


def resolve_dep_path(
    raw_dep: str,
    loader_path: str,
    exec_dir: str,
    rpaths: list[str],
    fallback_lib_dirs: tuple[str, ...] = FALLBACK_LIB_DIRS,
) -> str:
    if raw_dep.startswith("/"):
        if os.path.exists(raw_dep):
            return os.path.realpath(raw_dep)
        raise FileNotFoundError(f"Missing absolute library dependency: {raw_dep}")

    loader_dir = os.path.dirname(loader_path)
    if raw_dep.startswith("@loader_path/"):
        cand = os.path.join(loader_dir, raw_dep[len("@loader_path/") :])
        if os.path.exists(cand):
            return os.path.realpath(cand)
    elif raw_dep.startswith("@executable_path/"):
        cand = os.path.join(exec_dir, raw_dep[len("@executable_path/") :])
        if os.path.exists(cand):
            return os.path.realpath(cand)
    elif raw_dep.startswith("@rpath/"):
        sub = raw_dep[len("@rpath/") :]
        search_dirs: list[str] = []
        for rp in rpaths:
            if rp.startswith("@loader_path"):
                rp = rp.replace("@loader_path", loader_dir, 1)
            elif rp.startswith("@executable_path"):
                rp = rp.replace("@executable_path", exec_dir, 1)
            search_dirs.append(rp)
        search_dirs.extend([loader_dir, *fallback_lib_dirs])
        for d in search_dirs:
            cand = os.path.join(d, sub)
            if os.path.exists(cand):
                return os.path.realpath(cand)

    raise FileNotFoundError(f"Unable to resolve '{raw_dep}' referenced by {loader_path}")


def ensure_rpath(binary_path: str, target_rpath: str) -> None:
    existing = get_rpaths(binary_path)
    if target_rpath not in existing:
        subprocess.run(
            ["install_name_tool", "-add_rpath", target_rpath, binary_path],
            check=True,
        )


def get_dylib_id(dylib_path: str) -> str:
    out = run_cmd(["otool", "-D", dylib_path])
    lines = [ln.strip() for ln in out.splitlines() if ln.strip()]
    return lines[1] if len(lines) >= 2 else ""


def is_cached_dylib_valid(dest_path: str, real_src: str) -> bool:
    if not os.path.exists(dest_path):
        return False
    try:
        src_st = os.stat(real_src)
        dst_st = os.stat(dest_path)
    except OSError:
        return False
    if int(src_st.st_mtime) != int(dst_st.st_mtime):
        return False
    expected_id = f"@rpath/{os.path.basename(dest_path)}"
    if get_dylib_id(dest_path) != expected_id:
        return False
    for dep in get_dependencies(dest_path, is_dylib=True):
        if not is_system_lib(dep) and not dep.startswith("@rpath/"):
            return False
    return True


def get_minos_version(binary_path: str) -> str | None:
    out = run_cmd(["otool", "-l", binary_path])
    m = re.search(r"cmd LC_BUILD_VERSION.*?minos ([0-9.]+)", out, re.S)
    if m:
        return m.group(1)
    m = re.search(r"cmd LC_VERSION_MIN_MACOSX.*?version ([0-9.]+)", out, re.S)
    if m:
        return m.group(1)
    return None


def check_dylib_compatibility(bundled_files: list[str]) -> tuple[list[str], str]:
    max_allowed_major = int(
        os.environ.get("DONBY_MAX_DYLIB_MINOS", str(DEFAULT_MAX_DYLIB_MINOS_MAJOR))
    )
    issues: list[str] = []
    highest_minos_tuple = (0, 0)
    highest_minos_str = "unknown"

    for dylib in bundled_files:
        name = os.path.basename(dylib)
        minos = get_minos_version(dylib)
        if minos:
            parts = tuple(int(p) for p in minos.split(".")[:2])
            if parts > highest_minos_tuple:
                highest_minos_tuple = parts
                highest_minos_str = minos
            if parts[0] > max_allowed_major:
                issues.append(f"{name}: minos={minos} (> macOS {max_allowed_major})")

        for dep in get_dependencies(dylib, is_dylib=True):
            if dep in INCOMPATIBLE_SYSTEM_LIBS:
                issues.append(f"{name}: links {dep} (unavailable on macOS <= 15)")

    return issues, highest_minos_str


def bundle_app(app_path: str) -> None:
    app_path = os.path.abspath(app_path)
    exec_dir = os.path.join(app_path, "Contents", "MacOS")
    main_bin = os.path.join(exec_dir, "Donby")
    frameworks_dir = os.path.join(app_path, "Contents", "Frameworks")

    if not os.path.isfile(main_bin):
        raise FileNotFoundError(f"Executable not found: {main_bin}")

    fallback_lib_dirs = get_fallback_lib_dirs(main_bin)
    os.makedirs(frameworks_dir, exist_ok=True)

    # real_source_path -> bundled filename inside Contents/Frameworks
    bundled_by_realpath: dict[str, str] = {}
    dirty_dylibs: set[str] = set()
    kept_dylib_names: set[str] = set()

    queue: deque[tuple[str, str, bool]] = deque()
    # tuple: (target_binary_to_patch, origin_binary_for_resolving, is_dylib)
    queue.append((main_bin, main_bin, False))
    processed_targets: set[str] = set()

    while queue:
        target_bin, origin_bin, is_dylib = queue.popleft()
        if target_bin in processed_targets:
            continue
        processed_targets.add(target_bin)

        origin_rpaths = get_rpaths(origin_bin)
        deps = get_dependencies(target_bin, is_dylib=is_dylib)

        patch_args: list[str] = []
        if is_dylib:
            dylib_name = os.path.basename(target_bin)
            expected_id = f"@rpath/{dylib_name}"
            if get_dylib_id(target_bin) != expected_id:
                patch_args.extend(["-id", expected_id])

        for raw_dep in deps:
            if is_system_lib(raw_dep):
                continue
            if is_dylib and raw_dep.startswith("@rpath/"):
                cand_name = raw_dep[len("@rpath/") :]
                cand_in_fw = os.path.join(frameworks_dir, cand_name)
                if os.path.exists(cand_in_fw):
                    kept_dylib_names.add(cand_name)
                    if cand_in_fw not in processed_targets:
                        queue.append((cand_in_fw, cand_in_fw, True))
                    continue

            real_src = resolve_dep_path(raw_dep, origin_bin, exec_dir, origin_rpaths, fallback_lib_dirs)
            canonical_name = bundled_by_realpath.get(real_src)
            if canonical_name is None:
                canonical_name = os.path.basename(real_src)
                dest_path = os.path.join(frameworks_dir, canonical_name)
                kept_dylib_names.add(canonical_name)
                bundled_by_realpath[real_src] = canonical_name
                if is_cached_dylib_valid(dest_path, real_src):
                    # Walk cached dylib's @rpath closure so transitive libs stay marked as kept
                    for sub_dep in get_dependencies(dest_path, is_dylib=True):
                        if sub_dep.startswith("@rpath/"):
                            sub_name = sub_dep[len("@rpath/") :]
                            sub_dest = os.path.join(frameworks_dir, sub_name)
                            if os.path.exists(sub_dest) and sub_dest not in processed_targets:
                                kept_dylib_names.add(sub_name)
                                queue.append((sub_dest, sub_dest, True))
                else:
                    shutil.copy2(real_src, dest_path)
                    os.chmod(dest_path, 0o755)
                    dirty_dylibs.add(dest_path)
                    queue.append((dest_path, real_src, True))

            new_ref = f"@rpath/{canonical_name}"
            if raw_dep != new_ref:
                patch_args.extend(["-change", raw_dep, new_ref])

        if patch_args:
            subprocess.run(["install_name_tool", *patch_args, target_bin], check=True)
            if is_dylib:
                # Preserve source mtime on patched dylib so subsequent builds detect cache hit
                src_match = next((s for s, n in bundled_by_realpath.items() if n == os.path.basename(target_bin)), None)
                if src_match and os.path.exists(src_match):
                    st = os.stat(src_match)
                    os.utime(target_bin, (st.st_atime, st.st_mtime))
                dirty_dylibs.add(target_bin)

    ensure_rpath(main_bin, "@executable_path/../Frameworks")

    # Prune any stale dylibs left over from previous Homebrew versions
    for fname in os.listdir(frameworks_dir):
        if fname.endswith(".dylib") and fname not in kept_dylib_names:
            try:
                os.remove(os.path.join(frameworks_dir, fname))
            except OSError:
                pass

    # Re-sign only newly copied/modified dylibs in parallel (preserving source mtime)
    if dirty_dylibs:
        def sign_one(path: str) -> None:
            st = os.stat(path)
            subprocess.run(["codesign", "--force", "--sign", "-", path], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            os.utime(path, (st.st_atime, st.st_mtime))

        with ThreadPoolExecutor(max_workers=min(8, len(dirty_dylibs))) as pool:
            list(pool.map(sign_one, sorted(dirty_dylibs)))

    bundled_files = sorted(
        os.path.join(frameworks_dir, f)
        for f in os.listdir(frameworks_dir)
        if f.endswith(".dylib")
    )

    # Verify zero external Homebrew/local references remain
    leaked: list[str] = []
    for check_bin, is_dylib in [(main_bin, False)] + [(d, True) for d in bundled_files]:
        for dep in get_dependencies(check_bin, is_dylib=is_dylib):
            if not is_system_lib(dep) and not dep.startswith("@rpath/"):
                leaked.append(f"{os.path.basename(check_bin)} -> {dep}")
    if leaked:
        raise RuntimeError("Unbundled non-system dependencies remain:\n" + "\n".join(leaked))

    compat_issues, highest_minos = check_dylib_compatibility(bundled_files)
    strict_compat = os.environ.get("DONBY_STRICT_DYLIB_COMPAT", "0") == "1"
    if compat_issues:
        preview = "\n".join(f"  - {item}" for item in compat_issues[:10])
        more = (
            f"\n  ... and {len(compat_issues) - 10} more"
            if len(compat_issues) > 10
            else ""
        )
        msg = (
            f"Bundled dylibs are incompatible with older macOS releases "
            f"(highest minos={highest_minos}, {len(compat_issues)} issue(s)):\n"
            f"{preview}{more}"
        )
        if strict_compat:
            raise RuntimeError(
                msg
                + "\nRefusing to package release artifacts from host dylibs built for a newer macOS. "
                + "Build release packages on macOS 15 CI or pass DONBY_STRICT_DYLIB_COMPAT=0 for local-only testing."
            )
        print(f"==> [WARN] {msg}", file=sys.stderr)

    reused = len(bundled_files) - len(dirty_dylibs)
    print(
        f"==> Bundled {len(bundled_files)} standalone dylibs into Contents/Frameworks "
        f"({reused} cached, {len(dirty_dylibs)} updated, highest minos={highest_minos})"
    )


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} /path/to/Donby.app", file=sys.stderr)
        sys.exit(1)
    bundle_app(sys.argv[1])
