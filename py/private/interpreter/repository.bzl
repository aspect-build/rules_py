"""Repository rules for Python interpreter toolchains."""

load("@rules_python//python:features.bzl", rules_python_features = "features")
load(":exclude_feature.bzl", "INTERPRETER_FEATURES")

_PYTHON_VERSION_FLAG = "@rules_py//py/private/interpreter:python_version"
_RPY_VERSION_FLAG = "@rules_python//python/config_settings:python_version"
_FREETHREADING_FLAG = "@rules_py//py/private/interpreter:freethreaded"
_EXCLUDE_FEATURE_FLAG = "@rules_py//py/private/interpreter:exclude_feature"

def _leading_int(text):
    digits = ""
    for char in text.elems():
        if not char.isdigit():
            break
        digits += char
    return int(digits) if digits else None

def _has_py_cc_platform_attrs(version):
    """Whether rules_python `version` lets py_cc_toolchain take sys_platform, platform_machine and libc.

    They arrived in rules_python 2.3.0, and no `features` flag announces them.
    An unreleased rules_python reports an empty version and is taken as current;
    a version that does not start with a number is taken as too old, so the
    generated BUILD file still loads.
    """
    if not version:
        return True
    parts = version.split("-")[0].split("+")[0].split(".")
    major = _leading_int(parts[0])
    if major == None:
        return False
    minor = _leading_int(parts[1]) if len(parts) > 1 else 0
    return (major, minor or 0) >= (2, 3)

_PY_CC_PLATFORM_ATTRS = _has_py_cc_platform_attrs(rules_python_features.version)

def _host_triple(os_name, arch):
    """The PBS target triple of the interpreter that runs on a host."""
    os_name = os_name.lower()
    if os_name.startswith("windows"):
        system = "pc-windows-msvc"
    elif os_name.startswith("mac os"):
        system = "apple-darwin"
    else:
        system = "unknown-{}-gnu".format(os_name)
    return "{}-{}".format({"amd64": "x86_64", "arm64": "aarch64"}.get(arch, arch), system)

def _python_bin(platform):
    """The interpreter's path in the install tree for a PBS target triple."""
    return "python.exe" if "windows" in platform else "bin/python3"

def _stdlib_dir(major, minor, abi_flags, is_windows):
    """The standard library's directory in the install tree."""
    if is_windows:
        return "Lib"

    # A free-threaded build's standard library is lib/python3.14t, not
    # lib/python3.14.
    return "lib/python{}.{}{}".format(major, minor, "t" if "t" in abi_flags else "")

# Before Python 3.11, marshal writes a frozenset of strings in hash order, so a
# fixed hash seed keeps the bytecode the same on every fetch. Python's -I would
# ignore the seed; an empty value is as good as unset for the variables that
# would change the bytecode, its path or what the compiler imports.
_COMPILE_ENV = {
    "PYTHONHASHSEED": "0",
    "PYTHONHOME": "",
    "PYTHONOPTIMIZE": "",
    "PYTHONPATH": "",
    "PYTHONPYCACHEPREFIX": "",
}

def _compile_stdlib(rctx, stdlib, is_windows, expect_version):
    """Compiles the standard library beside its sources and removes the bundled pip."""
    platform = rctx.attr.platform
    host = _host_triple(rctx.os.name, rctx.os.arch)
    compilers = rctx.attr.bytecode_compilers
    if host not in compilers:
        fail("bytecode_compilers of {} has no interpreter for the host {}; it has: {}".format(
            rctx.name,
            host,
            ", ".join(sorted(compilers)),
        ))
    script = rctx.path(Label("//py/private:pyc_compile.py"))

    rctx.delete(stdlib + "/site-packages")
    for entry in rctx.path("Scripts" if is_windows else "bin").readdir():
        if entry.basename.startswith("pip"):
            rctx.delete(entry)

    interpreter = _python_bin(platform)
    if host != platform:
        url, sha256 = compilers[host]
        rctx.download_and_extract(
            url = [url],
            output = "_compiler",
            sha256 = sha256,
            stripPrefix = rctx.attr.strip_prefix,
        )
        interpreter = "_compiler/" + _python_bin(host)

    excludes = _feature_filegroups(stdlib, is_windows)[1]
    result = rctx.execute([
        rctx.path(interpreter),
        "-s",
        "-S",
        "-B",
        script,
        "--invalidation-mode=unchecked-hash",
        "--expect-version=" + expect_version,
        "--stdlib=" + stdlib,
    ] + ["--exclude=" + pattern for pattern in excludes], environment = _COMPILE_ENV)
    if result.return_code:
        fail("compiling the standard library of {} failed: {}".format(rctx.name, result.stderr))
    rctx.delete("_compiler")

