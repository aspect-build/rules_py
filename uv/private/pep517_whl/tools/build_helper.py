#!/usr/bin/env python3

"""
A minimal python3 -m build wrapper

Mostly exists to allow debugging.
"""

from __future__ import annotations

from argparse import ArgumentParser
from collections.abc import Callable, Mapping
import atexit
import base64
import csv
import glob
import hashlib
import importlib
import io
import json
import os
import platform as _platform
import re
import shlex
import shutil
import stat
import sys
import textwrap
import zipfile
from os import chmod, defpath, listdir, makedirs, path, pathsep
from subprocess import CalledProcessError, check_call, check_output, list2cmdline, STDOUT, run
from tempfile import TemporaryFile, gettempdir
from urllib.parse import quote

try:
    tomllib = importlib.import_module("tomllib")
except ModuleNotFoundError:
    tomllib = importlib.import_module("tomli")

_SETUPTOOLS_BACKENDS = (
    None,
    "setuptools.build_meta",
    "setuptools.build_meta:__legacy__",
)


# Compiler commands must remain valid across working-directory changes.
# argv[0] must name the resolved driver because compilers may use its directory
# to locate sibling tools and resources. Clang does so under -no-canonical-prefixes:
# https://github.com/llvm/llvm-project/blob/llvmorg-22.1.4/clang/tools/driver/driver.cpp#L63-L78
_DEBUG_FLAG = "-fdebug-default-version=4"
_COMPILER_WRAPPER = """#!/usr/bin/env python3
import os
import sys

filtered_args = [arg for arg in sys.argv[1:] if arg != "{debug_flag}"]
sysroot = {sysroot!r}
if sysroot and "-isysroot" not in filtered_args:
    filtered_args = ["-isysroot", sysroot] + filtered_args
os.execv("{compiler_path}", ["{compiler_path}"] + filtered_args)
"""


def _darwin_sysroot() -> str | None:
    """Return the macOS SDK path, or None if unavailable."""
    if _platform.system() != "Darwin":
        return None
    try:
        return check_output(["xcrun", "--show-sdk-path"], text=True).strip()
    except Exception:
        return None


def _absolutize_path(value: str) -> str:
    """Resolve a relative path to absolute, leaving absolute/empty values untouched.

    Shared by _resolve_compiler_path (CC/CXX) and _absolutize_tool_paths.
    Toolchain execroot-relative paths break once the PEP 517 backend chdirs into the
    unpacked sdist. Centralizing the policy keeps the two paths in lockstep
    and gives future toolchains (FC, RUSTC, ...) a single primitive to call.

    `__BAZEL_*__` placeholders such as `__BAZEL_XCODE_SDKROOT__` are not paths:
    Xcode's wrapped_clang substitutes them itself, so they are left alone.
    """
    if value.startswith("__BAZEL_"):
        return value
    return path.abspath(value) if value and not path.isabs(value) else value


def _resolve_compiler_path(env: dict[str, str], key: str, default: str) -> str:
    """Extract the real compiler from the environment and resolve it to an absolute path."""
    current = env.get(key)
    if not current:
        return default
    parts = shlex.split(current)
    if not parts:
        return default
    compiler = parts[0]
    if path.dirname(compiler):
        return _absolutize_path(compiler)
    return shutil.which(compiler, path=env.get("PATH", defpath)) or compiler


def _local_cxx_companion(current: str | None, compiler_path: str) -> str:
    """Select an executable same-directory C++ peer for a direct local C driver."""
    parts = shlex.split(current or "")
    if not parts or not path.isabs(parts[0]):
        return compiler_path

    basename = path.basename(compiler_path)
    executable_suffix = ".exe" if basename.endswith(".exe") else ""
    if executable_suffix:
        basename = basename[:-len(executable_suffix)]
    stem, separator, suffix = basename.rpartition("-")
    if not separator or not suffix.isdigit():
        stem, suffix = basename, ""
    else:
        suffix = "-" + suffix
    for cc_basename, cxx_basename in (("clang", "clang++"), ("gcc", "g++"), ("cc", "c++")):
        if stem != cc_basename and not stem.endswith("-" + cc_basename):
            continue
        companion = path.join(path.dirname(compiler_path), stem[:-len(cc_basename)] + cxx_basename + suffix + executable_suffix)
        if path.isfile(companion) and os.access(companion, os.X_OK):
            return companion
        break
    return compiler_path


def _make_compiler_wrapper(
    tmpdir: str,
    name: str,
    compiler_path: str,
    sysroot: str | None = None,
) -> str:
    wrapper = path.join(tmpdir, ".rules_py_compilers", name)
    makedirs(path.dirname(wrapper), exist_ok=True)
    with open(wrapper, "w") as f:
        f.write(_COMPILER_WRAPPER.format(
            debug_flag=_DEBUG_FLAG,
            compiler_path=compiler_path,
            sysroot=sysroot,
        ))
    chmod(wrapper, 0o755)
    return wrapper


_AR_LIBTOOL_WRAPPER = """#!/usr/bin/env python3
import os
import subprocess
import sys

libtool = {libtool!r}
args = sys.argv[1:]

# Tool probes ("--version", "-V", ...) hand through untouched.
if not args or args[0].startswith("--") or args[0] in ("-V", "-v", "-h"):
    os.execv(libtool, [libtool] + args)

# ar-style "<ops> <archive> <members...>" — the ops' leading dash is
# optional (ar's grammar is [-]{{dmpqrstx}}: meson "csr", CMake "qc"/"q",
# distutils "rcs", "ar -rcs" all mean the same). libtool -static always
# rewrites the whole symbol-tabled archive.
ops = args[0].lstrip("-")
archive = args[1]
members = args[2:]

if ops and ops[0] in ("q", "r", "a", "s") and os.path.exists(archive):
    # Append/replace/index-only keep the members already in the archive,
    # but libtool only knows full rewrites: feed the archive back as an
    # input. Write beside it first — reading an input while overwriting it
    # is not a hazard to discover. ("s" alone is ranlib-mode: rewriting the
    # archive from itself refreshes the index, which is all that mode asks.)
    tmp = archive + ".libtool.tmp"
    try:
        subprocess.check_call([libtool, "-static", "-o", tmp, archive] + members)
        os.replace(tmp, archive)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)
    sys.exit(0)

# Create-from-scratch (or a missing archive): plain rewrite.
os.execv(libtool, [libtool, "-static", "-o", archive] + members)
"""


def _make_ar_libtool_wrapper(tmpdir: str, libtool_path: str) -> str:
    wrapper = path.join(tmpdir, ".rules_py_compilers", "ar")
    return _write_generated_file(
        wrapper,
        _AR_LIBTOOL_WRAPPER.format(libtool=libtool_path),
        executable=True,
    )


def _override_tool(env: dict[str, str], key: str, wrapper: str) -> None:
    current = env.get(key)
    if not current:
        return
    parts = shlex.split(current)
    if parts:
        parts[0] = wrapper
        env[key] = shlex.join(parts)


def _absolutize_tool_paths(env: dict[str, str]) -> None:
    """Resolve toolchain paths before the backend changes cwd."""
    for key in ("JAVA_HOME", "JAVA", "CARGO", "RUSTC", "RULES_PY_RUST_SYSROOT", "RULES_PY_RUST_HOST_SYSROOT", "ANT_HOME", "RULES_PY_ANT_BIN_DIR"):
        value = env.get(key)
        if value:
            env[key] = _absolutize_path(value)

    for key in ("AR", "LD", "STRIP"):
        value = env.get(key)
        if not value:
            continue
        parts = shlex.split(value)
        if parts and path.dirname(parts[0]):
            parts[0] = _absolutize_path(parts[0])
            env[key] = shlex.join(parts)


# --- Cross-compilation support -------------------------------------------
#
# Reduced to what setuptools-family backends need. Deferred to the slices
# that exercise them: meson cross files, CMake toolchain files, cargo env,
# lld discovery, -nostdlib++ static runtime archives, probe-executable
# static linking, and the darwin-exec ar/libtool translation.


def _write_generated_file(file_path: str, content: str, executable: bool = False) -> str:
    """Write content to file_path, creating parent dirs. Returns file_path for chaining."""
    makedirs(path.dirname(file_path), exist_ok=True)
    with open(file_path, "w") as f:
        f.write(content)
    if executable:
        chmod(file_path, 0o755)
    return file_path


_SYSROOT_FLAG_PREFIXES = ("--sysroot", "-isysroot")


def _absolutize_sysroot_flags(flags: str) -> str:
    """Absolutize sysroot values inside a flag string (CFLAGS, LDSHAREDFLAGS).

    Must run while the process is still in the execroot; the backend splices
    these env strings into commands it runs from inside the unpacked sdist,
    where an execroot-relative sysroot no longer resolves. A later relative
    "--sysroot" would also silently override the wrapper's absolute one —
    the clang driver honors the last occurrence.
    """
    parts = shlex.split(flags)
    result = []
    i = 0
    while i < len(parts):
        p = parts[i]
        flag, sep, value = p.partition("=")
        if sep and flag in _SYSROOT_FLAG_PREFIXES:
            p = "{}={}".format(flag, _absolutize_path(value))
        elif p in _SYSROOT_FLAG_PREFIXES and i + 1 < len(parts):
            result.append(p)
            result.append(_absolutize_path(parts[i + 1]))
            i += 2
            continue
        result.append(p)
        i += 1
    return shlex.join(result)


_IDENTITY_FLAG_PREFIXES = (
    "-target",
    "--target",
    "--sysroot",
    "-isysroot",
    "-mmacosx-version-min",
)


def _get_wrapper_flags(cflags: str) -> list[str]:
    """Extract identity flags (-target, --sysroot, -isysroot, ...) from CFLAGS.

    The PEP 517 backend (setuptools, meson-python) may strip these when
    constructing its own compile commands; the cross wrapper re-injects them
    on every invocation so the real compiler always targets the right
    platform. Sysroot values are absolutized first (see
    _absolutize_sysroot_flags for why that must happen in the execroot).
    """
    parts = shlex.split(_absolutize_sysroot_flags(cflags))
    result = []
    i = 0
    while i < len(parts):
        p = parts[i]
        if any(p == prefix or p.startswith(prefix + "=") for prefix in _IDENTITY_FLAG_PREFIXES):
            result.append(p)
            if "=" not in p and i + 1 < len(parts) and not parts[i + 1].startswith("-"):
                result.append(parts[i + 1])
                i += 1
        i += 1
    return result


_DROP_LINKER_FLAGS = frozenset({
    "-Wl,--start-group",
    "-Wl,--end-group",
    "-Wl,--as-needed",
    "-Wl,--allow-shlib-undefined",
    "-Wl,-O1",
    "-Wl,-start_group",
    "-Wl,-end_group",
    "-bundle",
    "STRIP_DEBUG_SYMBOLS",
})

_DROP_LINKER_PAIRS = frozenset({
    "-arch",
    "-undefined",
    "-current_version",
    "-compatibility_version",
    "-install_name",
})

_DROP_LINKER_PREFIXES = (
    "-mmacosx-version-min",
)

