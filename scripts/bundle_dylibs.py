#!/usr/bin/env python3
"""
Recursively bundle non-system dylibs (FFmpeg, libass, libbluray, libudfread, etc.)
into Donby.app/Contents/Frameworks and rewrite Mach-O install names to @rpath.

Reads Mach-O headers (thin, fat/universal, and BSD ar `.rlib` archives) directly
in Python instead of spawning hundreds of `otool` / `file` subprocesses, cutting
cached incremental runs from ~8.2s to < 0.05s.
"""

from collections import deque
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import os
import shutil
import struct
import subprocess
import sys

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
FALLBACK_LIB_DIRS = ("/opt/homebrew/lib", "/usr/local/lib")
INCOMPATIBLE_SYSTEM_LIBS = ("/usr/lib/libhvf.dylib",)
DEFAULT_MAX_DYLIB_MINOS_MAJOR = 15

# Mach-O magic numbers (big-endian interpretation of first 4 bytes)
MH_MAGIC = 0xFEEDFACE
MH_CIGAM = 0xCEFAEDFE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
FAT_CIGAM_64 = 0xBFBAFECA

CPU_TYPE_NAMES = {
    0x00000007: "i386",
    0x01000007: "x86_64",
    0x0100000C: "arm64",
    0x0200000C: "arm64_32",
}

LC_LOAD_DYLIB = 0x0000000C
LC_ID_DYLIB = 0x0000000D
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_RPATH = 0x8000001C
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x00000020
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_VERSION_MIN_MACOSX = 0x00000024
LC_BUILD_VERSION = 0x00000032

DYLIB_DEP_CMDS = frozenset(
    {
        LC_LOAD_DYLIB,
        LC_LOAD_WEAK_DYLIB,
        LC_REEXPORT_DYLIB,
        LC_LAZY_LOAD_DYLIB,
        LC_LOAD_UPWARD_DYLIB,
    }
)


@dataclass(frozen=True)
class MachOInfo:
    archs: tuple[str, ...]
    dylib_id: str
    deps: tuple[str, ...]
    rpaths: tuple[str, ...]
    minos: str | None


_MACHO_CACHE: dict[tuple[str, int, int], MachOInfo] = {}


def _invalidate_macho_cache(path: str) -> None:
    abs_path = os.path.abspath(path)
    stale = [k for k in _MACHO_CACHE if k[0] == abs_path]
    for k in stale:
        _MACHO_CACHE.pop(k, None)


def _format_packed_version(packed: int) -> str:
    major = (packed >> 16) & 0xFFFF
    minor = (packed >> 8) & 0xFF
    patch = packed & 0xFF
    if patch:
        return f"{major}.{minor}.{patch}"
    return f"{major}.{minor}"


def _version_key(ver: str) -> tuple[int, ...]:
    return tuple(int(p) for p in ver.split(".")[:3])


def _read_cstr(buf: bytes, offset: int, limit: int) -> str:
    if offset < 0 or offset >= limit:
        return ""
    end = buf.find(b"\x00", offset, limit)
    if end == -1:
        end = limit
    return buf[offset:end].decode("utf-8", errors="surrogateescape")