def _pycache_glob(source):
    """The files CPython writes when it imports a source that has no bytecode."""
    directory, _, name = source.rpartition("/")
    return "{}/__pycache__/{}.*.pyc".format(directory, name.removesuffix(".py"))

def _python_interpreter_impl(rctx):
    """Downloads and extracts a Python interpreter from PBS."""
    url = rctx.attr.url
    platform = rctx.attr.platform

    python_version = rctx.attr.python_version
    sha256 = rctx.attr.sha256
    strip_prefix = rctx.attr.strip_prefix
    rctx.download_and_extract(
        url = [url],
        sha256 = sha256,
        stripPrefix = strip_prefix,
    )

    # Determine the Python binary path
    is_macos = "apple-darwin" in platform
    is_windows = "windows" in platform
    python_bin = _python_bin(platform)
    version_parts = python_version.split(".")
    major = version_parts[0]
    minor = version_parts[1]
    micro = version_parts[2] if len(version_parts) > 2 else "0"
    releaselevel = "final"
    serial = "0"
    for marker, level in [("rc", "candidate"), ("b", "beta"), ("a", "alpha")]:
        marker_index = micro.find(marker)
        if marker_index >= 0:
            serial = micro[marker_index + len(marker):] or "0"
            micro = micro[:marker_index] or "0"
            releaselevel = level
            break

    sys_platform, platform_machine, libc = _platform_markers(platform)

    # Delete terminfo symlink loops on newer PBS releases (linux only)
    if "linux" in platform:
        rctx.delete("share/terminfo")

    stdlib_bytecode = bool(rctx.attr.bytecode_compilers)
    if stdlib_bytecode:
        _compile_stdlib(
            rctx,
            stdlib = _stdlib_dir(major, minor, rctx.attr.abi_flags, is_windows),
            is_windows = is_windows,
            expect_version = "{}.{}".format(major, minor) if releaselevel == "final" else python_version,
        )

    rctx.file("BUILD.bazel", content = _build_file_content(
        abi_flags = rctx.attr.abi_flags,
        symlinks = {} if is_windows else _find_symlinks(rctx.path(".")),
        sys_platform = sys_platform,
        platform_machine = platform_machine,
        libc = libc,
        platform_attrs = _PY_CC_PLATFORM_ATTRS,
        major = major,
        minor = minor,
        micro = micro,
        python_bin = python_bin,
        is_macos = is_macos,
        is_windows = is_windows,
        releaselevel = releaselevel,
        serial = serial,
        archive = rctx.attr.archive,
        stdlib_bytecode = stdlib_bytecode,
    ))

    return rctx.repo_metadata(reproducible = True)

def _platform_markers(platform):
    """py_cc_toolchain's (sys_platform, platform_machine, libc) for a PBS target triple.

    The values use rules_python's vocabulary (`aarch64` on darwin, `x86_32`).
    py_cc_toolchain derives the extension soabi tag from these, so 32-bit x86
    must not fall through to x86_64: on Windows that would give `win_amd64`
    instead of `win32`. Linux always names its libc: an empty one would leave
    the tag to `--@rules_python//python/config_settings:py_linux_libc`.
    """
    if "windows" in platform:
        sys_platform = "win32"
    elif "apple-darwin" in platform:
        sys_platform = "darwin"
    else:
        sys_platform = "linux"
    arch = platform.split("-")[0]
    if arch in ("aarch64", "arm64"):
        machine = "aarch64"
    elif arch in ("i386", "i586", "i686"):
        machine = "x86_32"
    else:
        # x86_64, ppc64le, s390x, riscv64 already match rules_python's names.
        machine = arch
    if sys_platform != "linux":
        libc = ""
    elif "musl" in platform:
        libc = "musl"
    else:
        libc = "glibc"
    return sys_platform, machine, libc