_CROSS_COMPILER_WRAPPER = """#!/usr/bin/env python3
import os
import sys

args = sys.argv[1:]
wrapper_flags = {wrapper_flags!r}
drop_exact = {drop_exact!r}
drop_pairs = {drop_pairs!r}
drop_prefixes = {drop_prefixes!r}
debug_flag = {debug_flag!r}
is_darwin = {is_darwin!r}
static_runtime_archives = {static_runtime_archives!r}
exe_link_flags = {exe_link_flags!r}

# Not a link if compiling/preprocessing (-c/-E/-S/-fsyntax-only) or if this
# is a compiler-introspection probe ("-print-*", "--version"): appending
# link-only flags there is noise at best.
is_link = True
for a in args:
    if a in ("-c", "-E", "-S", "-fsyntax-only", "--version", "-dumpmachine", "-dumpversion", "-###") or a.startswith("-print-"):
        is_link = False
        break

filtered = []
i = 0
while i < len(args):
    a = args[i]
    if a == debug_flag or a in drop_exact or any(a.startswith(p) for p in drop_prefixes):
        i += 1
        continue
    if a in drop_pairs and i + 1 < len(args):
        i += 2
        continue
    filtered.append(a)
    i += 1

# Shared-link spellings: "-shared" (ELF), "-bundle"/"-dynamiclib" (ld64).
# Scanned pre-filter: the darwin spellings are host-leak-dropped from
# `filtered` when the target is not darwin.
is_shared = any(a in ("-shared", "-bundle", "-dynamiclib") for a in args)
if is_link and is_shared and static_runtime_archives:
    # A -nostdlib++ toolchain (the BCR llvm module) carries its C++/unwind
    # runtime as toolchain inputs, never as link flags: without these
    # archives a C++ extension links with std::__1/_Unwind_* unresolved and
    # only explodes at dlopen time on the target. Archive semantics make
    # this safe on pure-C links: unused members are simply not pulled.
    filtered.extend(static_runtime_archives)
if is_darwin and is_link and is_shared:
    # Extension modules leave _Py* unresolved until dlopen; ld64 errors on
    # them by default (ELF linkers don't), so mirror CPython's own LDSHARED
    # unless the backend already passed it.
    if "dynamic_lookup" not in filtered and "-Wl,-undefined,dynamic_lookup" not in filtered:
        filtered.append("-Wl,-undefined,dynamic_lookup")
elif is_link and exe_link_flags:
    # LLVM-style toolchain (see the "-nostdlib++" detection in
    # _compiler_env): clang only reaches its crt objects and runtime
    # libraries through the link action's -B/-L/--sysroot flags, and not
    # every caller threads $LDSHARED through — rustc invokes this wrapper
    # as "-C linker" with cargo's own argv, meson links its probes bare.
    # Bake the flags into every link; duplicates are harmless to clang.
    # rustc hardcodes "-lgcc_s" on *-linux-gnu but this toolchain ships no
    # libgcc: the unwinder comes from the static runtime archives (or,
    # without them, from folding in "-lunwind" — cargo-zigbuild's trick,
    # same ABI surface). A toolchain whose own link flags name "-lgcc_s"
    # (GNU libstdc++) does ship it.
    if static_runtime_archives:
        filtered = [a for a in filtered if a != "-lgcc_s"]
    elif "-lgcc_s" not in exe_link_flags:
        filtered = ["-lunwind" if a == "-lgcc_s" else a for a in filtered]
    filtered.extend(exe_link_flags)
    if not is_shared:
        # Executable-style links (probes, build-script binaries) also need
        # the C++/unwind runtime; shared links already got the archives
        # above, so don't list them twice.
        filtered.extend(static_runtime_archives)

real = {compiler_path!r}
os.execv(real, [real] + wrapper_flags + filtered)
"""


def _make_cross_compiler_wrapper(
    tmpdir: str,
    name: str,
    compiler_path: str,
    wrapper_flags: list[str],
    is_darwin: bool = False,
    static_runtime_archives: list[str] | None = None,
    exe_link_flags: list[str] | None = None,
) -> str:
    wrapper = path.join(tmpdir, ".rules_py_compilers", name)

    # "-bundle" and "-undefined dynamic_lookup" leak from a macOS *host*
    # sysconfig and break ELF linkers, but when the *target* is darwin they
    # are exactly how extension modules must link (unresolved _Py* symbols
    # bind at dlopen time) — keep them there.
    drop_exact = set(_DROP_LINKER_FLAGS)
    drop_pairs = set(_DROP_LINKER_PAIRS)
    if is_darwin:
        drop_exact.discard("-bundle")
        drop_pairs.discard("-undefined")

    return _write_generated_file(
        wrapper,
        _CROSS_COMPILER_WRAPPER.format(
            compiler_path=compiler_path,
            wrapper_flags=wrapper_flags,
            drop_exact=sorted(drop_exact),
            drop_pairs=sorted(drop_pairs),
            drop_prefixes=list(_DROP_LINKER_PREFIXES),
            debug_flag=_DEBUG_FLAG,
            is_darwin=is_darwin,
            static_runtime_archives=list(static_runtime_archives or []),
            exe_link_flags=list(exe_link_flags or []),
        ),
        executable=True,
    )


_MACOSX_DEPLOYMENT_TARGET_RE = re.compile(
    r"[\"']MACOSX_DEPLOYMENT_TARGET[\"']\s*:\s*[\"']?([0-9][0-9.]*)"
)


def _macosx_deployment_target(sysconfigdata_path: str) -> str | None:
    """The target interpreter's deployment target, from its sysconfigdata.

    The deployment version in wheel/platform tags is a property of the target
    interpreter's build, not a constant — regex the build_time_vars literal
    rather than importing it, since the file belongs to a foreign-platform
    interpreter this process must not execute code from.
    """
    try:
        with open(sysconfigdata_path, encoding="utf-8") as f:
            match = _MACOSX_DEPLOYMENT_TARGET_RE.search(f.read())
    except OSError:
        return None
    return match.group(1) if match else None


def _darwin_kernel_release(macos_deployment_target: str | None) -> str:
    """Fake os.uname() release consistent with the macOS deployment target.

    Darwin kernel majors track macOS marketing versions as 10.2→6 …
    10.16→20 (minor+4; 10.16 is Big Sur's compatibility alias), then
    11→20 … 15→24; from the year-based scheme (26 = Darwin 25) it's major−1
    (https://en.wikipedia.org/wiki/Darwin_(operating_system)#Release_history;
    for 10.16, https://en.wikipedia.org/wiki/MacOS_Big_Sur).
    Only consumers parsing a plausible kernel version matter here (ctypes'
    import does), so unknown/missing values fall back to the macOS 11
    baseline.
    """
    parts = (macos_deployment_target or "").split(".")
    try:
        major = int(parts[0])
    except ValueError:
        major = 0
    if major == 10 and len(parts) > 1 and parts[1].isdigit() and 2 <= int(parts[1]) <= 16:
        return "{}.0.0".format(int(parts[1]) + 4)
    if 11 <= major <= 15:
        return "{}.0.0".format(major + 9)
    if major >= 26:
        return "{}.0.0".format(major - 1)
    return "20.0.0"


_TITLECASE_OS = {"linux": "Linux", "darwin": "Darwin", "windows": "Windows"}
_SYS_PLATFORM = {"linux": "linux", "darwin": "darwin", "windows": "win32"}


_SITECUSTOMIZE_TEMPLATE = """\
import os
import platform
import sys
import collections

# ctypes parses os.uname().release at import time when the *host* is Darwin.
# Import it while uname and sys.platform are still real so the target's
# faked values never reach that parse.
try:
    import ctypes
except ImportError:
    pass

_machine = {machine!r}
_sysname = {sysname!r}
_release = {release!r}

# setup.py scripts branch on sys.platform to decide which sources to compile
# (psutil picks _psutil_osx.c vs _psutil_linux.c this way).
sys.platform = {sys_platform!r}

os.uname = lambda: os.uname_result((_sysname, "build", _release, "", _machine))

# CS_GLIBC_LIB_VERSION otherwise leaks the *host's* glibc version, which
# feeds manylinux-tag determination in pip/packaging/subprocess.
if hasattr(os, "confstr"):
    _real_confstr = os.confstr

    def _confstr(name):
        if name == "CS_GLIBC_LIB_VERSION":
            return "glibc_unknown"
        return _real_confstr(name)

    os.confstr = _confstr

# platform.uname_result.processor is a lazily-computed property that falls
# back to the real host on this field, so build our own namedtuple instead
# of the real type (mirrors crossenv's platform-patch.py).
_PlatformUname = collections.namedtuple("uname_result", "system node release version machine processor")
_platform_uname = _PlatformUname(_sysname, "build", _release, "", _machine, _machine)

platform.uname = lambda: _platform_uname
platform.system = lambda: _sysname
platform.machine = lambda: _machine
platform.libc_ver = lambda *a, **k: ("", "")

# packaging.tags derives its arch from sysconfig.get_platform() (already
# faked via $_PYTHON_HOST_PLATFORM); only the manylinux gate needs the
# top-level _manylinux hook packaging itself looks for.

# For macOS, packaging.tags takes both the version and the arch from
# platform.mac_ver(), which off macOS is ("", ("", "", ""), "") and crashes
# int(""):
# https://github.com/pypa/packaging/blob/25.0/src/packaging/tags.py#L408-L430
# Empty means "not darwin".
_macos_version = {macos_version!r}
if _macos_version:
    def _mac_ver(release="", versioninfo=("", "", ""), machine=""):
        return (_macos_version, ("", "", ""), _machine)

    platform.mac_ver = _mac_ver
"""

_MANYLINUX_HOOK = """\
# Cross build: we have no verified manylinux compatibility for the target
# (no target glibc version is threaded through yet), so refuse rather than
# silently claim host-arch manylinux tags are usable on the target.
def manylinux_compatible(tag_major, tag_minor, tag_arch):
    return False


manylinux1_compatible = False
manylinux2010_compatible = False
manylinux2014_compatible = False
"""

# urllib.request imports _scproxy at module scope when sys.platform is darwin
# (https://github.com/python/cpython/blob/v3.13.15/Lib/urllib/request.py#L2667-L2668).
# The build runs on the host interpreter, which off macOS has no such
# extension, so importing urllib.request fails. A non-macOS host has no
# System Configuration proxy settings to report. urllib reads
# exclude_simple and exceptions from the settings.
_SCPROXY_STUB = """\
def _get_proxy_settings():
    return {"exclude_simple": False, "exceptions": ()}


def _get_proxies():
    return {}
"""


def _generate_cross_site(
    tmpdir: str,
    target_os: str,
    target_cpu: str,
    macos_deployment_target: str | None = None,
) -> str:
    """sitecustomize, a _manylinux hook and, for a darwin target off macOS,
    an _scproxy stub, faking the target's runtime identity.

    sysconfig is already faked via env vars CPython itself reads
    (_PYTHON_HOST_PLATFORM, _PYTHON_SYSCONFIGDATA_NAME), but setup.py
    scripts also branch on os.uname()/platform.machine() directly, which
    env vars can't reach. sitecustomize.py runs on interpreter startup —
    before any backend code — and patches os/platform in place. Modeled on
    crossenv, minus what rules_py doesn't need.
    """
    site_dir = path.join(tmpdir, ".cross_site")

    # ctypes' own import does int(os.uname().release.split(".")[0]) on Darwin,
    # so the faked release must parse as a Darwin kernel version there —
    # derived from the target's deployment target so both stay consistent.
    # Linux keeps "": nothing on that path parses it.
    release = _darwin_kernel_release(macos_deployment_target) if target_os == "darwin" else ""
    # macOS reports "arm64", never the Bazel constraint's "aarch64" —
    # setup.py scripts branch on platform.machine() == "arm64", and the
    # faked identity must agree with the wheel tag derived elsewhere.
    machine = "arm64" if target_os == "darwin" and target_cpu == "aarch64" else target_cpu
    # packaging.tags wants a major.minor, and a deployment target may be a
    # bare major. The kernel-release fallback is macOS 11, so the version
    # string matches that baseline.
    macos_version = ""
    if target_os == "darwin":
        macos_version = macos_deployment_target or "11.0"
        if "." not in macos_version:
            macos_version += ".0"
    _write_generated_file(
        path.join(site_dir, "sitecustomize.py"),
        _SITECUSTOMIZE_TEMPLATE.format(
            machine=machine,
            sysname=_TITLECASE_OS.get(target_os, target_os),
            release=release,
            sys_platform=_SYS_PLATFORM.get(target_os, target_os),
            macos_version=macos_version,
        ),
    )
    # A macOS host has the real _scproxy; the stub would hide its proxies.
    if target_os == "darwin" and sys.platform != "darwin":
        _write_generated_file(path.join(site_dir, "_scproxy.py"), _SCPROXY_STUB)
    _write_generated_file(path.join(site_dir, "_manylinux.py"), _MANYLINUX_HOOK)
    return site_dir


def _add_cargo_and_ant(env: dict[str, str], tmpdir: str) -> None:
    # maturin locates cargo via shutil.which, not $CARGO — without it on
    # PATH it auto-installs a Rust toolchain (puccinialin), which fails in
    # the sandbox. This bites native builds too, so it is not cross-gated.
    cargo_path = env.get("CARGO")
    if cargo_path:
        env["PATH"] = pathsep.join([path.dirname(cargo_path), env.get("PATH", defpath)])

        # Cargo's default $CARGO_HOME (~/.cargo) is unwritable in the sandbox.
        cargo_home = path.join(tmpdir, ".cargo_home")
        makedirs(cargo_home, exist_ok=True)
        env.setdefault("CARGO_HOME", cargo_home)

    # CMake's find_program(ANT_EXECUTABLE) (jpype1 et al.) needs ant on PATH.
    ant_bin_dir = env.pop("RULES_PY_ANT_BIN_DIR", None)
    if ant_bin_dir:
        env["PATH"] = pathsep.join([ant_bin_dir, env.get("PATH", defpath)])