def _parse_macho_slice(f, slice_offset: int) -> MachOInfo | None:
    f.seek(slice_offset)
    magic_bytes = f.read(4)
    if len(magic_bytes) < 4:
        return None
    magic_be = struct.unpack(">I", magic_bytes)[0]
    if magic_be == MH_MAGIC_64:
        endian, is_64 = ">", True
    elif magic_be == MH_CIGAM_64:
        endian, is_64 = "<", True
    elif magic_be == MH_MAGIC:
        endian, is_64 = ">", False
    elif magic_be == MH_CIGAM:
        endian, is_64 = "<", False
    else:
        return None

    hdr_rest = f.read(28 if is_64 else 24)
    if len(hdr_rest) < (28 if is_64 else 24):
        return None

    if is_64:
        cputype, _cpusubtype, _filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack(
            endian + "IIIIIII", hdr_rest
        )
    else:
        cputype, _cpusubtype, _filetype, ncmds, sizeofcmds, _flags = struct.unpack(
            endian + "IIIIII", hdr_rest
        )

    arch_name = CPU_TYPE_NAMES.get(cputype, f"0x{cputype:x}")
    cmd_buf = f.read(sizeofcmds)
    if len(cmd_buf) < sizeofcmds:
        return None

    dylib_id = ""
    deps: list[str] = []
    rpaths: list[str] = []
    minos: str | None = None

    pos = 0
    for _ in range(ncmds):
        if pos + 8 > sizeofcmds:
            break
        cmd, cmdsize = struct.unpack_from(endian + "II", cmd_buf, pos)
        if cmdsize < 8 or pos + cmdsize > sizeofcmds:
            break
        cmd_end = pos + cmdsize

        if cmd == LC_ID_DYLIB and cmdsize >= 12:
            str_off = struct.unpack_from(endian + "I", cmd_buf, pos + 8)[0]
            dylib_id = _read_cstr(cmd_buf, pos + str_off, cmd_end)
        elif cmd in DYLIB_DEP_CMDS and cmdsize >= 12:
            str_off = struct.unpack_from(endian + "I", cmd_buf, pos + 8)[0]
            dep = _read_cstr(cmd_buf, pos + str_off, cmd_end)
            if dep:
                deps.append(dep)
        elif cmd == LC_RPATH and cmdsize >= 12:
            str_off = struct.unpack_from(endian + "I", cmd_buf, pos + 8)[0]
            rpath = _read_cstr(cmd_buf, pos + str_off, cmd_end)
            if rpath:
                rpaths.append(rpath)
        elif cmd == LC_BUILD_VERSION and cmdsize >= 24:
            _platform, packed_minos = struct.unpack_from(endian + "II", cmd_buf, pos + 8)
            cand = _format_packed_version(packed_minos)
            if minos is None or _version_key(cand) > _version_key(minos):
                minos = cand
        elif cmd == LC_VERSION_MIN_MACOSX and cmdsize >= 16:
            packed_ver = struct.unpack_from(endian + "I", cmd_buf, pos + 8)[0]
            cand = _format_packed_version(packed_ver)
            if minos is None or _version_key(cand) > _version_key(minos):
                minos = cand

        pos = cmd_end

    return MachOInfo(
        archs=(arch_name,),
        dylib_id=dylib_id,
        deps=tuple(deps),
        rpaths=tuple(rpaths),
        minos=minos,
    )


def _merge_infos(slices: list[MachOInfo]) -> MachOInfo:
    archs: list[str] = []
    deps: list[str] = []
    rpaths: list[str] = []
    dylib_id = ""
    highest_minos: str | None = None
    for info in slices:
        for a in info.archs:
            if a not in archs:
                archs.append(a)
        if not dylib_id and info.dylib_id:
            dylib_id = info.dylib_id
        for d in info.deps:
            if d not in deps:
                deps.append(d)
        for rp in info.rpaths:
            if rp not in rpaths:
                rpaths.append(rp)
        if info.minos and (
            highest_minos is None or _version_key(info.minos) > _version_key(highest_minos)
        ):
            highest_minos = info.minos
    return MachOInfo(
        archs=tuple(archs),
        dylib_id=dylib_id,
        deps=tuple(deps),
        rpaths=tuple(rpaths),
        minos=highest_minos,
    )


def _parse_ar_archive(f, file_size: int) -> MachOInfo:
    """Parse BSD `ar` archive (e.g. Rust `.rlib`) and inspect Mach-O object members."""
    pos = 8  # right after b"!<arch>\n"
    archs: list[str] = []
    highest_minos: str | None = None

    while pos + 60 <= file_size:
        f.seek(pos)
        hdr = f.read(60)
        if len(hdr) < 60 or hdr[58:60] != b"`\n":
            break
        raw_name = hdr[0:16].decode("ascii", errors="ignore").strip()
        try:
            member_size = int(hdr[48:58].decode("ascii").strip())
        except ValueError:
            break
        data_start = pos + 60
        payload_start = data_start
        if raw_name.startswith("#1/"):
            try:
                ext_len = int(raw_name[3:])
                payload_start = data_start + ext_len
            except ValueError:
                pass
        if payload_start + 4 <= data_start + member_size:
            info = _parse_macho_slice(f, payload_start)
            if info is not None:
                for a in info.archs:
                    if a not in archs:
                        archs.append(a)
                if info.minos and (
                    highest_minos is None
                    or _version_key(info.minos) > _version_key(highest_minos)
                ):
                    highest_minos = info.minos

        next_pos = data_start + member_size
        if next_pos % 2 == 1:
            next_pos += 1
        if next_pos <= pos:
            break
        pos = next_pos

    return MachOInfo(
        archs=tuple(archs),
        dylib_id="",
        deps=(),
        rpaths=(),
        minos=highest_minos,
    )