def _relative_link(from_dir, to):
    """Relative path from directory `from_dir` to `to`, both "/"-separated."""
    from_parts = [p for p in from_dir.split("/") if p]
    to_parts = [p for p in to.split("/") if p]
    common = 0
    for a, b in zip(from_parts, to_parts):
        if a != b:
            break
        common += 1
    return "/".join([".."] * (len(from_parts) - common) + to_parts[common:])

def _find_symlinks(root):
    """Symlinks under `root` that resolve inside it, repo-relative path → target.

    Bazel resolves symlinks in source files before they reach an action's
    input tree, so remote execution sees `bin/python` as a copy of
    `bin/python3.11`. Recording the links here lets image layers keep them
    wherever the action runs. Targets are written relative to the link's
    directory. Links that dangle or leave the repo, and anything below a
    linked directory, are left out.
    """
    root_real = str(root.realpath)
    links = {}
    pending = [(root, "")]
    for _ in range(1000000):
        if not pending:
            break
        directory, rel_dir = pending.pop()
        for entry in directory.readdir():
            rel = rel_dir + entry.basename
            if not entry.exists:
                continue
            real = str(entry.realpath)
            if real != root_real + "/" + rel:
                if real.startswith(root_real + "/"):
                    links[rel] = _relative_link(rel_dir, real[len(root_real) + 1:])
                continue
            if entry.is_dir:
                pending.append((entry, rel + "/"))
    return links

def _feature_filegroups(stdlib, is_windows):
    """Generate per-feature filegroup targets and config_settings.

    Returns a tuple of (feature_targets_str, all_feature_exclude_patterns).
    The exclude patterns are used to carve out feature files from the core filegroup.
    """
    lines = []
    all_excludes = []
    layout_include = "include_windows" if is_windows else "include_posix"

    for feature_name, feature_info in INTERPRETER_FEATURES.items():
        patterns = [
            p.format(stdlib = stdlib)
            for p in feature_info["include"] + feature_info.get(layout_include, [])
        ]
        all_excludes.extend(patterns)

        lines.append("""\
config_setting(
    name = "_exclude_{feature}",
    flag_values = {{"{flag}": "{feature}"}},
)
""".format(feature = feature_name, flag = _EXCLUDE_FEATURE_FLAG))

        lines.append("""\
filegroup(
    name = "_feature_{feature}",
    srcs = glob({patterns}, exclude = ["**/__pycache__/*.pyc*"], allow_empty = True),
)
""".format(feature = feature_name, patterns = repr(patterns)))

    return "\n".join(lines), all_excludes