def _clang_cl_path_flag(flag: str) -> str:
    """Absolutize an execroot-relative path flag: CL and _LINK_ are read after the backend chdirs."""
    for prefix in ("/imsvc", "/clang:", "/LIBPATH:", "/I"):
        value = flag[len(prefix):]
        if flag.startswith(prefix) and value and not path.isabs(value) and path.exists(value):
            return prefix + path.abspath(value)
    return flag


# setuptools' MSVC compiler only runs cl.exe, link.exe and lib.exe, looked up
# through the module-level _find_exe; it ignores CC (pypa/setuptools#2065).
# Patch that lookup in every module that defines it: setuptools >= 75 moved
# it to compilers.C.msvc and left _msvccompiler as a re-exporting shim, and
# `distutils.*` is the stdlib copy or setuptools' distutils hack.
_CLANG_CL_SITECUSTOMIZE = """\
import importlib.abc
import importlib.machinery
import sys

_TOOLS = {tools!r}
_MSVC_MODULES = (
    "distutils._msvccompiler",
    "distutils.compilers.C.msvc",
    "setuptools._distutils._msvccompiler",
    "setuptools._distutils.compilers.C.msvc",
)


class _ClangClFinder(importlib.abc.MetaPathFinder):
    def find_spec(self, name, import_path, target=None):
        if name not in _MSVC_MODULES:
            return None
        spec = importlib.machinery.PathFinder.find_spec(name, import_path)
        if spec is None or spec.loader is None:
            return spec
        exec_module = spec.loader.exec_module

        def patched(module):
            exec_module(module)
            find_exe = vars(module).get("_find_exe")
            if find_exe is not None:
                module._find_exe = lambda exe, paths=None: _TOOLS.get(exe.lower()) or find_exe(exe, paths)

        spec.loader.exec_module = patched
        return spec


sys.meta_path.insert(0, _ClangClFinder())
"""


def _load_clang_cl_flags(flags_path: str, execroot_marker: str | None) -> dict[str, list[str]]:
    """Load the rule's clang-cl flag lists, which keep each toolchain flag whole."""
    import json

    with open(flags_path, encoding="utf-8") as f:
        raw = json.load(f)
    execroot = os.getcwd()
    return {
        key: [flag.replace(execroot_marker, execroot) if execroot_marker else flag for flag in raw.get(key, [])]
        for key in ("cflags", "cxxflags", "ldshared_flags")
    }


def _clang_cl_env(env: dict[str, str], tmpdir: str, flags: dict[str, list[str]]) -> None:
    """Point setuptools' MSVC compiler at the clang-cl toolchain.

    setuptools gets the toolchain's tools through a generated sitecustomize,
    and its compile and link flags through CL and _LINK_, which clang-cl and
    lld-link read with Windows command-line quoting.
    """
    if not env.get("CC"):
        print(
            "Error: --clang-cl-flags needs CC, the toolchain's clang-cl, but the C++ toolchain has no c_compile tool.",
            file=sys.stderr,
        )
        exit(1)
    cc = _absolutize_path(env["CC"])
    llvm_bin = path.dirname(cc)
    tools = {
        "cl.exe": cc,
        "link.exe": path.join(llvm_bin, "lld-link.exe"),
        "lib.exe": path.join(llvm_bin, "llvm-lib.exe"),
    }
    site_dir = path.join(tmpdir, ".clang_cl_site")
    _write_generated_file(path.join(site_dir, "sitecustomize.py"), _CLANG_CL_SITECUSTOMIZE.format(tools=tools))
    env["PYTHONPATH"] = pathsep.join(entry for entry in (site_dir, env.get("PYTHONPATH")) if entry)

    cxx_flags = flags["cxxflags"]
    libcxx_includes = []
    for i, flag in enumerate(cxx_flags[:-1]):
        if flag == "/clang:-isystem":
            libcxx_includes += [flag, cxx_flags[i + 1]]
    compile_flags = [flag for flag in flags["cflags"] if flag != "-fPIC"] + libcxx_includes
    env["CL"] = list2cmdline([_clang_cl_path_flag(flag) for flag in compile_flags])

    link_flags = []
    ldshared = flags["ldshared_flags"]
    for i, flag in enumerate(ldshared):
        # _LINK_ reaches executable links too; setuptools passes /DLL itself.
        if flag == "/clang:-Xlinker" and i + 1 < len(ldshared) and ldshared[i + 1] != "/clang:/DLL":
            link_flags.append(ldshared[i + 1].removeprefix("/clang:"))
        elif flag.startswith("-resource-dir="):
            resource_dir = flag.split("=", 1)[1]
            for runtime_dir in ("lib/windows", "lib/x86_64-pc-windows-msvc"):
                if path.isdir(path.join(resource_dir, runtime_dir)):
                    link_flags.append("/LIBPATH:" + path.abspath(path.join(resource_dir, runtime_dir)))
    env["_LINK_"] = list2cmdline([_clang_cl_path_flag(flag) for flag in link_flags])

    # rustc otherwise links with an installed Visual Studio's link.exe, which reads _LINK_ too.
    for arch in ("X86_64", "AARCH64"):
        env["CARGO_TARGET_{}_PC_WINDOWS_MSVC_LINKER".format(arch)] = tools["link.exe"]


# CreateProcess fails with WinError 206 for a command line whose program path
# reaches MAX_PATH (260); stay clear of it with some room for the extension.
_WINDOWS_EXECUTABLE_LIMIT = 250

# PYTHONPATH gives the base interpreter the venv's sys.path, but not the code
# lines of the venv's .pth files, such as rules_py's Windows long path finder
# or setuptools' distutils-precedence.pth. Run them once site has set up
# sys.path, with the venv's sys.prefix and sys.executable they resolve
# against. usercustomize rather than sitecustomize, which the clang-cl
# toolchain and the venv itself may provide.
_VENV_PTH_USERCUSTOMIZE = """\
import site
import sys

_saved = sys.prefix, sys.exec_prefix, sys.executable
sys.prefix = sys.exec_prefix = {prefix!r}
sys.executable = {executable!r}
try:
    for _site_dir in site.getsitepackages([sys.prefix]):
        site.addsitedir(_site_dir)
finally:
    sys.prefix, sys.exec_prefix, sys.executable = _saved
"""


def _short_interpreter(
    env: dict[str, str],
    tmpdir: str,
    executable: str,
    base_executable: str,
    prefix: str,
    sys_path: list[str],
) -> str:
    """Return the interpreter to launch build tools with.

    The venv interpreter sits under a deep runfiles tree on Windows and can be
    too long for CreateProcess. The base interpreter is short, but does not see
    the venv's packages, so hand it the helper's own sys.path and .pth files.
    """
    if len(executable) < _WINDOWS_EXECUTABLE_LIMIT or not base_executable or len(base_executable) >= len(executable):
        return executable
    site_dir = path.join(tmpdir, ".venv_pth_site")
    _write_generated_file(
        path.join(site_dir, "usercustomize.py"),
        _VENV_PTH_USERCUSTOMIZE.format(prefix=prefix, executable=executable),
    )
    # It would keep site from importing usercustomize.
    env.pop("PYTHONNOUSERSITE", None)
    env["PYTHONPATH"] = pathsep.join(entry for entry in (site_dir, *sys_path, env.get("PYTHONPATH")) if entry)
    return base_executable