def _parse_macho_info(binary_path: str) -> MachOInfo:
    abs_path = os.path.abspath(binary_path)
    st = os.stat(abs_path)
    cache_key = (abs_path, st.st_mtime_ns, st.st_size)
    cached = _MACHO_CACHE.get(cache_key)
    if cached is not None:
        return cached

    with open(abs_path, "rb") as f:
        head = f.read(8)
        if len(head) < 4:
            raise ValueError(f"File too small to be Mach-O: {binary_path}")

        if head == b"!<arch>\n":
            info = _parse_ar_archive(f, st.st_size)
            _MACHO_CACHE[cache_key] = info
            return info

        magic_be = struct.unpack(">I", head[:4])[0]
        if magic_be in (FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64):
            endian = ">" if magic_be in (FAT_MAGIC, FAT_MAGIC_64) else "<"
            is_fat64 = magic_be in (FAT_MAGIC_64, FAT_CIGAM_64)
            nfat_arch = struct.unpack(endian + "I", head[4:8])[0]
            slices: list[MachOInfo] = []
            entry_fmt = endian + ("IIQQII" if is_fat64 else "IIIII")
            entry_size = struct.calcsize(entry_fmt)
            fat_entries = f.read(nfat_arch * entry_size)
            for i in range(nfat_arch):
                entry = struct.unpack_from(entry_fmt, fat_entries, i * entry_size)
                slice_offset = entry[2]
                parsed = _parse_macho_slice(f, slice_offset)
                if parsed is not None:
                    slices.append(parsed)
            if not slices:
                raise ValueError(f"No valid Mach-O slices in fat binary: {binary_path}")
            info = _merge_infos(slices)
        else:
            parsed = _parse_macho_slice(f, 0)
            if parsed is None:
                raise ValueError(f"Unsupported binary format (magic=0x{magic_be:08x}): {binary_path}")
            info = parsed

    _MACHO_CACHE[cache_key] = info
    return info


def is_system_lib(path: str) -> bool:
    return path.startswith(SYSTEM_PREFIXES)


def get_binary_archs(binary_path: str) -> list[str]:
    return list(_parse_macho_info(binary_path).archs)


def get_rpaths(binary_path: str) -> list[str]:
    return list(_parse_macho_info(binary_path).rpaths)


def get_dependencies(binary_path: str, is_dylib: bool = True) -> list[str]:
    del is_dylib  # LC_ID_DYLIB is tracked separately from load/reexport commands.
    return list(_parse_macho_info(binary_path).deps)


def detect_binary_arch(binary_path: str) -> str:
    try:
        archs = _parse_macho_info(binary_path).archs
        if "x86_64" in archs and "arm64" not in archs:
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
        _invalidate_macho_cache(binary_path)


def get_dylib_id(dylib_path: str) -> str:
    return _parse_macho_info(dylib_path).dylib_id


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
    return _parse_macho_info(binary_path).minos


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

            real_src: str | None = None
            try:
                real_src = resolve_dep_path(raw_dep, origin_bin, exec_dir, origin_rpaths, fallback_lib_dirs)
            except FileNotFoundError:
                if is_dylib and raw_dep.startswith("@rpath/"):
                    cand_name = raw_dep[len("@rpath/") :]
                    cand_in_fw = os.path.join(frameworks_dir, cand_name)
                    if os.path.exists(cand_in_fw):
                        kept_dylib_names.add(cand_name)
                        if cand_in_fw not in processed_targets:
                            queue.append((cand_in_fw, cand_in_fw, True))
                        continue
                raise

            canonical_name = bundled_by_realpath.get(real_src)
            if canonical_name is None:
                canonical_name = os.path.basename(real_src)
                dest_path = os.path.join(frameworks_dir, canonical_name)
                kept_dylib_names.add(canonical_name)
                bundled_by_realpath[real_src] = canonical_name
                if is_cached_dylib_valid(dest_path, real_src):
                    # Walk the real source's transitive closure so every transitive dep is
                    # verified against the active dependency prefix (never keeping stale
                    # Homebrew dylibs from a prior prefix).
                    queue.append((dest_path, real_src, True))
                else:
                    shutil.copy2(real_src, dest_path)
                    os.chmod(dest_path, 0o755)
                    _invalidate_macho_cache(dest_path)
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
            _invalidate_macho_cache(target_bin)

    ensure_rpath(main_bin, "@executable_path/../Frameworks")

    # Prune any stale dylibs left over from previous dependency versions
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
            subprocess.run(
                ["codesign", "--force", "--sign", "-", path],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            os.utime(path, (st.st_atime, st.st_mtime))
            _invalidate_macho_cache(path)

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
                + "Build release packages on macOS 15+ compat deps or pass DONBY_STRICT_DYLIB_COMPAT=0 for local-only testing."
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