def _build_file_content(major, minor, micro, python_bin, is_macos, is_windows, abi_flags, releaselevel, serial, symlinks = {}, archive = "", sys_platform = "linux", platform_machine = "x86_64", libc = "", platform_attrs = True, stdlib_bytecode = False):
    """Generate the full BUILD.bazel content for an interpreter repo."""

    # Its own target, resolved through its own toolchain type only by
    # py_pex_binary(scie = ...), so that no other build fetches the archive repo.
    pbs_archive_target = ""
    if archive:
        pbs_archive_target = """
py_pbs_archive_toolchain(
    name = "pbs_archive",
    archive = "{archive}",
    runtime = ":runtime",
)
""".format(archive = archive)

    stdlib = _stdlib_dir(major, minor, abi_flags, is_windows)
    feature_targets, feature_excludes = _feature_filegroups(stdlib, is_windows)

    include_dirs = ["include"]
    if not is_windows:
        include_dirs.append("include/python{}.{}{}".format(major, minor, abi_flags))

    library_targets = ""
    header_interface_deps = []
    abi3_header_target = ""
    header_defines_attr = ""
    headers_abi3_attr = ""
    libs_attr = ""
    platform_attrs_content = ""
    if platform_attrs:
        platform_attrs_content = "    platform_machine = \"{}\",\n    sys_platform = \"{}\",\n".format(platform_machine, sys_platform)
        if libc:
            platform_attrs_content += "    libc = \"{}\",\n".format(libc)

    # Unlike POSIX, Windows extensions must link a Python import library:
    # https://docs.python.org/3/extending/windows.html#differences-between-unix-and-windows
    #
    # Free-threaded CPython 3.13 rejects the regular stable ABI:
    # https://github.com/python/cpython/blob/v3.13.5/Include/Python.h#L53-L56
    if is_windows:
        # Windows extensions link an import library. Regular stable-ABI
        # extensions use python3.lib.
        # https://docs.python.org/3.13/c-api/stable.html#stable-application-binary-interface
        library_targets = """\
cc_import(
    name = "interface",
    interface_library = "libs/python{major}{minor}{abi_flags}.lib",
    system_provided = True,
    visibility = ["//visibility:private"],
)
""".format(
            abi_flags = abi_flags,
            major = major,
            minor = minor,
        )
        libs_attr = "    libs = \":interface\",\n"
        header_interface_deps = [":interface"]

        # 3.14's shared pyconfig.h links python3XXt.lib only if extensions define this:
        # https://docs.python.org/3/howto/free-threading-extensions.html#identifying-the-free-threaded-build-in-c
        if "t" in abi_flags:
            header_defines_attr = "    defines = [\"Py_GIL_DISABLED\"],\n"
        if abi_flags == "":
            library_targets += """
cc_import(
    name = "abi3_interface",
    interface_library = "libs/python3.lib",
    system_provided = True,
    visibility = ["//visibility:private"],
)
"""
            abi3_header_target = """\
cc_library(
    name = "python_headers_abi3",
    hdrs = [":includes"],
    includes = {include_dirs},
    visibility = ["//visibility:private"],
    deps = [":abi3_interface"],
)
""".format(include_dirs = repr(include_dirs))
            headers_abi3_attr = "    headers_abi3 = \":python_headers_abi3\",\n"
    else:
        # rules_python exposes this target through current_py_cc_libs for
        # embedding consumers. Keep it separate from python_headers so Python
        # extension modules do not acquire a libpython dependency.
        # https://rules-python.readthedocs.io/en/latest/toolchains.html#consuming-python-c-headers-and-libraries
        if is_macos:
            libpython_srcs = ["lib/libpython{}.{}{}.dylib".format(major, minor, abi_flags)]
        else:
            libpython_srcs = [
                "lib/libpython{}.{}{}.so".format(major, minor, abi_flags),
                "lib/libpython{}.{}{}.so.1.0".format(major, minor, abi_flags),
            ]
        library_targets = """\
cc_library(
    name = "libpython",
    srcs = {libpython_srcs},
    visibility = ["//visibility:private"],
)
""".format(libpython_srcs = repr(libpython_srcs))
        libs_attr = "    libs = \":libpython\",\n"
        if abi_flags == "":
            headers_abi3_attr = "    headers_abi3 = \":python_headers\",\n"

    pycache_excludes = ["**/__pycache__/*.pyc*"]
    if stdlib_bytecode:
        pycache_excludes = ["**/__pycache__/*.pyc.*", "**/__pycache__/*.opt-*.pyc"] + [
            _pycache_glob(pattern)
            for pattern in feature_excludes
            if pattern.endswith(".py")
        ]

    venv_dlls_target = ""
    venv_dlls_attr = ""
    if is_windows:
        # The DLLs that `python -m venv --symlinks` links beside a venv's
        # interpreter on Windows.
        venv_dlls_target = """\
filegroup(
    name = "venv_dlls",
    srcs = glob(["python*.dll", "vcruntime*.dll"]),
    visibility = ["//visibility:private"],
)

"""
        venv_dlls_attr = "    venv_dlls = [\":venv_dlls\"],\n"
        core_include = repr(["**/*.py", "**/*.pyd", "**/*.dll", "**/*.exe", "include/**", stdlib + "/**", "libs/**"])
        core_exclude = repr([stdlib + "/**/test/**", stdlib + "/**/tests/**"] + pycache_excludes + feature_excludes)
    else:
        core_include = '["bin/**", "lib/**"]'
        core_exclude = repr(
            [
                "lib/**/*.a",
                stdlib + "/**/test/**",
                stdlib + "/**/tests/**",
            ] +
            pycache_excludes +
            feature_excludes,
        )

    # Only `runtime` carries the bytecode: the exec-tools toolchain compiles
    # it, so `exec_runtime` must not depend on it, or the exec configuration,
    # where //py:precompile is the same, would close a cycle.
    stdlib_pyc_exclude = repr([
        stdlib + "/**/test/**",
        stdlib + "/**/tests/**",
        stdlib + "/**/site-packages/**",
    ] + feature_excludes)

    version_info = """{{
        "major": "{major}",
        "minor": "{minor}",
        "micro": "{micro}",
        "releaselevel": "{releaselevel}",
        "serial": "{serial}",
    }}""".format(major = major, minor = minor, micro = micro, releaselevel = releaselevel, serial = serial)
    stdlib_pyc_load = ""
    stdlib_pyc_target = ""
    stdlib_pyc_files = ""
    if not stdlib_bytecode:
        stdlib_pyc_load = """\
load("@rules_py//py/private/interpreter:stdlib_pyc.bzl", "py_stdlib_pyc")
"""
        stdlib_pyc_target = """\
py_stdlib_pyc(
    name = "stdlib_pyc",
    srcs = glob(["{stdlib}/**/*.py"], exclude = {exclude}),
    interpreter_version_info = {version_info},
    tags = ["manual"],
    visibility = ["//visibility:private"],
)

""".format(stdlib = stdlib, exclude = stdlib_pyc_exclude, version_info = version_info)
        stdlib_pyc_files = """ + select({
        "@rules_py//py/private:precompile_pycache": [":stdlib_pyc"],
        "//conditions:default": [],
    })"""

    # Build the select() expressions for optional features
    feature_selects = ""
    for feature_name in INTERPRETER_FEATURES.keys():
        feature_selects += """\
    + select({{
        ":_exclude_{feature}": [],
        "//conditions:default": [":_feature_{feature}"],
    }})
""".format(feature = feature_name)

    return """\
load("@rules_cc//cc:cc_import.bzl", "cc_import")
load("@rules_cc//cc:cc_library.bzl", "cc_library")
load("@rules_py//py/private/interpreter:runtime.bzl", "py_pbs_archive_toolchain", "py_runtime_toolchain")
{stdlib_pyc_load}load("@rules_python//python/cc:py_cc_toolchain.bzl", "py_cc_toolchain")

package(default_visibility = ["//visibility:public"])

# Callers name the interpreter by file label (see resolve_host_interpreter_label).
exports_files(["{python_bin}"])

# --- Optional interpreter features ---

{feature_targets}

# --- Core + optional filegroups ---

filegroup(
    name = "_core",
    srcs = glob(
        include = {core_include},
        exclude = {core_exclude},
    ),
)

filegroup(
    name = "files",
    srcs = [":_core"]
{feature_selects}    ,
)

# --- Python C toolchain ---

{library_targets}filegroup(
    name = "includes",
    srcs = glob(["include/**/*.h"], allow_empty = False),
    visibility = ["//visibility:private"],
)

{abi3_header_target}cc_library(
    name = "python_headers",
    hdrs = [":includes"],
{header_defines_attr}    includes = {include_dirs},
    visibility = ["//visibility:private"],
    deps = {header_interface_deps},
)

{venv_dlls_target}{stdlib_pyc_target}py_runtime_toolchain(
    name = "runtime",
    abi_flags = "{abi_flags}",
    files = [":files"]{stdlib_pyc_files},
    interpreter = "{python_bin}",
    interpreter_version_info = {version_info},
    symlinks = {symlinks},
{venv_dlls_attr})

py_runtime_toolchain(
    name = "exec_runtime",
    abi_flags = "{abi_flags}",
    files = [":files"],
    interpreter = "{python_bin}",
    interpreter_version_info = {version_info},
    symlinks = {symlinks},
{venv_dlls_attr})

py_cc_toolchain(
    name = "py_cc_toolchain",
    headers = ":python_headers",
{headers_abi3_attr}{libs_attr}    python_version = "{major}.{minor}",
{platform_attrs})
{pbs_archive_target}""".format(
        abi_flags = abi_flags,
        abi3_header_target = abi3_header_target,
        header_defines_attr = header_defines_attr,
        pbs_archive_target = pbs_archive_target,
        header_interface_deps = repr(header_interface_deps),
        headers_abi3_attr = headers_abi3_attr,
        include_dirs = repr(include_dirs),
        library_targets = library_targets,
        libs_attr = libs_attr,
        platform_attrs = platform_attrs_content,
        python_bin = python_bin,
        major = major,
        minor = minor,
        micro = micro,
        releaselevel = releaselevel,
        serial = serial,
        feature_targets = feature_targets,
        feature_selects = feature_selects,
        core_include = core_include,
        core_exclude = core_exclude,
        venv_dlls_target = venv_dlls_target,
        venv_dlls_attr = venv_dlls_attr,
        stdlib_pyc_load = stdlib_pyc_load,
        stdlib_pyc_target = stdlib_pyc_target,
        stdlib_pyc_files = stdlib_pyc_files,
        version_info = version_info,
        symlinks = repr(dict(sorted(symlinks.items()))),
    )