def _compiler_env(
    tmpdir: str,
    execroot_marker: str | None = None,
    cross: bool = False,
    target_os: str = "",
    target_cpu: str = "",
    msvc: bool = False,
    toolchain_flags: bool = False,
    clang_cl_flags: str | None = None,
) -> dict[str, str]:
    env = dict(os.environ)
    if execroot_marker:
        execroot = os.getcwd()
        env = {key: value.replace(execroot_marker, execroot) for key, value in env.items()}
    # The helper's launcher exports RUNFILES_DIR, RUNFILES_MANIFEST_FILE, and
    # JAVA_RUNFILES:
    # https://github.com/hermeticbuild/hermetic-launcher/blob/381814d0818af0573263323dc0dd0e4e208fc3fa/README.md#runfiles-discovery
    # Bazel adds RUNFILES_MANIFEST_ONLY when runfiles trees are disabled:
    # https://github.com/bazelbuild/bazel/blob/9.1.1/src/main/java/com/google/devtools/build/lib/bazel/rules/BazelRuleClassProvider.java#L192-L201
    # Nested Bazel executables check that inherited state before adjacent
    # runfiles, so remove the parent's identity before package code runs.
    for key in (
        "JAVA_RUNFILES",
        "RUNFILES_DIR",
        "RUNFILES_MANIFEST_FILE",
        "RUNFILES_MANIFEST_ONLY",
    ):
        env.pop(key, None)
    # Some build deps (meson-python's ninja, maturin) ship plain wheel-data
    # executables under <whl_install output>/bin, which venv assembly never
    # merges (it only merges lib/site-packages) — so they land on neither
    # sys.path nor PATH. They are still real runfiles; walk the runfiles
    # roots for whl_install bin/ dirs and put those on PATH.
    bin_dirs = []
    for runfiles_root in sys.path:
        if not path.isdir(runfiles_root) or "runfiles" not in runfiles_root:
            continue
        for entry in os.listdir(runfiles_root):
            bin_dir = path.join(runfiles_root, entry, "actual_install.install", "bin")
            if path.isdir(bin_dir):
                bin_dirs.append(bin_dir)

    env["PATH"] = pathsep.join([
        path.dirname(sys.executable),
        *bin_dirs,
        env.get("PATH", defpath),
    ])
    env["TMP"] = tmpdir
    env["TEMP"] = tmpdir
    env["TEMPDIR"] = tmpdir

    # Bazel expands tool paths relative to the execroot. Resolve them while the
    # helper still runs there; bare tool names deliberately remain on PATH.
    _absolutize_tool_paths(env)

    if os.name == "nt":
        sys.executable = _short_interpreter(env, tmpdir, sys.executable, sys._base_executable, sys.prefix, sys.path)
    if clang_cl_flags:
        _clang_cl_env(env, tmpdir, _load_clang_cl_flags(clang_cl_flags, execroot_marker))
        msvc = True
    if msvc:
        # setuptools finds cl.exe through PATH, INCLUDE and LIB from the
        # toolchain, and only when it is told no Visual Studio is needed.
        for key in ("CC", "CXX", "CPP", "AR", "LDSHARED", "LDCXXSHARED"):
            env.pop(key, None)
        env["DISTUTILS_USE_SDK"] = "1"
        env["MSSdk"] = "1"
        # rustc otherwise links with an installed Visual Studio's link.exe, which
        # a hermetic cl.exe build must not depend on. A package's own env wins.
        for arch in ("X86_64", "AARCH64"):
            env.setdefault("CARGO_TARGET_{}_PC_WINDOWS_MSVC_LINKER".format(arch), "rust-lld")
        _add_cargo_and_ant(env, tmpdir)
        return env

    cc_path = _resolve_compiler_path(env, "CC", "cc")
    cxx_path = _resolve_compiler_path(env, "CXX", "c++")
    if env.pop("RULES_PY_INFER_CXX_COMPANION", None) == "1":
        cxx_path = _local_cxx_companion(env.get("CXX"), cxx_path)

    sysroot = _darwin_sysroot()
    toolchain_flags = toolchain_flags or cross

    if toolchain_flags:
        # Toolchain flag strings (from cc_layer.bzl) contain execroot-relative
        # sysroots; absolutize while still in the execroot, before the backend
        # chdirs into the unpacked sdist.
        # LDFLAGS included: distutils' customize_compiler appends $LDFLAGS
        # after $LDSHARED, so a relative --sysroot there would override the
        # wrapper's absolute one (the driver honors the last occurrence).
        for key in ("CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "LDSHAREDFLAGS"):
            if env.get(key):
                env[key] = _absolutize_sysroot_flags(env[key])

        # The target interpreter's Python.h/pyconfig.h must shadow the exec
        # runtime's: distutils still injects the running interpreter's
        # include path, but CFLAGS-supplied -I directories are searched
        # first.
        target_include = env.pop("RULES_PY_TARGET_INCLUDE", "") if cross else ""
        if target_include:
            include_flag = "-I" + _absolutize_path(target_include)
            for key in ("CFLAGS", "CXXFLAGS"):
                env[key] = (include_flag + " " + env.get(key, "")).strip()

        wrapper_flags = _get_wrapper_flags(env.get("CFLAGS", ""))
        # A native build targets the exec host's own OS.
        is_darwin_target = target_os == "darwin" if cross else _platform.system() == "Darwin"

        # An LLVM-style toolchain (BCR `llvm` module) reaches its crt objects
        # and runtime libraries only through the link action's flags; detect
        # it by the "-nostdlib++" marker in LDSHAREDFLAGS and bake those flags
        # (sans "-shared") into the wrappers so every link — cargo's "-C
        # linker" calls included — gets the sysroot search paths.
        # gcc_toolchain's driver is self-contained: it gets an empty list.
        ldshared_flag_list = env.get("LDSHAREDFLAGS", "").split()
        exe_link_flags = (
            [f for f in ldshared_flag_list if f != "-shared"] if "-nostdlib++" in ldshared_flag_list else []
        )

        # The -nostdlib++ toolchain's C++/unwind runtime archives, extracted
        # by cc_layer.bzl from static_runtime_lib. Ordered for single-pass
        # archive resolution: libc++ pulls from libc++abi, which pulls from
        # libunwind.
        static_runtime = [
            _absolutize_path(p)
            for p in env.pop("RULES_PY_CXX_STATIC_RUNTIME", "").split(":")
            if p
        ]
        runtime_rank = {"libc++.a": 0, "libc++abi.a": 1, "libunwind.a": 2}
        static_runtime.sort(key=lambda p: runtime_rank.get(path.basename(p), 3))

        cc = _make_cross_compiler_wrapper(tmpdir, "cc", cc_path, wrapper_flags, is_darwin=is_darwin_target, static_runtime_archives=static_runtime, exe_link_flags=exe_link_flags)
        cxx = _make_cross_compiler_wrapper(tmpdir, "c++", cxx_path, wrapper_flags, is_darwin=is_darwin_target, static_runtime_archives=static_runtime, exe_link_flags=exe_link_flags)
    else:
        cc = _make_compiler_wrapper(tmpdir, "cc", cc_path, sysroot)
        cxx = _make_compiler_wrapper(tmpdir, "c++", cxx_path, sysroot)

    env.setdefault("CC", cc)
    env.setdefault("CXX", cxx)

    if toolchain_flags:
        # Meson's cython sanity check (and similar probes) look up "python3"
        # with pkg-config before the interpreter that is running the build. A
        # host python3.pc points at host headers (-I/usr/include/python3.x,
        # pyconfig.h under /usr/include/<triple>), which the toolchain's
        # -nostdlibinc hides, so the probe fails with "Compiler cython cannot
        # compile programs". An empty libdir makes pkg-config find nothing by
        # default, so meson falls back to the build interpreter. An explicit
        # PKG_CONFIG_PATH is still honored.
        pkgconfig_libdir = path.join(tmpdir, ".pkgconfig_empty")
        makedirs(pkgconfig_libdir, exist_ok=True)
        env.setdefault("PKG_CONFIG_LIBDIR", pkgconfig_libdir)

        ldshared_flags = env.get("LDSHAREDFLAGS", "")
        env["LDSHARED"] = cc + ((" " + ldshared_flags) if ldshared_flags else "")
        env["LDCXXSHARED"] = cxx + ((" " + ldshared_flags) if ldshared_flags else "")

    if cross:
        deployment_target = None
        target_sysconfig = env.get("RULES_PY_TARGET_SYSCONFIGDATA")
        if target_sysconfig and path.exists(target_sysconfig):
            sysconfig_dir = path.join(tmpdir, ".target_sysconfig")
            makedirs(sysconfig_dir, exist_ok=True)
            shutil.copy(target_sysconfig, sysconfig_dir)
            module_name = path.basename(target_sysconfig)[:-3]
            env["_PYTHON_SYSCONFIGDATA_NAME"] = module_name
            env["PYTHONPATH"] = sysconfig_dir + pathsep + env.get("PYTHONPATH", "")

            # The analysis-time _PYTHON_HOST_PLATFORM can only guess
            # macosx-11.0; the target interpreter's sysconfig knows the real
            # deployment version its wheel tags must carry. distutils'
            # get_platform() also honors $MACOSX_DEPLOYMENT_TARGET directly.
            if target_os == "darwin":
                deployment_target = _macosx_deployment_target(target_sysconfig)
                if deployment_target:
                    env.setdefault("MACOSX_DEPLOYMENT_TARGET", deployment_target)
                    cpu = "arm64" if target_cpu == "aarch64" else target_cpu
                    env["_PYTHON_HOST_PLATFORM"] = "macosx-{}-{}".format(deployment_target, cpu)

        if target_os and target_cpu:
            site_dir = _generate_cross_site(tmpdir, target_os, target_cpu, deployment_target)
            env["PYTHONPATH"] = site_dir + pathsep + env.get("PYTHONPATH", "")

    # MPI builds (e.g. mpi4py) consult $MPICC before searching PATH, so a
    # plain C compiler here would shadow the real mpicc. Only set it when
    # a system mpicc exists, wrapped to keep the debug-flag stripping.
    mpicc_path = shutil.which("mpicc", path=env["PATH"])
    if mpicc_path:
        env.setdefault("MPICC", _make_compiler_wrapper(tmpdir, "mpicc", mpicc_path, sysroot))
    # $AR consumers (meson, distutils, CMake) all invoke it with ar-style
    # args, but the llvm toolchain's cpp_link_static_library tool on a darwin
    # exec host is llvm-libtool-darwin, which only accepts libtool-style
    # `-static -o`. Prefer the sibling llvm-ar (symbol-table'd archives
    # satisfy ld64 and ELF linkers alike), but the sandbox only mounts the
    # toolchain's declared tool files — llvm-ar is usually not among them —
    # so fall back to a wrapper that translates ar-style argv to libtool's.
    ar_path = env.get("AR", "")
    if path.basename(ar_path) == "llvm-libtool-darwin":
        llvm_ar = path.join(path.dirname(ar_path), "llvm-ar")
        if path.exists(llvm_ar):
            env["AR"] = llvm_ar
        else:
            env["AR"] = _make_ar_libtool_wrapper(tmpdir, ar_path)
    env.setdefault("AR", "ar")

    for key, wrapper in [
        ("CC", cc),
        ("CXX", cxx),
        ("CPP", cc),
        ("LDSHARED", cc),
        ("LDCXXSHARED", cxx),
    ]:
        _override_tool(env, key, wrapper)

    _add_cargo_and_ant(env, tmpdir)

    return env


def _load_text(maybe_file: str) -> str:
    if not path.exists(maybe_file):
        return ""

    with open(maybe_file, encoding="utf-8", errors="ignore") as f:
        return f.read()


def _load_pyproject_data(worktree: str) -> dict[str, object] | None:
    pyproject = path.join(worktree, "pyproject.toml")
    if not path.exists(pyproject):
        return None

    try:
        with open(pyproject, "rb") as f:
            return tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError):
        return None



# numpy's longdouble probe outputs (numpy/_core/meson.build), keyed by the
# target ABI: x86 keeps the 80-bit x87 format padded to 16 bytes, aarch64
# glibc uses IEEE binary128, and Apple aarch64 aliases long double to double.
_MESON_LONGDOUBLE_FORMAT = {
    ("darwin", "aarch64"): "IEEE_DOUBLE_LE",
    ("darwin", "x86_64"): "INTEL_EXTENDED_16_BYTES_LE",
    ("linux", "aarch64"): "IEEE_QUAD_LE",
    ("linux", "x86_64"): "INTEL_EXTENDED_16_BYTES_LE",
}


def _generate_meson_cross_file(
    tmpdir: str,
    build_env: dict[str, str],
    target_os: str,
    target_cpu: str,
) -> str:
    """Cross file for meson-python.

    meson-python only auto-synthesizes a cross file for macOS
    ARCHFLAGS/cibuildwheel/iOS; a Linux-arch cross build configures as
    native and meson fails running its compiler sanity-check binary.
    `needs_exe_wrapper = true` makes meson skip those runs; projects calling
    `cc.run()` directly get meson's explicit cross-environment error — an
    honest limitation until an emulator-backed exe_wrapper lands with the
    execution slice.

    The longdouble property is numpy's documented cross recipe: its
    meson.build reads this external property and only falls back to a
    cc.run() probe when it is absent (numpy gh-23972). The value is an ABI
    constant of (os, cpu), so bake it in.
    """
    longdouble_line = ""
    longdouble_format = _MESON_LONGDOUBLE_FORMAT.get((target_os, target_cpu))
    if longdouble_format:
        longdouble_line = "longdouble_format = '{}'\n".format(longdouble_format)
    return _write_generated_file(
        path.join(tmpdir, "cross_file.ini"),
        textwrap.dedent("""\
            [binaries]
            c = '{cc}'
            cpp = '{cxx}'
            ar = '{ar}'
            strip = '{strip}'

            [host_machine]
            system = '{system}'
            cpu_family = '{cpu_family}'
            cpu = '{cpu}'
            endian = 'little'

            [properties]
            needs_exe_wrapper = true
            {longdouble_line}""").format(
            cc=build_env["CC"],
            cxx=build_env["CXX"],
            longdouble_line=longdouble_line,
            ar=build_env.get("AR", "ar"),
            strip=build_env.get("STRIP", "strip"),
            system=target_os,
            cpu_family=target_cpu,
            cpu=target_cpu,
        ),
    )


def _generate_cmake_toolchain_file(
    tmpdir: str,
    build_env: dict[str, str],
    target_os: str,
    target_cpu: str,
) -> str:
    """Cross toolchain file for scikit-build-core/CMake.

    scikit-build-core only auto-detects macOS ARCHFLAGS cross builds; a
    Linux-arch cross build configures as native — it compiles fine off
    $CC/$CXX but find_program picks the host `strip`, which rejects the
    foreign-arch .so. Setting CMAKE_SYSTEM_NAME also enables real
    CMAKE_CROSSCOMPILING mode, so try_run probes are skipped instead of
    executed.

    Static intermediate libraries get `<CMAKE_AR> qc` followed by an
    independently discovered CMAKE_RANLIB — the quick append may skip the
    symbol index, which the ranlib step adds. Left unset, that is the
    *host's* ranlib against the target's archives (e.g. GNU ranlib over an
    LLVM Mach-O archive). `ar s` is ranlib, so CMAKE_RANLIB is a tiny
    wrapper routing through our target-aware AR instead.

    Every tool value is quoted: Bazel output roots and tool paths may
    contain spaces, which unquoted set() would parse as list separators.
    """
    ar = build_env.get("AR", "ar")
    ranlib = _ranlib_wrapper(tmpdir, ar)
    return _write_generated_file(
        path.join(tmpdir, "cross_toolchain.cmake"),
        textwrap.dedent("""\
            set(CMAKE_SYSTEM_NAME "{system}")
            set(CMAKE_SYSTEM_PROCESSOR "{processor}")
            set(CMAKE_C_COMPILER "{cc}")
            set(CMAKE_CXX_COMPILER "{cxx}")
            set(CMAKE_AR "{ar}")
            set(CMAKE_RANLIB "{ranlib}")
            set(CMAKE_STRIP "{strip}")
            """).format(
            system=_TITLECASE_OS.get(target_os, target_os),
            processor=target_cpu,
            cc=build_env["CC"],
            cxx=build_env["CXX"],
            ar=ar,
            ranlib=ranlib,
            strip=build_env.get("STRIP", "strip"),
        ),
    )


# Cargo triples are keyed by (os, libc): the rust target triple embeds the
# C library (aarch64-unknown-linux-gnu vs -musl), so the target platform's
# platform_libc — not just its OS — decides it. A target without a known
# triple fails loudly here rather than producing a wheel for the wrong ABI.
_RUST_TARGET_OS = {
    ("linux", "glibc"): "unknown-linux-gnu",
    ("linux", "musl"): "unknown-linux-musl",
    ("darwin", "libsystem"): "apple-darwin",
}

# Single rustc wrapper shared by path remapping (#1732) and Cargo sysroot /
# deterministic codegen setup. Cargo's `-C metadata=` hash is preserved
# untouched so Cargo's crate-source and dependency-graph collision protection
# remains intact; wheel reproducibility is therefore same-host (cross-host
# symbol hash differences from `rustc -vV` are an upstream Cargo limitation).
_RUSTC_WRAPPER = """#!/usr/bin/env python3
import os
import sys

args = sys.argv[1:]
extra = list({args!r})
target = {target_triple!r}
target_args = {target_args!r}
if target_args and (target is None or target in args):
    extra.extend(target_args)
os.execv({rustc!r}, [{rustc!r}] + extra + args)
"""


def _wrap_rustc(
    env: dict[str, str],
    wrapper_dir: str,
    args: list[str],
    target_args: list[str] | None = None,
    target_triple: str | None = None,
) -> None:
    """Point RUSTC at a single wrapper that prepends args (and optional target-only args)."""
    env["RUSTC"] = _write_generated_file(
        path.join(wrapper_dir, "rustc"),
        _RUSTC_WRAPPER.format(
            rustc=env["RUSTC"],
            args=list(args),
            target_args=list(target_args or []),
            target_triple=target_triple,
        ),
        executable=True,
    )


def _ranlib_wrapper(tmpdir: str, ar: str) -> str:
    """`ar s` is ranlib: a ranlib for toolchains that ship none as a separate tool."""
    return _write_generated_file(
        path.join(tmpdir, ".rules_py_compilers", "ranlib"),
        '#!/bin/sh\nexec "{}" s "$@"\n'.format(ar),
        executable=True,
    )


def _cc_rs_env(build_env: dict[str, str], tmpdir: str, triple: str) -> None:
    """Point cc-rs at the wired C toolchain for crates that compile C or C++.

    cc-rs (ring, zstd-sys, ...) looks up CC_<triple>, CXX_<triple>, AR_<triple>
    and RANLIB_<triple>, in the dashed and the underscored spelling, before
    falling back to whatever `cc` is on PATH. The generic CC/CXX/AR only
    steer host compiles.
    """
    ar = build_env.get("AR", "")
    tools = {"CC": build_env.get("CC", ""), "CXX": build_env.get("CXX", ""), "AR": ar, "RANLIB": _ranlib_wrapper(tmpdir, ar) if ar else ""}
    for spelling in (triple, triple.replace("-", "_")):
        for tool, value in tools.items():
            if value:
                build_env["{}_{}".format(tool, spelling)] = value


def _merge_rust_sysroot(tmpdir: str, target_rustc: str, host_sysroot: str, target_sysroot: str | None = None) -> str:
    """Symlink-merge the target toolchain's sysroot with the host's rust-std.

    A cross rust_toolchain's sysroot has no exec-platform rust-std, but
    cargo needs one to compile build scripts/proc-macros (always host
    artifacts regardless of --target). rustup holds every target's std side
    by side in one install; recreate that by merging the two Bazel-fetched
    single-target sysroots. The host's rustlib entries win: exec-platform
    code must resolve against exec-platform std.

    The target sysroot is the toolchain's generated one when known: rulesets
    such as rules_rs fetch rustc and rust-std into separate repositories, so
    the directory above rustc holds no std at all.
    """
    target_sysroot = target_sysroot or path.dirname(path.dirname(target_rustc))
    merged = path.join(tmpdir, ".rust_sysroot")
    if path.exists(merged):
        return merged
    makedirs(merged)
    for entry in os.listdir(target_sysroot):
        if entry != "lib":
            os.symlink(path.join(target_sysroot, entry), path.join(merged, entry))
    merged_lib = path.join(merged, "lib")
    makedirs(merged_lib)
    for entry in os.listdir(path.join(target_sysroot, "lib")):
        if entry != "rustlib":
            os.symlink(path.join(target_sysroot, "lib", entry), path.join(merged_lib, entry))
    merged_rustlib = path.join(merged_lib, "rustlib")
    makedirs(merged_rustlib)
    host_rustlib = path.join(host_sysroot, "lib", "rustlib")
    target_rustlib = path.join(target_sysroot, "lib", "rustlib")
    overridden = set()
    for entry in os.listdir(host_rustlib):
        os.symlink(path.join(host_rustlib, entry), path.join(merged_rustlib, entry))
        overridden.add(entry)
    for entry in os.listdir(target_rustlib):
        if entry not in overridden:
            os.symlink(path.join(target_rustlib, entry), path.join(merged_rustlib, entry))
    return merged


def _needs_cargo_cross_env(build_env: dict[str, str]) -> bool:
    """Whether this cross build compiles Rust.

    The decision is made once, at repository-generation time: sdist_build
    wires the project's Rust toolchain into the build only for maturin
    backends and declared setuptools-rust requirements, and
    pep517_native_whl turns its make-variables into CARGO/RUSTC. Their
    presence is therefore the signal; the helper does not re-derive it from
    pyproject.toml, which would miss setup.py-declared builds. A Rust
    toolchain wired by hand on a package that never invokes cargo costs an
    unused environment, nothing more.
    """
    return bool(build_env.get("CARGO"))


def _configure_cargo_cross_env(
    build_env: dict[str, str],
    tmpdir: str,
    target_os: str,
    target_cpu: str,
    target_libc: str,
    execroot: str = "",
) -> bool:
    """Cross env vars for maturin (Cargo-driven PyO3 builds).

    Cargo has no cross auto-detection: it needs an explicit target triple,
    and without CARGO_TARGET_<TRIPLE>_LINKER it links with the host driver
    and fails. Returns True when RUSTC was wrapped with execroot remapping.
    """
    os_suffix = _RUST_TARGET_OS.get((target_os, target_libc))
    if not os_suffix:
        fail = "no rust target triple known for ({}, {})".format(target_os, target_libc or "<unset>")
        raise ValueError(fail)
    triple = "{}-{}".format(target_cpu, os_suffix)
    build_env["CARGO_BUILD_TARGET"] = triple
    linker_var = "CARGO_TARGET_{}_LINKER".format(triple.upper().replace("-", "_"))
    build_env[linker_var] = build_env["CC"]
    _cc_rs_env(build_env, tmpdir, triple)

    # pyo3-ffi refuses to cross-compile without an explicit target Python
    # version. Unused (harmless) for non-PyO3 crates.
    build_env["PYO3_CROSS_PYTHON_VERSION"] = "{}.{}".format(sys.version_info.major, sys.version_info.minor)

    wrapped_with_remap = False
    host_sysroot = build_env.get("RULES_PY_RUST_HOST_SYSROOT")
    if host_sysroot and os.name != "nt":
        merged_sysroot = _merge_rust_sysroot(tmpdir, build_env["RUSTC"], host_sysroot, build_env.get("RULES_PY_RUST_SYSROOT"))
        always_args = ["--remap-path-prefix=" + execroot + "=."] if execroot else []
        always_args.extend(["--sysroot", merged_sysroot])
        _wrap_rustc(
            build_env,
            path.join(tmpdir, ".rules_py_rustc"),
            always_args,
            target_args=["-C", "codegen-units=1"],
            target_triple=triple,
        )
        wrapped_with_remap = bool(execroot)

    # In cross mode maturin name-parses its -i interpreter argument for a
    # "pythonX.Y"-shaped basename instead of executing it; our venv's
    # sys.executable is the generic "python" symlink, which fails that parse
    # — point it at the versioned sibling the venv also provides.
    # Package-supplied maturin args (uv.override_package env — e.g. cargo
    # features) must survive; ours is prepended.
    interpreter_arg = "--interpreter python{}.{}".format(sys.version_info.major, sys.version_info.minor)
    existing = build_env.get("MATURIN_PEP517_ARGS", "")
    build_env["MATURIN_PEP517_ARGS"] = (interpreter_arg + " " + existing).strip()
    return wrapped_with_remap


def _setuptools_rust_manifests(pyproject_data: Mapping[str, object] | None) -> list[str]:
    """Manifest paths declared under [tool.setuptools-rust] ext-modules/bins."""
    tool = (pyproject_data or {}).get("tool", {})
    st_rust = tool.get("setuptools-rust", {}) if isinstance(tool, dict) else {}
    if not isinstance(st_rust, dict):
        return []
    paths: list[str] = []
    for section in ("ext-modules", "bins"):
        entries = st_rust.get(section)
        if not isinstance(entries, list):
            continue
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            rel = entry.get("path", "Cargo.toml")
            if isinstance(rel, str) and rel:
                paths.append(rel)
    return paths


def _manifest_has_workspace(manifest_path: str) -> bool:
    """Whether a Cargo.toml declares a [workspace] table."""
    try:
        with open(manifest_path, "rb") as f:
            data = tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError):
        return False
    return isinstance(data.get("workspace"), dict)


def _shared_workspace_root(
    worktree: str,
    target_manifests: list[str],
    all_manifests: list[str],
) -> str | None:
    """The common [workspace] root manifest if every target manifest belongs to it, else None."""
    norm_worktree = path.normpath(worktree)
    manifest_set = {path.normpath(m) for m in all_manifests}
    workspace_cache: dict[str, bool] = {}

    def _is_workspace(manifest: str) -> bool:
        if manifest not in workspace_cache:
            workspace_cache[manifest] = _manifest_has_workspace(manifest)
        return workspace_cache[manifest]

    roots: set[str] = set()
    for raw_manifest in target_manifests:
        manifest = path.normpath(raw_manifest)
        if _is_workspace(manifest):
            roots.add(manifest)
            continue
        found = None
        parent = path.dirname(path.dirname(manifest))
        while True:
            candidate = path.join(parent, "Cargo.toml")
            if candidate in manifest_set and _is_workspace(candidate):
                found = candidate
                break
            if parent == norm_worktree or path.dirname(parent) == parent:
                break
            parent = path.dirname(parent)
        roots.add(found or manifest)
    return next(iter(roots)) if len(roots) == 1 else None


def _resolve_cargo_manifest(worktree: str, pyproject_data: Mapping[str, object] | None) -> str:
    """The Cargo.toml the backend builds, mirroring the configure tool's resolution.

    maturin honors `[tool.maturin] manifest-path`, else keeps the manifest
    next to pyproject.toml. Injection runs after pre_build_patches, so the
    manifest may be a file a patch added. setuptools-rust honors declarative
    `[[tool.setuptools-rust.ext-modules]]` and `[[tool.setuptools-rust.bins]]`
    manifest paths; when omitted, a single manifest or a single Cargo workspace
    resolves cleanly, while independent workspaces fail explicitly instead of
    locking the wrong workspace.
    """
    manifests = sorted(glob.glob(path.join(worktree, "**", "Cargo.toml"), recursive=True), key=lambda m: (m.count(os.sep), m))
    if not manifests:
        print("Error: the sdist builds Rust but ships no Cargo.toml; nothing to lock or build", file=sys.stderr)
        raise SystemExit(1)

    backend = _build_backend(pyproject_data)
    tool = (pyproject_data or {}).get("tool", {})
    maturin = tool.get("maturin", {}) if isinstance(tool, dict) else {}
    manifest_path = maturin.get("manifest-path") if isinstance(maturin, dict) else None
    if isinstance(manifest_path, str) and manifest_path:
        manifest = path.join(worktree, manifest_path)
        if not path.exists(manifest):
            print(f"Error: [tool.maturin] manifest-path '{manifest_path}' does not exist in the unpacked sdist", file=sys.stderr)
            raise SystemExit(1)
        return manifest
    if backend == "maturin":
        sibling = path.join(worktree, "Cargo.toml")
        if path.exists(sibling):
            return sibling
        print("Error: the maturin sdist has no Cargo.toml next to pyproject.toml", file=sys.stderr)
        raise SystemExit(1)

    declared_rels = _setuptools_rust_manifests(pyproject_data)
    if declared_rels:
        selected: list[str] = []
        for rel in declared_rels:
            manifest = path.normpath(path.join(worktree, rel))
            if not path.exists(manifest):
                print(
                    f"Error: [tool.setuptools-rust] manifest path '{rel}' does not exist in the unpacked sdist",
                    file=sys.stderr,
                )
                raise SystemExit(1)
            if manifest not in selected:
                selected.append(manifest)
        if len(selected) == 1:
            return selected[0]
        root = _shared_workspace_root(worktree, selected, manifests)
        if root:
            return root
        print(
            "Error: [tool.setuptools-rust] declares manifests across independent Cargo workspaces; "
            "injecting a single Cargo.lock for this layout is not supported",
            file=sys.stderr,
        )
        raise SystemExit(1)

    if len(manifests) == 1:
        return manifests[0]
    root = _shared_workspace_root(worktree, manifests, manifests)
    if root:
        return root
    print(
        "Error: the sdist ships {} Cargo.toml files across independent Cargo workspaces and the one "
        "setuptools-rust builds is named in setup.py, which rules_py cannot parse; injecting a "
        "Cargo.lock for this layout is not supported".format(len(manifests)),
        file=sys.stderr,
    )
    raise SystemExit(1)