python_interpreter = repository_rule(
    implementation = _python_interpreter_impl,
    attrs = {
        "abi_flags": attr.string(mandatory = True),
        "archive": attr.string(
            default = "",
            doc = "Label of the PBS archive this interpreter was extracted from, which a scie embeds.",
        ),
        "bytecode_compilers": attr.string_list_dict(
            doc = "Host triple to `[url, sha256]` of the same Python version. " +
                  "When set, the repository holds the bytecode of its standard library and leaves out the bundled pip.",
        ),
        "platform": attr.string(mandatory = True),
        "python_version": attr.string(default = ""),
        "sha256": attr.string(default = ""),
        "strip_prefix": attr.string(default = "python"),
        "url": attr.string(default = ""),
    },
)

def _python_interpreter_unavailable_impl(rctx):
    rctx.file("BUILD.bazel", content = "fail({})\n".format(repr(rctx.attr.message)))
    return rctx.repo_metadata(reproducible = True)

# Stub for version/platform/mode combos with no usable PBS asset. The extension
# must generate every repo name regardless of build_config so use_repo()
# imports stay valid. The repo fetches cleanly (eager fetchers like
# `bazel fetch --all` and `bazel vendor` must not break); referencing any
# target in it fails at load time with the message.
python_interpreter_unavailable = repository_rule(
    implementation = _python_interpreter_unavailable_impl,
    attrs = {
        "message": attr.string(mandatory = True),
    },
)

def _platform_setting_name(flag, value):
    """Generate a unique config_setting name for a flag/value pair."""

    # Extract the last path component of the flag label as a readable prefix,
    # e.g. "@rules_py//uv/private/constraints/platform/flags:platform_libc"
    # -> "platform_libc_glibc"
    name = flag.split(":")[-1] if ":" in flag else flag.split("/")[-1]
    return "{}_is_{}".format(name, value)

_EXEC_TOOLS_TOOLCHAIN_TYPE = "@rules_py//py/private/toolchain:exec_tools_toolchain_type"
_PBS_ARCHIVE_TOOLCHAIN_TYPE = "@rules_py//py/private/toolchain:pbs_archive_toolchain_type"

def _exec_toolchain(name, exec_compatible_with, toolchain, toolchain_type, target_settings = None):
    """A toolchain() selected by exec platform, optionally gated on target settings."""
    settings = "" if target_settings == None else "    target_settings = {},\n".format(target_settings)
    return """toolchain(
    name = "{name}",
    exec_compatible_with = {exec_compatible_with},
{settings}    toolchain = "{toolchain}",
    toolchain_type = "{toolchain_type}",
)
""".format(
        name = name,
        exec_compatible_with = exec_compatible_with,
        settings = settings,
        toolchain = toolchain,
        toolchain_type = toolchain_type,
    )

def _note_fallback(fallbacks, info, exec_compatible_with):
    """Keep the platform's highest provisioned version for the ungated fallback entry."""
    version_key = tuple([int(part) for part in info["python_version"].split(".")])
    prior = fallbacks.get(repr(exec_compatible_with))
    if prior == None or version_key > prior[0]:
        fallbacks[repr(exec_compatible_with)] = (version_key, info["name"], info["repo"], exec_compatible_with)