def _inject_cargo_lock(
    worktree: str,
    lock_path: str,
    cargo: str | None,
    workspace_root: str = "",
) -> str | None:
    """Copy a user-supplied Cargo.lock to the workspace root cargo will build.

    When `workspace_root` is supplied by sdist_build (derived once by the
    configure tool), verifies with `cargo locate-project --workspace` (when
    `cargo` is present) that post-patch sources agree with that workspace root
    before copying, failing loudly if a pre-build patch moved the manifest or
    workspace boundary. Returns the destination, or None when no lock was
    declared.
    """
    if not lock_path:
        return None
    if workspace_root:
        dest_dir = path.normpath(path.join(worktree, workspace_root))
        if not path.exists(path.join(dest_dir, "Cargo.toml")):
            print(
                f"Error: resolved Cargo workspace root '{workspace_root}' has no Cargo.toml in the unpacked sdist",
                file=sys.stderr,
            )
            raise SystemExit(1)
        if cargo:
            manifest = _resolve_cargo_manifest(worktree, _load_pyproject_data(worktree))
            actual_workspace = check_output([
                cargo, "locate-project", "--workspace", "--message-format", "plain", "--manifest-path", manifest,
            ], text=True).strip()
            actual_dir = path.normpath(path.dirname(actual_workspace))
            if actual_dir != dest_dir:
                print(
                    f"Error: post-patch Cargo workspace root '{actual_dir}' disagrees with the "
                    f"repository-time workspace root '{dest_dir}'; pre_build_patches must not change "
                    "Cargo manifest selection or workspace membership",
                    file=sys.stderr,
                )
                raise SystemExit(1)
        dest = path.join(dest_dir, "Cargo.lock")
        shutil.copyfile(lock_path, dest)
        return dest
    if not cargo:
        print("Error: a Cargo.lock was declared but the build has no cargo; the Rust toolchain is not wired", file=sys.stderr)
        raise SystemExit(1)
    manifest = _resolve_cargo_manifest(worktree, _load_pyproject_data(worktree))
    workspace = check_output([
        cargo, "locate-project", "--workspace", "--message-format", "plain", "--manifest-path", manifest,
    ], text=True).strip()
    dest = path.join(path.dirname(workspace), "Cargo.lock")
    shutil.copyfile(lock_path, dest)
    return dest


def _forbid_backend_toolchain_downloads(build_env: dict[str, str]) -> None:
    """Backends must use the toolchain they were given, or fail.

    maturin 1.8+ downloads a Rust toolchain (puccinialin) when it finds no
    cargo: a Rust sdist without a wired toolchain, or one the inference left
    unwired, would then fetch rustc from the network inside the action and
    build with it. Set for every build; it is inert for other backends.
    """
    build_env.setdefault("MATURIN_NO_INSTALL_RUST", "1")


def _configure_cargo_offline(build_env: dict[str, str], vendor_dir: str, has_cargo_lock: bool = False) -> None:
    """Point cargo at the vendored crates and forbid the network.

    CARGO_HOME is the sandbox-local one _compiler_env created for the wired
    toolchain; without a toolchain there is no cargo to configure. When a
    declared lock has no external registry crates, cargo still runs offline so
    it consumes the injected lock instead of resolving over the network.
    """
    cargo_home = build_env.get("CARGO_HOME")
    if not cargo_home or not (vendor_dir or has_cargo_lock):
        return
    if vendor_dir:
        makedirs(cargo_home, exist_ok=True)
        with open(path.join(cargo_home, "config.toml"), "a") as f:
            f.write(
                '[source.crates-io]\nreplace-with = "vendored-sources"\n\n'
                '[source.vendored-sources]\ndirectory = {}\n'.format(json.dumps(_absolutize_path(vendor_dir)))
            )
    build_env["CARGO_NET_OFFLINE"] = "true"


def _configure_cargo_native_env(build_env: dict[str, str], tmpdir: str, execroot: str = "") -> bool:
    """Point rustc at the toolchain's sysroot for a native build.

    Bare rustc infers its sysroot from its own location, which only works
    when rust-std was unpacked next to it. rules_rust's toolchain always
    publishes the sysroot it assembled (RUST_SYSROOT), so pass that
    explicitly; the exec-configured layer's sysroot is the same toolchain in
    native mode and serves as the fallback. Returns True when RUSTC was
    wrapped with execroot remapping.
    """
    sysroot = build_env.get("RULES_PY_RUST_SYSROOT") or build_env.get("RULES_PY_RUST_HOST_SYSROOT")
    if not (build_env.get("CARGO") and sysroot) or os.name == "nt":
        return False
    always_args = ["--remap-path-prefix=" + execroot + "=."] if execroot else []
    always_args.extend(["--sysroot", sysroot])
    _wrap_rustc(
        build_env,
        path.join(tmpdir, ".rules_py_rustc"),
        always_args,
        target_args=["-C", "codegen-units=1"],
        target_triple=None,
    )
    return bool(execroot)


def _remap_rust_paths(env: dict[str, str], tmpdir: str, execroot: str) -> None:
    """Map the per-action execroot out of the paths rustc embeds."""
    flag = "--remap-path-prefix=" + execroot + "=."
    if os.name == "nt":
        # Windows can't run the script wrapper. A rustflags variable the build
        # sets has already replaced the package's own rustflags, so extend it.
        rustflags = env.get("CARGO_ENCODED_RUSTFLAGS")
        if rustflags is None and "RUSTFLAGS" in env:
            rustflags = "\x1f".join(env["RUSTFLAGS"].split())
        if rustflags is not None:
            env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(f for f in (rustflags, flag) if f)
        return
    # A wrapper rather than a rustflags variable, which would replace the
    # package's own rustflags.
    if env.get("RUSTC"):
        _wrap_rustc(env, path.join(tmpdir, ".rules_py_rustc_remap"), [flag])


def _sbom_source_url(source_root: str) -> str:
    """The file URL Cargo records for a package under source_root."""
    root = source_root.replace("\\", "/")
    if not root.startswith("/"):
        root = "/" + root
    return "file://" + quote(root, safe="/:!$&'()*+,;=@[]^|")


def _stabilize_sboms(wheel: str, source_root: str) -> None:
    """Replace the per-sandbox source root that maturin's SBOMs record with its basename."""
    old = _sbom_source_url(source_root).encode()
    new = _sbom_source_url(path.basename(source_root)).encode()
    with zipfile.ZipFile(wheel) as zin:
        infos = zin.infolist()
        changed = {}
        for info in infos:
            parts = info.filename.split("/")
            if len(parts) == 3 and parts[0].endswith(".dist-info") and parts[1] == "sboms":
                data = zin.read(info)
                if old in data:
                    changed[info.filename] = data.replace(old, new)
        if not changed:
            return
        record_name = next(i.filename for i in infos if i.filename.count("/") == 1 and i.filename.endswith(".dist-info/RECORD"))
        record_lines = []
        for line in zin.read(record_name).decode().split("\n"):
            row = next(csv.reader([line])) if line else []
            if row and row[0] in changed:
                data = changed[row[0]]
                digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
                out = io.StringIO()
                csv.writer(out, lineterminator="").writerow([row[0], "sha256=" + digest, len(data)])
                line = out.getvalue()
            record_lines.append(line)
        changed[record_name] = "\n".join(record_lines).encode()

        rewritten = wheel + ".rewritten"
        with zipfile.ZipFile(rewritten, "w") as zout:
            for info in infos:
                copy = zipfile.ZipInfo(info.filename, info.date_time)
                copy.compress_type = info.compress_type
                copy.create_system = info.create_system
                copy.external_attr = info.external_attr
                if info.filename in changed:
                    zout.writestr(copy, changed[info.filename])
                else:
                    copy.file_size = info.file_size
                    with zin.open(info) as src, zout.open(copy, "w") as dst:
                        shutil.copyfileobj(src, dst)
    os.replace(rewritten, wheel)


def _build_backend(pyproject_data: Mapping[str, object] | None) -> str | None:
    """The [build-system].build-backend value, or None when undeclared."""
    build_system = (pyproject_data or {}).get("build-system", {})
    if not isinstance(build_system, dict):
        return None
    backend = build_system.get("build-backend")
    return backend if isinstance(backend, str) else None


def _legacy_metadata_conflicts_with_pyproject(worktree: str) -> bool:
    setup_py = path.join(worktree, "setup.py")
    pyproject_data = _load_pyproject_data(worktree)
    if not (pyproject_data and path.exists(setup_py)):
        return False

    build_system = pyproject_data.get("build-system", {})
    if not isinstance(build_system, dict):
        return False
    build_backend = build_system.get("build-backend")
    if build_backend not in _SETUPTOOLS_BACKENDS:
        return False

    project = pyproject_data.get("project")
    if not isinstance(project, dict) or not project:
        return False

    dynamic_value = project.get("dynamic", [])
    if not isinstance(dynamic_value, list):
        return False
    dynamic = {value for value in dynamic_value if isinstance(value, str)}
    legacy_metadata = _load_text(setup_py) + "\n" + _load_text(path.join(worktree, "setup.cfg"))

    return (
        ("dependencies" not in project and "dependencies" not in dynamic and "install_requires" in legacy_metadata) or
        (
            "optional-dependencies" not in project and
            "optional-dependencies" not in dynamic and
            "extras_require" in legacy_metadata
        )
    )


def _wheel_platform_identity(target_os: str, target_cpu: str) -> tuple[str, str]:
    """The wheel platform-tag OS and CPU spellings for a Bazel OS/CPU constraint pair."""
    if target_os == "darwin":
        wheel_os = "macosx"
        wheel_cpu = "arm64" if target_cpu == "aarch64" else target_cpu
    elif target_os == "windows":
        wheel_os = "win"
        if target_cpu == "x86_64":
            wheel_cpu = "amd64"
        elif target_cpu == "aarch64":
            wheel_cpu = "arm64"
        else:
            wheel_cpu = target_cpu
    else:
        wheel_os = target_os
        if target_cpu == "x86":
            wheel_cpu = "i686"
        elif target_cpu == "arm":
            wheel_cpu = "armv7l"
        else:
            wheel_cpu = target_cpu
    return wheel_os, wheel_cpu


def _wheel_platform_error(
    wheel_filename: str,
    target_os: str,
    target_cpu: str,
    host_os: str | None = None,
) -> str | None:
    """Check a built wheel's platform tag against the requested target platform.

    Returns an error message when the tag names the wrong platform, None when
    it matches or no target was requested. The platform tag is the last
    dash-separated component of the filename (PEP 427); -none-any wheels are
    exempt — they carry no platform identity. host_os is injectable for tests
    and defaults to the running host.
    """
    if not target_os or not target_cpu:
        return None
    if wheel_filename.endswith("-none-any.whl"):
        return None

    platform_tag = wheel_filename.rsplit("-", 1)[-1].rsplit(".", 1)[0].lower()
    expected_os, expected_cpu = _wheel_platform_identity(target_os, target_cpu)

    if host_os is None:
        host_os = _platform.system().lower()
    host_wheel_os, _ = _wheel_platform_identity(host_os, "")

    # A tag naming the host's OS on a foreign-target build is the signature
    # of the backend compiling for the machine it runs on: report it as the
    # leak it is rather than a generic mismatch.
    if target_os != host_os and host_wheel_os in platform_tag:
        return (
            "Error: wheel platform tag '{}' contains exec host OS '{}' instead of "
            "target OS '{}'.".format(platform_tag, host_wheel_os, expected_os)
        )
    if expected_os not in platform_tag:
        return "Error: wheel platform tag '{}' does not contain target OS '{}'.".format(platform_tag, expected_os)

    # macOS universal2 wheels carry both architectures in one binary; either
    # darwin CPU target is satisfied by them.
    if target_os == "darwin" and "universal2" in platform_tag:
        return None
    if expected_cpu not in platform_tag:
        return "Error: wheel platform tag '{}' does not contain target CPU '{}'.".format(platform_tag, expected_cpu)
    return None


def _load_cc_deps_info(info_path: str, execroot_marker: str | None) -> dict[str, list[str]]:
    """Load the cc_deps params file, re-anchoring its execroot-relative paths.

    The rule emits every path prefixed with `execroot_marker` because only
    execroot-relative paths exist at analysis time. build_helper still runs at
    the execroot here (the backend chdir happens in the child process), so
    `os.getcwd()` is the execroot the marker must expand to.
    """
    import json

    if not execroot_marker:
        # Defensive: the rule always pairs the two flags; without the marker the
        # paths below cannot be anchored.
        print(
            "Error: --cc-deps-info requires --execroot-marker to anchor its paths.",
            file=sys.stderr,
        )
        exit(1)

    with open(info_path, encoding="utf-8") as f:
        raw = json.load(f)

    execroot = os.getcwd()
    info: dict[str, list[str]] = {}
    for key in ("compile_flags", "link_objects", "link_libraries", "link_flags"):
        values: list[str] = []
        for value in raw.get(key, []):
            resolved = value.replace(execroot_marker, execroot)
            if execroot_marker in resolved:
                print(
                    "Error: execroot marker survived substitution in cc_deps "
                    "{}: {!r}".format(key, resolved),
                    file=sys.stderr,
                )
                exit(1)
            values.append(resolved)
        info[key] = values
    return info


def _require_setuptools_floor() -> None:
    """Fail unless the build venv's setuptools understands DIST_EXTRA_CONFIG."""
    from importlib.metadata import PackageNotFoundError, version

    # DIST_EXTRA_CONFIG landed in setuptools 65.4.0; older setuptools silently
    # ignores the [build_ext] config we hand it, dropping the linked archives.
    try:
        found = version("setuptools")
    except PackageNotFoundError:
        print(
            "Error: cc_deps requires setuptools >= 65.4.0 in the build "
            "environment, but setuptools is not installed. Add setuptools to your "
            "uv.lock / default_build_dependencies.",
            file=sys.stderr,
        )
        exit(1)

    parts = found.split(".")
    try:
        version_tuple = (int(parts[0]), int(parts[1]) if len(parts) > 1 else 0)
    except (IndexError, ValueError):
        print(
            "Error: cc_deps requires setuptools >= 65.4.0, but could not parse the "
            "installed setuptools version {!r}.".format(found),
            file=sys.stderr,
        )
        exit(1)

    if version_tuple < (65, 4):
        print(
            "Error: cc_deps requires setuptools >= 65.4.0 (for DIST_EXTRA_CONFIG), "
            "but the build environment has {}. Update setuptools in your uv.lock / "
            "default_build_dependencies.".format(found),
            file=sys.stderr,
        )
        exit(1)


def _has_whitespace(value: str) -> bool:
    return any(character.isspace() for character in value)


def _cc_deps_include_path(flag: str) -> str | None:
    """Return the directory carried by an -I/-iquote/-isystem/-F flag, else None."""
    for prefix in ("-iquote", "-isystem", "-I", "-F"):
        if flag.startswith(prefix):
            return flag[len(prefix):]
    return None


def _reject_unsplittable_cc_deps(info: dict[str, list[str]]) -> None:
    """Reject values setuptools/CPPFLAGS/LDFLAGS would split, naming the offender.

    setuptools splits `[build_ext] link_objects` and `libraries` on whitespace
    or comma, and CPPFLAGS/LDFLAGS are word-split downstream, so a path
    containing either survives neither. The execroot itself can carry a space
    (a user home directory), so this is exactly the case the guard catches.
    """
    # os.pathsep does not appear in setuptools' link_objects split rule
    # (whitespace/comma only), but the guard keeps it as an over-conservative
    # fail-safe: a colon-bearing archive path has no legitimate source here.
    for link_object in info["link_objects"]:
        if _has_whitespace(link_object) or "," in link_object or pathsep in link_object:
            print(
                "Error: cc_deps link object path {!r} contains whitespace, a "
                "comma, or {!r}; setuptools splits [build_ext] link_objects on "
                "whitespace/comma and would mangle it. This usually means the "
                "Bazel output base (execroot) contains a space; choose an "
                "--output_base without spaces.".format(link_object, pathsep),
                file=sys.stderr,
            )
            exit(1)
    for library in info["link_libraries"]:
        if _has_whitespace(library) or "," in library:
            print(
                "Error: cc_deps library name {!r} contains whitespace or a "
                "comma; setuptools splits [build_ext] libraries on those and "
                "would mangle it.".format(library),
                file=sys.stderr,
            )
            exit(1)
    # -D defines are deliberately unguarded (binding decision): they carry
    # symbols, not paths, and CPPFLAGS is the only channel that can express K=V.
    for flag in info["compile_flags"]:
        include = _cc_deps_include_path(flag)
        if include is not None and _has_whitespace(include):
            print(
                "Error: cc_deps compile search path {!r} contains whitespace; "
                "CPPFLAGS is word-split downstream and would mangle it. This "
                "usually means the Bazel output base (execroot) contains a space; "
                "choose an --output_base without spaces.".format(include),
                file=sys.stderr,
            )
            exit(1)
    # LDFLAGS is word-split downstream, so a whitespace-bearing token is
    # unrepresentable, whether it's an execroot-anchored path
    # (e.g. -Wl,--version-script,<execroot>/.../vs.lds) or a user linkopt that
    # happens to carry a space. Guard every link flag, not just the
    # execroot-anchored ones.
    for flag in info["link_flags"]:
        if _has_whitespace(flag):
            print(
                "Error: cc_deps link flag {!r} contains whitespace; it is "
                "appended to LDFLAGS, which is word-split downstream, so no "
                "single flag can carry a space. This usually means the Bazel "
                "output base (execroot) contains a space; choose an "
                "--output_base without spaces.".format(flag),
                file=sys.stderr,
            )
            exit(1)


def _package_build_ext_option(worktree: str, option: str) -> str | None:
    """Return a `[build_ext]` option value from the package's setup.cfg, if any.

    DIST_EXTRA_CONFIG REPLACES (never merges) same-named options, so the
    package's own value has to be folded back in explicitly. Tolerant of a
    missing setup.cfg; warns but continues if an existing one will not parse.
    """
    import configparser

    setup_cfg = path.join(worktree, "setup.cfg")
    if not path.exists(setup_cfg):
        return None

    parser = configparser.ConfigParser(interpolation=None)
    try:
        parser.read(setup_cfg, encoding="utf-8")
    except configparser.Error:
        print(
            "Warning: ignoring [build_ext] settings in {} (could not parse it).".format(setup_cfg),
            file=sys.stderr,
        )
        return None

    if parser.has_option("build_ext", option):
        return parser.get("build_ext", option)
    return None


def _merged_build_ext_value(worktree: str, option: str, values: list[str]) -> str:
    """Join our `values` for a [build_ext] option behind the package's own value."""
    ours = " ".join(values)
    package_value = _package_build_ext_option(worktree, option)
    if not package_value:
        return ours
    # configparser may return a multi-line value; collapse it to one physical
    # line so our generated cfg stays well-formed. The option is whitespace/comma
    # split downstream, so token semantics are preserved, and the package's
    # entries stay worktree-relative (they resolve because the backend's cwd is
    # the worktree).
    package_value = " ".join(package_value.split())
    return "{} {}".format(package_value, ours) if ours else package_value


def _build_extra_config_text(info: dict[str, list[str]], worktree: str) -> str:
    """Render the DIST_EXTRA_CONFIG `[build_ext]` file for the link inputs.

    include_dirs and defines are deliberately omitted: they ride CPPFLAGS
    instead (a cfg `define` cannot express K=V macros, and CPPFLAGS reaches
    custom build commands too).
    """
    lines = ["[build_ext]"]
    if info["link_objects"]:
        lines.append("link_objects = {}".format(
            _merged_build_ext_value(worktree, "link_objects", info["link_objects"]),
        ))
    if info["link_libraries"]:
        lines.append("libraries = {}".format(
            _merged_build_ext_value(worktree, "libraries", info["link_libraries"]),
        ))
    return "\n".join(lines) + "\n"


def _append_cc_deps_env(env: dict[str, str], key: str, additions: list[str]) -> None:
    """Append flags to an env var, preserving any user value as the prefix."""
    if not additions:
        return
    addition = " ".join(additions)
    existing = env.get(key)
    env[key] = "{} {}".format(existing, addition) if existing else addition


def _apply_cc_deps(
    env: dict[str, str],
    info_path: str,
    execroot_marker: str | None,
    worktree: str,
    tmp_root: str,
    msvc: bool = False,
) -> None:
    """Route cc_deps compile/link inputs into the setuptools build.

    Mutates `env` in place: appends compile flags to CPPFLAGS and exotic link
    flags to LDFLAGS, and points DIST_EXTRA_CONFIG at a `[build_ext]` file (in
    tmp_root, never the worktree) carrying the static archives and `-l`
    libraries. Only runs when `--cc-deps-info` was passed, so the no-cc_deps
    path is unchanged.
    """
    if msvc:
        print(
            "Error: cc_deps is not supported with MSVC (--msvc / cl.exe) builds.",
            file=sys.stderr,
        )
        exit(1)

    info = _load_cc_deps_info(info_path, execroot_marker)

    # cc_deps is a setuptools-only feature in v1; refuse other backends loudly
    # rather than silently dropping the inputs.
    backend = _build_backend(_load_pyproject_data(worktree))
    if backend not in _SETUPTOOLS_BACKENDS:
        print(
            "Error: cc_deps is only supported with the setuptools build backend, "
            "but this package declares build-backend {!r}. cc_deps injects "
            "setuptools [build_ext] settings, which other backends ignore.".format(backend),
            file=sys.stderr,
        )
        exit(1)

    _require_setuptools_floor()

    # Never merge with a user-provided DIST_EXTRA_CONFIG (v1 owns it).
    if "DIST_EXTRA_CONFIG" in env:
        print(
            "Error: cc_deps needs DIST_EXTRA_CONFIG, but it is already set in the "
            "build environment. Remove it from `env` to use cc_deps.",
            file=sys.stderr,
        )
        exit(1)

    # DIST_EXTRA_CONFIG lives only in setuptools' local distutils.
    if env.get("SETUPTOOLS_USE_DISTUTILS") == "stdlib":
        print(
            "Error: cc_deps requires setuptools' local distutils, but "
            "SETUPTOOLS_USE_DISTUTILS=stdlib is set. Unset it (or set it to "
            "\"local\") to use cc_deps.",
            file=sys.stderr,
        )
        exit(1)
    env.setdefault("SETUPTOOLS_USE_DISTUTILS", "local")

    _reject_unsplittable_cc_deps(info)

    # The config file lives in tmp_root, never the worktree.
    config_path = path.join(tmp_root, "cc_deps_extra.cfg")
    with open(config_path, "w", encoding="utf-8") as f:
        f.write(_build_extra_config_text(info, worktree))
    env["DIST_EXTRA_CONFIG"] = config_path

    # Compose additively; any user CPPFLAGS/LDFLAGS stay in front.
    _append_cc_deps_env(env, "CPPFLAGS", info["compile_flags"])
    _append_cc_deps_env(env, "LDFLAGS", info["link_flags"])