def _fallback_toolchains(fallbacks, suffix, target, toolchain_type):
    """Ungated entries; the `zz_` prefix sorts them after every gated one under lexicographic registration."""
    return [
        "\n" + _exec_toolchain(
            "zz_{}_{}_fallback".format(name, suffix),
            constraints,
            "@{}//:{}".format(repo, target),
            toolchain_type,
        )
        for _, name, repo, constraints in fallbacks.values()
    ]

def _version_setting_name(major_minor):
    """Generate config_setting name for a Python version."""
    return "python_version_is_" + major_minor.replace(".", "_")

def _freethreaded_setting_name(value):
    """Generate config_setting name for the freethreaded flag."""
    return "freethreaded_is_" + ("true" if value else "false")

def _python_toolchains_impl(rctx):
    """Creates toolchain() registrations pointing to interpreter repos."""
    content = [
        'load("@bazel_skylib//lib:selects.bzl", "selects")',
        'load("@rules_py//py/private/interpreter:current_py_toolchain.bzl", "current_py_toolchain")',
        'package(default_visibility = ["//visibility:public"])',
    ]

    # First pass: collect all unique flag/value pairs and version/freethreaded
    # combos so we generate each config_setting exactly once.
    seen_settings = {}  # name -> (flag, value)
    seen_versions = set()  # major_minor
    seen_freethreaded = set()
    toolchain_infos = []

    for entry in rctx.attr.toolchains:
        info = json.decode(entry)
        platform_settings = info.get("platform_target_settings", {})
        setting_names = []
        for flag, value in platform_settings.items():
            name = _platform_setting_name(flag, value)
            if name not in seen_settings:
                seen_settings[name] = (flag, value)
            setting_names.append(name)

        # Track version/freethreaded for hub-local config_settings
        python_version = info["python_version"]
        seen_versions.add(python_version)
        seen_freethreaded.add(info.get("freethreaded", False))

        toolchain_infos.append((info, setting_names))

    # Emit hub-local version config_settings so toolchain resolution doesn't
    # need to fetch individual interpreter repos.
    content.append("""
# Each python_version_is_* group matches on our own version flag, with
# rules_python's flag as a fallback: the fallback selects only when our own
# flag is unset, so setting our flag always wins and rpy's default can't
# shadow it.""")
    for major_minor in seen_versions:
        group_name = _version_setting_name(major_minor)
        content.append("""
config_setting(
    name = "_{group}_our_major_minor",
    flag_values = {{"{our_flag}": "{major_minor}"}},
)

config_setting(
    name = "_{group}_rpy_fallback",
    flag_values = {{
        "{our_flag}": "",
        "{rpy_flag}": "{major_minor}",
    }},
)

selects.config_setting_group(
    name = "{group}",
    match_any = [
        ":_{group}_our_major_minor",
        ":_{group}_rpy_fallback",
    ],
)
""".format(
            group = group_name,
            major_minor = major_minor,
            our_flag = _PYTHON_VERSION_FLAG,
            rpy_flag = _RPY_VERSION_FLAG,
        ))

    # Emit hub-local freethreaded config_settings
    for value in seen_freethreaded:
        name = _freethreaded_setting_name(value)
        content.append("""
config_setting(
    name = "{name}",
    flag_values = {{"{flag}": "{value}"}},
)
""".format(
            name = name,
            flag = _FREETHREADING_FLAG,
            value = "true" if value else "false",
        ))

    # Emit config_settings for platform target settings
    for name, (flag, value) in seen_settings.items():
        content.append("""
config_setting(
    name = "{name}",
    flag_values = {{"{flag}": "{value}"}},
)
""".format(name = name, flag = flag, value = value))

    # Bazel resolves each toolchain type independently. Give the runtime and C
    # registrations identical compatibility predicates so each PBS entry
    # offers a matching pair: https://github.com/aspect-build/rules_py/issues/1095
    #
    # Second pass: emit toolchain() registrations.
    content.append("""
# The Python interpreter toolchains have no exec_compatible_with: the
# interpreter runs on the TARGET platform (inside the virtualenv), not on the
# exec host. Setting exec_compatible_with = platform_constraints would prevent
# a toolchain from being selected during cross-compilation (e.g. building an
# arm64 image on an amd64 host), because the exec platform (amd64) would not
# satisfy the arm64 exec constraint. The target_compatible_with constraint is
# sufficient to pick the right interpreter for the target.
#
# The *_exec_tools toolchains are instead selected by exec platform (not
# target platform) so that build actions using the interpreter (e.g.
# compileall) get a runnable binary on the build host regardless of the target
# platform being built for. Version-gated so the exec interpreter follows the
# version flags.""")
    exec_tools_fallbacks = {}  # repr(exec_compatible_with) -> (version tuple, name, repo, constraints)
    for info, platform_setting_names in toolchain_infos:
        extra_config_settings = info.get("config_settings", [])
        extra_target_compatible = info.get("target_compatible_with", [])
        extra_exec_compatible = info.get("exec_compatible_with", [])

        version_setting = ":" + _version_setting_name(info["python_version"])
        freethreaded_setting = ":" + _freethreaded_setting_name(info.get("freethreaded", False))

        target_settings = [
            version_setting,
            freethreaded_setting,
        ] + [":" + name for name in platform_setting_names] + extra_config_settings

        target_compatible_with = info["compatible_with"] + extra_target_compatible
        exec_compatible_with = info["compatible_with"] + extra_exec_compatible

        content.append("""
toolchain(
    name = "{name}",
    target_compatible_with = {target_compatible_with},
    target_settings = {target_settings},
    toolchain = "@{repo}//:runtime",
    toolchain_type = "@bazel_tools//tools/python:toolchain_type",
)

toolchain(
    name = "{name}_py_cc",
    target_compatible_with = {target_compatible_with},
    target_settings = {target_settings},
    toolchain = "@{repo}//:py_cc_toolchain",
    toolchain_type = "@rules_python//python/cc:toolchain_type",
)

toolchain(
    name = "{name}_pbs_archive",
    target_compatible_with = {target_compatible_with},
    target_settings = {target_settings},
    toolchain = "@{repo}//:pbs_archive",
    toolchain_type = "{pbs_archive_toolchain_type}",
)
""".format(
            name = info["name"],
            pbs_archive_toolchain_type = _PBS_ARCHIVE_TOOLCHAIN_TYPE,
            repo = info["repo"],
            target_compatible_with = target_compatible_with,
            target_settings = target_settings,
        ))

        if info["register_exec_tools"]:
            # Also gated on the freethreaded flag so exec-tools consumers get
            # an interpreter ABI-matching the target runtime; consumers that
            # only need *a* runnable interpreter are caught by the ungated
            # zz_ fallback.
            content.append(_exec_toolchain(
                info["name"] + "_exec_tools",
                exec_compatible_with,
                "@{}//:exec_runtime".format(info["repo"]),
                _EXEC_TOOLS_TOOLCHAIN_TYPE,
                target_settings = [version_setting, freethreaded_setting],
            ))
            _note_fallback(exec_tools_fallbacks, info, exec_compatible_with)

    # Ungated exec-tools fallbacks: build actions only need *a* runnable host
    # interpreter, so configurations matching no version-gated entry (e.g. the
    # version flags at defaults not provisioned by this hub) fall back to the
    # platform's highest provisioned version.
    content.extend(_fallback_toolchains(exec_tools_fallbacks, "exec_tools", "exec_runtime", _EXEC_TOOLS_TOOLCHAIN_TYPE))

    content.append("""
exports_files(
    ["BUILD.bazel"],
    visibility = ["//visibility:public"],
)

current_py_toolchain(
    name = "current_py_toolchain",
)
""")

    rctx.file("BUILD.bazel", content = "\n".join(content))

    return rctx.repo_metadata(reproducible = True)

python_toolchains = repository_rule(
    implementation = _python_toolchains_impl,
    attrs = {
        "toolchains": attr.string_list(),
    },
)

# Exposed for unit tests only.
repository_testlib = struct(
    build_file_content = _build_file_content,
    feature_filegroups = _feature_filegroups,
    find_symlinks = _find_symlinks,
    has_py_cc_platform_attrs = _has_py_cc_platform_attrs,
    host_triple = _host_triple,
    platform_markers = _platform_markers,
    relative_link = _relative_link,
)