PARSER = ArgumentParser()
PARSER.add_argument("srcarchive")
PARSER.add_argument("output", help="Path the single built wheel is written to")
PARSER.add_argument("--monitor-memory", action="store_true")
PARSER.add_argument("--cargo-vendor-dir", default="", help="Cargo vendor directory; cargo runs offline against it")
PARSER.add_argument("--cargo-lock", default="", help="Cargo.lock to place at the source tree's Cargo workspace root")
PARSER.add_argument("--cargo-workspace-root", default="", help="Worktree-relative Cargo workspace root directory resolved by the configure tool")
PARSER.add_argument(
    "--config-setting",
    action="append",
    default=[],
    dest="config_settings",
    help="PEP 517 config setting KEY=VALUE forwarded to the backend via `build -C` (repeatable)",
)
PARSER.add_argument("--validate-anyarch", action="store_true")
PARSER.add_argument("--patch-strip", type=int, default=1, help="Strip count for patch (-p)")
PARSER.add_argument("--patch", action="append", default=[], dest="patches", help="Patch file to apply (repeatable)")
PARSER.add_argument("--execroot-marker", help="Token in env values to replace with the absolute execroot")
PARSER.add_argument("--cc-deps-info", help="Path to the cc_deps compile/link params file to inject")
PARSER.add_argument("--cross", action="store_true", help="Cross-compilation mode: target platform != exec platform")
PARSER.add_argument("--toolchain-flags", action="store_true", help="CFLAGS/CXXFLAGS/LDFLAGS/LDSHAREDFLAGS carry the C++ toolchain's action flags")
PARSER.add_argument("--clang-cl-flags", help="clang-cl build: JSON file of the toolchain's flag lists; setuptools' MSVC compiler runs the toolchain's clang-cl, lld-link and llvm-lib")
PARSER.add_argument("--msvc", action="store_true", help="cl.exe build: the environment carries PATH, INCLUDE and LIB, and no GNU-style compiler variables are set")
PARSER.add_argument("--target-os", default="", help="Target platform OS the wheel must be tagged for (linux, darwin, windows)")
PARSER.add_argument("--target-libc", default="", help="Target platform C library the wheel must link against (glibc, musl, libsystem)")
PARSER.add_argument("--target-cpu", default="", help="Target platform CPU the wheel must be tagged for (x86_64, aarch64, ...)")

def _open_build_log() -> io.TextIOWrapper:
    """A scratch file for the backend's output that survives bytes which are not valid text."""
    return TemporaryFile(mode="w+", encoding="utf-8", errors="replace")


def _short_worktree_root(output: str) -> str:
    """A per-output directory short enough for Windows MAX_PATH.

    Outside the execroot, whose Cargo.toml cargo would otherwise claim as the
    workspace of the unpacked package.
    """
    digest = hashlib.sha256(path.abspath(output).encode()).hexdigest()[:10]
    return path.join(gettempdir(), "_pep517", digest)


def _shorten_bin_dirs(env: dict[str, str], short_root: str) -> None:
    """Copy the whl_install bin/ dirs on PATH under short_root.

    They sit deep in the runfiles tree and hold maturin.exe and friends, which
    CreateProcess cannot start past MAX_PATH (WinError 206).
    """
    entries = env.get("PATH", "").split(pathsep)
    for i, entry in enumerate(entries):
        if entry.endswith("actual_install.install" + os.sep + "bin") and path.isdir(entry):
            entries[i] = path.join(short_root, "bin", str(i))
            shutil.copytree(entry, entries[i])
    env["PATH"] = pathsep.join(entries)


def _remove_tree(root: str) -> None:
    """Remove root, best effort, including read-only entries.

    copytree and unpack_archive keep the read-only modes of Bazel inputs and
    archive members. Windows refuses to delete a read-only file, so clear the
    mode and retry rather than leave a stale tree that the next copytree
    into the same short root trips over.
    """

    def make_writable_and_retry(function: Callable[[str], object], failed_path: str, _exc: object) -> None:
        try:
            # The parent too: POSIX needs a writable directory to unlink from.
            for p in (path.dirname(failed_path), failed_path):
                chmod(p, os.lstat(p).st_mode | stat.S_IWRITE)
            function(failed_path)
        except OSError:
            pass

    if not path.lexists(root):
        return
    if sys.version_info >= (3, 12):
        shutil.rmtree(root, onexc=make_writable_and_retry)
    else:
        shutil.rmtree(root, onerror=make_writable_and_retry)


def main() -> None:
    opts, _ = PARSER.parse_known_args()

    tmp_root = path.abspath(opts.output) + ".tmp"
    # Sandboxed/remote actions get a fresh root each run, so we don't expect a stale tmp_root to exist.
    makedirs(tmp_root, exist_ok=False)

    t = path.join(tmp_root, "worktree")
    short_root = None
    if os.name == "nt":
        # Unpacked deep under the execroot, sdist paths overflow MAX_PATH
        # (LNK1104, WinError 206).
        short_root = _short_worktree_root(opts.output)
        _remove_tree(short_root)
        atexit.register(_remove_tree, short_root)
        t = path.join(short_root, "w")

    shutil.unpack_archive(opts.srcarchive, t)

    # Annoyingly, unpack_archive creates a subdir in the target. Update t
    # accordingly. Not worth the eng effort to prevent creating this dir.
    t = path.join(t, listdir(t)[0])

    if opts.patches:
        for patch_file in opts.patches:
            abs_patch = path.abspath(patch_file)
            # --no-backup-if-mismatch: a fuzz/offset apply otherwise drops a
            # `<file>.orig` into the worktree that gets swept into the built wheel.
            patch_cmd = [
                "patch",
                "--no-backup-if-mismatch",
                "-p{}".format(opts.patch_strip),
                "-i",
                abs_patch,
            ]
            try:
                check_call(patch_cmd, cwd=t)
            except CalledProcessError as exc:
                # Fail with a concise reason on stderr instead of a Python traceback.
                print(
                    "Error: failed to apply patch {} (patch exited {}).".format(abs_patch, exc.returncode),
                    file=sys.stderr,
                )
                exit(1)


    # Backends take an output directory, not a file: build into a scratch dir.
    outdir = path.join(tmp_root, "dist")
    makedirs(outdir)

    # Preserve PATH so native sdist builds can find compilers (clang, gcc),
    # and re-point CC/CXX/etc. through wrapper scripts in tmp_root so the
    # Bazel-supplied workspace-relative compiler paths survive the cwd
    # change into the worktree.
    build_env = _compiler_env(
        tmp_root,
        opts.execroot_marker,
        cross=opts.cross,
        target_os=opts.target_os,
        target_cpu=opts.target_cpu,
        msvc=opts.msvc,
        toolchain_flags=opts.toolchain_flags,
        clang_cl_flags=opts.clang_cl_flags,
    )
    if short_root:
        _shorten_bin_dirs(build_env, short_root)

    _forbid_backend_toolchain_downloads(build_env)
    _configure_cargo_offline(build_env, opts.cargo_vendor_dir, has_cargo_lock=bool(opts.cargo_lock))
    _inject_cargo_lock(t, opts.cargo_lock, build_env.get("CARGO"), workspace_root=opts.cargo_workspace_root)

    if opts.cc_deps_info:
        _apply_cc_deps(
            build_env,
            opts.cc_deps_info,
            opts.execroot_marker,
            t,
            tmp_root,
            msvc=opts.msvc,
        )

    rustc_wrapped = False
    if _legacy_metadata_conflicts_with_pyproject(t):
        print(
            "Warning: falling back to setup.py because pyproject.toml omits dynamic dependency metadata "
            "that setuptools still reads from setup.py/setup.cfg.",
            file=sys.stderr,
        )
        if opts.config_settings:
            raise SystemExit(
                "Error: config_settings need the PEP 517 frontend, but this sdist falls back to "
                "`setup.py bdist_wheel` (its pyproject.toml omits dynamic metadata setuptools reads from setup.py/setup.cfg)."
            )
        cmd = [
            sys.executable,
            path.realpath(path.join(t, "setup.py")),
            "bdist_wheel",
            "--dist-dir",
            outdir,
        ]
    elif path.exists(path.join(t, "pyproject.toml")) or path.exists(path.join(t, "setup.py")):
        # Always use `python -m build` (PEP 517 frontend). For setup.py-only
        # packages without a pyproject.toml, build creates a minimal PEP 517
        # shim automatically. --no-isolation ensures it uses the deps we've
        # already provided in the build venv rather than trying to pip-install.
        # Routing legacy setup_requires=… packages (e.g. googlemaps 4.10.0)
        # through setup.py directly triggers setuptools' deprecated
        # fetch_build_eggs path, which crashes on modern packaging.
        #
        # --skip-dependency-check disables `build`'s validation of
        # `[build-system].requires` against the active venv. The
        # validation is redundant under --no-isolation (we already
        # commit to managing the venv) and rejects packages that pile
        # unrelated dev tooling into `requires` — cdifflib 1.2.9 lists
        # pytest/ruff/twine there, none of which are actually needed
        # to compile its C extension.
        cmd = [
            sys.executable,
            "-m", "build",
            "--wheel",
            "--no-isolation",
            "--skip-dependency-check",
            "--outdir", outdir,
        ]
        # `build -C` accumulates repeated keys into a list for the backend, so
        # package settings never collide with the settings the cross branch adds.
        # Each is one `--config-setting=` argument so a setting starting with
        # `-` (e.g. setuptools' `--global-option=...`) isn't parsed as an option.
        for setting in opts.config_settings:
            cmd.append("--config-setting=" + setting)

        # meson-python only synthesizes its own cross file for macOS
        # ARCHFLAGS/cibuildwheel shapes; everything else configures as a
        # native build and fails meson's compiler sanity checks. Hand it
        # ours (see _generate_meson_cross_file).
        execroot = os.getcwd()
        if opts.cross:
            backend = _build_backend(_load_pyproject_data(t))
            if backend == "mesonpy":
                cross_file = _generate_meson_cross_file(tmp_root, build_env, opts.target_os, opts.target_cpu)
                cmd.append("--config-setting=setup-args=--cross-file=" + cross_file)
            elif backend == "scikit_build_core.build":
                toolchain = _generate_cmake_toolchain_file(tmp_root, build_env, opts.target_os, opts.target_cpu)
                cmd.append("--config-setting=cmake.toolchain-file=" + toolchain)
            if _needs_cargo_cross_env(build_env):
                rustc_wrapped = _configure_cargo_cross_env(
                    build_env, tmp_root, opts.target_os, opts.target_cpu, opts.target_libc, execroot=execroot
                )
        else:
            rustc_wrapped = _configure_cargo_native_env(build_env, tmp_root, execroot=execroot)
    else:
        print("Error: Unable to detect build command! Neither pyproject.toml nor setup.py found!", file=sys.stderr)
        raise SystemExit(1)

    # Remap execroot paths when rustc was not already wrapped above (or on Windows).
    if not rustc_wrapped:
        _remap_rust_paths(build_env, tmp_root, os.getcwd())

    with _open_build_log() as build_log:
        try:
            if opts.monitor_memory:
                # Generated build tools include this dependency only when the
                # corresponding wheel opts into monitoring.
                from uv.private.pep517_whl.tools.memory_monitor import run_with_memory_monitor

                run_with_memory_monitor(
                    cmd,
                    cwd=t,
                    env=build_env,
                    stdout=build_log,
                    wheel=path.basename(opts.srcarchive),
                )
            else:
                run(cmd, cwd=t, env=build_env, stdout=build_log, stderr=STDOUT, check=True)
        except CalledProcessError:
            build_log.seek(0)
            output = build_log.read()
            if output:
                sys.stderr.write(output)
                if not output.endswith("\n"):
                    sys.stderr.write("\n")
            print("Error: Build failed!\nSee {} for the sandbox".format(t), file=sys.stderr)
            exit(1)

    inventory = listdir(outdir)

    if len(inventory) != 1:
        print("Error: Expected exactly one built wheel, found {}!\nSee {} for the sandbox".format(len(inventory), t), file=sys.stderr)
        exit(1)

    if opts.validate_anyarch and not inventory[0].endswith("-none-any.whl"):
        print("Error: Target was anyarch but built a none-any wheel!\nSee {} for the sandbox".format(t), file=sys.stderr)
        exit(1)

    tag_error = _wheel_platform_error(inventory[0], opts.target_os, opts.target_cpu)
    if tag_error:
        print("{}\nSee {} for the sandbox".format(tag_error, t), file=sys.stderr)
        exit(1)

    built = path.join(outdir, inventory[0])
    _stabilize_sboms(built, t)
    os.replace(built, path.abspath(opts.output))


if __name__ == "__main__":
    main()
