"""Tests for repository.bzl BUILD generation."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/private/interpreter:exclude_feature.bzl", "INTERPRETER_FEATURES")
load("//py/private/interpreter:repository.bzl", "repository_testlib")

_PYCACHE_EXCLUDE = 'exclude = ["**/__pycache__/*.pyc*"]'

def _feature_filegroups_exclude_pycache_test_impl(ctx):
    env = unittest.begin(ctx)

    targets, excludes = repository_testlib.feature_filegroups("lib/python3.13", False)

    # One glob per feature, and every one of them ignores bytecode: the
    # distribution ships none, so a pyc under a feature directory was written
    # after fetch and must not become an input of the interpreter filegroups.
    globs = [line for line in targets.splitlines() if "srcs = glob(" in line]
    asserts.equals(env, len(INTERPRETER_FEATURES), len(globs))
    for line in globs:
        asserts.true(env, _PYCACHE_EXCLUDE in line, line)

    # The feature patterns, including POSIX-only ones, are carved out of _core.
    asserts.true(env, "lib/python3.13/pydoc_data/**" in excludes)
    asserts.true(env, "lib/libtcl*" in excludes)

    return unittest.end(env)

feature_filegroups_exclude_pycache_test = unittest.make(_feature_filegroups_exclude_pycache_test_impl)

def _build_file(abi_flags, is_macos = False, is_windows = False, stdlib_bytecode = False):
    return repository_testlib.build_file_content(
        major = "3",
        minor = "14",
        micro = "0",
        python_bin = "python.exe" if is_windows else "bin/python3",
        is_macos = is_macos,
        is_windows = is_windows,
        abi_flags = abi_flags,
        releaselevel = "final",
        serial = "0",
        stdlib_bytecode = stdlib_bytecode,
    )

def _target(content, name):
    """The text of the target `name` in generated BUILD `content`, or "" if absent."""
    start = content.find('name = "{}"'.format(name))
    if start < 0:
        return ""
    return content[start:content.index("\n)\n", start)]

def _freethreaded_stdlib_excludes_test_impl(ctx):
    env = unittest.begin(ctx)

    # A free-threaded build's standard library is lib/python3.14t, so the
    # test-suite and feature patterns must name that directory, or CPython's
    # own tests and every optional feature stay in _core.
    content = _build_file("t")
    for pattern in [
        "lib/python3.14t/**/test/**",
        "lib/python3.14t/**/tests/**",
        "lib/python3.14t/pydoc_data/**",
        "lib/python3.14t/tkinter/**",
    ]:
        asserts.true(env, repr(pattern) in content, pattern)
    asserts.false(env, "lib/python3.14/" in content)

    # Only the free-threading flag names the stdlib directory: a debug
    # build's is lib/python3.14 and a free-threaded debug build's is
    # lib/python3.14t.
    for abi_flags, stdlib in [("", "lib/python3.14"), ("d", "lib/python3.14"), ("td", "lib/python3.14t")]:
        content = _build_file(abi_flags)
        asserts.true(env, repr(stdlib + "/**/test/**") in content, abi_flags)
        asserts.true(env, repr(stdlib + "/pydoc_data/**") in content, abi_flags)
        asserts.false(env, "lib/python3.14d" in content, abi_flags)
        asserts.false(env, "lib/python3.14td" in content, abi_flags)
        other = "lib/python3.14/" if stdlib.endswith("t") else "lib/python3.14t/"
        asserts.false(env, other in content, abi_flags)

    return unittest.end(env)

freethreaded_stdlib_excludes_test = unittest.make(_freethreaded_stdlib_excludes_test_impl)

def _windows_features_test_impl(ctx):
    env = unittest.begin(ctx)

    for abi_flags in ["", "t"]:
        content = _build_file(abi_flags, is_windows = True)

        # Every feature is selectable on Windows.
        for feature in INTERPRETER_FEATURES:
            asserts.true(env, _target(content, "_exclude_" + feature) != "", feature)
            asserts.true(env, '":_exclude_{}": [],'.format(feature) in content, feature)

        # A Windows install's standard library is Lib, free-threaded or not,
        # and the feature patterns, including tkinter's Windows-only Tcl/Tk
        # DLLs and tcl/ files, are carved out of _core.
        core_exclude = _target(content, "_core").split("exclude = ")[1]
        for pattern in [
            "Lib/**/test/**",
            "Lib/idlelib/**",
            "Lib/tkinter/**",
            "DLLs/tcl*.dll",
            "DLLs/zlib1.dll",
            "DLLs/libtommath.dll",
            "tcl/tcl*/**",
            "tcl/**/*.dll",
            "include/**",
        ]:
            asserts.true(env, repr(pattern) in core_exclude, pattern)
        tkinter_target = _target(content, "_feature_tkinter")
        for pattern in ["DLLs/tcl*.dll", "DLLs/zlib1.dll", "DLLs/libtommath.dll"]:
            asserts.true(env, repr(pattern) in tkinter_target, pattern)

    return unittest.end(env)

windows_features_test = unittest.make(_windows_features_test_impl)

def _python_headers_gil_disabled_test_impl(ctx):
    env = unittest.begin(ctx)

    # Windows has one pyconfig.h for both builds, so only the free-threaded
    # Windows headers define Py_GIL_DISABLED themselves; the free-threaded
    # pyconfig.h defines it on Linux and macOS.
    for abi_flags, is_macos, is_windows, defined in [
        ("t", False, True, True),
        ("td", False, True, True),
        ("", False, True, False),
        ("d", False, True, False),
        ("t", False, False, False),
        ("t", True, False, False),
    ]:
        case = "abi_flags={} is_macos={} is_windows={}".format(abi_flags, is_macos, is_windows)
        content = _build_file(abi_flags, is_macos = is_macos, is_windows = is_windows)
        asserts.equals(env, 1 if defined else 0, content.count('defines = ["Py_GIL_DISABLED"],'), case)
        asserts.false(env, "defines = []" in content, case)

    return unittest.end(env)

python_headers_gil_disabled_test = unittest.make(_python_headers_gil_disabled_test_impl)

def _fake_path(path, real = None, children = None, exists = True):
    """A repository_ctx path: `real` set means a symlink resolving there."""
    return struct(
        basename = path.rsplit("/", 1)[-1],
        exists = exists,
        is_dir = children != None,
        realpath = real or path,
        readdir = lambda: children or [],
    )

def _find_symlinks_test_impl(ctx):
    env = unittest.begin(ctx)

    # /r is reached through /var -> /private/var, as on macOS: links are
    # judged against the canonical root, not the path the walk started from.
    root_real = "/private/var/r"
    root = _fake_path("/var/r", real = root_real, children = [
        _fake_path("/var/r/bin", real = root_real + "/bin", children = [
            _fake_path("/var/r/bin/python3.11", real = root_real + "/bin/python3.11"),
            _fake_path("/var/r/bin/python", real = root_real + "/bin/python3.11"),
            _fake_path("/var/r/bin/python3-config", real = root_real + "/lib/config/python-config"),
            _fake_path("/var/r/bin/gone", exists = False),
            _fake_path("/var/r/bin/host", real = "/usr/bin/env"),
        ]),
        _fake_path("/var/r/lib", real = root_real + "/lib", children = [
            _fake_path("/var/r/lib/config", real = root_real + "/lib/config", children = [
                _fake_path("/var/r/lib/config/python-config", real = root_real + "/lib/config/python-config"),
            ]),
            # A linked directory is recorded as one link and not walked.
            _fake_path("/var/r/lib/current", real = root_real + "/lib/config", children = [
                _fake_path("/var/r/lib/current/python-config", real = root_real + "/lib/config/python-config"),
            ]),
        ]),
    ])

    asserts.equals(
        env,
        {
            "bin/python": "python3.11",
            "bin/python3-config": "../lib/config/python-config",
            "lib/current": "config",
        },
        repository_testlib.find_symlinks(root),
    )

    return unittest.end(env)

find_symlinks_test = unittest.make(_find_symlinks_test_impl)

def _relative_link_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(env, "python3.11", repository_testlib.relative_link("bin/", "bin/python3.11"))
    asserts.equals(env, "../lib/libpython3.11.so", repository_testlib.relative_link("bin/", "lib/libpython3.11.so"))
    asserts.equals(env, "lib/x", repository_testlib.relative_link("", "lib/x"))
    asserts.equals(env, "../../a", repository_testlib.relative_link("x/y/", "a"))
    return unittest.end(env)

relative_link_test = unittest.make(_relative_link_test_impl)

def _build_file_records_symlinks_test_impl(ctx):
    env = unittest.begin(ctx)
    content = repository_testlib.build_file_content(
        major = "3",
        minor = "14",
        micro = "0",
        python_bin = "bin/python3",
        is_macos = False,
        is_windows = False,
        abi_flags = "",
        releaselevel = "final",
        serial = "0",
        symlinks = {"lib/libpython3.14.so": "libpython3.14.so.1.0", "bin/python3": "python3.14"},
    )

    # Sorted, so the generated BUILD does not depend on readdir order.
    asserts.true(
        env,
        'symlinks = {"bin/python3": "python3.14", "lib/libpython3.14.so": "libpython3.14.so.1.0"},' in content,
        content,
    )
    return unittest.end(env)

build_file_records_symlinks_test = unittest.make(_build_file_records_symlinks_test_impl)

def _py_cc_toolchain_platform_test_impl(ctx):
    env = unittest.begin(ctx)
    for sys_platform, machine, libc in [
        ("linux", "aarch64", "glibc"),
        ("darwin", "aarch64", ""),
        ("win32", "x86_64", ""),
        ("linux", "x86_64", "musl"),
    ]:
        content = repository_testlib.build_file_content(
            major = "3",
            minor = "14",
            micro = "0",
            python_bin = "bin/python3",
            is_macos = sys_platform == "darwin",
            is_windows = sys_platform == "win32",
            abi_flags = "",
            releaselevel = "final",
            serial = "0",
            sys_platform = sys_platform,
            platform_machine = machine,
            libc = libc,
        )
        asserts.true(env, 'sys_platform = "{}",'.format(sys_platform) in content, content)
        asserts.true(env, 'platform_machine = "{}",'.format(machine) in content, content)
        asserts.equals(env, bool(libc), 'libc = "{}",'.format(libc) in content, content)
        asserts.equals(env, bool(libc), "libc =" in content, content)

    # rules_python < 2.3.0 has no such attributes, so they must be omittable.
    content = repository_testlib.build_file_content(
        major = "3",
        minor = "14",
        micro = "0",
        python_bin = "bin/python3",
        is_macos = False,
        is_windows = False,
        abi_flags = "",
        releaselevel = "final",
        serial = "0",
        platform_attrs = False,
    )
    asserts.false(env, "sys_platform" in content, content)
    asserts.false(env, "platform_machine" in content, content)
    return unittest.end(env)

py_cc_toolchain_platform_test = unittest.make(_py_cc_toolchain_platform_test_impl)

def _platform_markers_test_impl(ctx):
    env = unittest.begin(ctx)
    for triple, expected in [
        ("aarch64-apple-darwin", ("darwin", "aarch64", "")),
        ("x86_64-apple-darwin", ("darwin", "x86_64", "")),
        ("aarch64-unknown-linux-gnu", ("linux", "aarch64", "glibc")),
        ("aarch64-unknown-linux-musl", ("linux", "aarch64", "musl")),
        ("x86_64-unknown-linux-gnu", ("linux", "x86_64", "glibc")),
        ("x86_64-unknown-linux-musl", ("linux", "x86_64", "musl")),
        ("x86_64-pc-windows-msvc", ("win32", "x86_64", "")),
        ("aarch64-pc-windows-msvc", ("win32", "aarch64", "")),
        # 32-bit Windows must yield the `win32` soabi tag, not `win_amd64`.
        ("i686-pc-windows-msvc", ("win32", "x86_32", "")),
        ("ppc64le-unknown-linux-gnu", ("linux", "ppc64le", "glibc")),
    ]:
        asserts.equals(env, expected, repository_testlib.platform_markers(triple), triple)
    return unittest.end(env)

platform_markers_test = unittest.make(_platform_markers_test_impl)

def _has_py_cc_platform_attrs_test_impl(ctx):
    env = unittest.begin(ctx)
    for version, expected in [
        ("", True),
        ("1.9.0", False),
        ("2.0.0", False),
        ("2.2.0", False),
        ("2.2.9", False),
        ("2", False),
        ("2.3", True),
        ("2.3.0", True),
        ("2.3.0-rc1", True),
        ("2.3.0+build.5", True),
        ("2.2.0rc1", False),
        ("2.5.1", True),
        ("3.0.0", True),
        ("10.0.0", True),
        ("dev", False),
        ("v2.3.0", False),
    ]:
        asserts.equals(env, expected, repository_testlib.has_py_cc_platform_attrs(version), version)
    return unittest.end(env)

has_py_cc_platform_attrs_test = unittest.make(_has_py_cc_platform_attrs_test_impl)

def _stdlib_pyc_test_impl(ctx):
    env = unittest.begin(ctx)

    for abi_flags, is_windows, stdlib in [("", False, "lib/python3.14"), ("t", False, "lib/python3.14t"), ("", True, "Lib")]:
        case = "abi_flags={} is_windows={}".format(abi_flags, is_windows)
        content = _build_file(abi_flags, is_windows = is_windows)

        # The repository lists sources only: the bytecode is a build output,
        # so the files are the same whichever host fetched the archive.
        asserts.true(env, 'srcs = glob(["{}/**/*.py"]'.format(stdlib) in _target(content, "stdlib_pyc"), case)
        asserts.true(env, '"@rules_py//py/private:precompile_pycache": [":stdlib_pyc"]' in _target(content, "runtime"), case)

        # The exec runtime compiles that bytecode, so it must not carry it.
        exec_runtime = _target(content, "exec_runtime")
        asserts.true(env, 'files = [":files"],' in exec_runtime, case)
        asserts.false(env, "stdlib_pyc" in exec_runtime, case)

    return unittest.end(env)

stdlib_pyc_test = unittest.make(_stdlib_pyc_test_impl)

def _stdlib_bytecode_in_repository_test_impl(ctx):
    env = unittest.begin(ctx)

    for abi_flags, is_windows, stdlib in [("", False, "lib/python3.14"), ("t", False, "lib/python3.14t"), ("", True, "Lib")]:
        case = "abi_flags={} is_windows={}".format(abi_flags, is_windows)
        content = _build_file(abi_flags, is_windows = is_windows, stdlib_bytecode = True)

        # The bytecode the repository rule compiled is an input. What Python
        # writes later is not: temporary and optimized files, and bytecode of
        # the modules left uncompiled.
        core_exclude = _target(content, "_core").split("exclude = ")[1]
        asserts.false(env, repr("**/__pycache__/*.pyc*") in core_exclude, case)
        for pattern in [
            "**/__pycache__/*.pyc.*",
            "**/__pycache__/*.opt-*.pyc",
            stdlib + "/__pycache__/turtle.*.pyc",
        ]:
            asserts.true(env, repr(pattern) in core_exclude, case + " " + pattern)

        # A second copy from the build action would collide with it.
        asserts.false(env, "stdlib_pyc" in content, case)

    return unittest.end(env)

stdlib_bytecode_in_repository_test = unittest.make(_stdlib_bytecode_in_repository_test_impl)

def _host_triple_test_impl(ctx):
    env = unittest.begin(ctx)

    for os_name, arch, triple in [
        ("linux", "amd64", "x86_64-unknown-linux-gnu"),
        ("linux", "aarch64", "aarch64-unknown-linux-gnu"),
        ("mac os x", "aarch64", "aarch64-apple-darwin"),
        ("mac os x", "x86_64", "x86_64-apple-darwin"),
        ("windows server 2022", "amd64", "x86_64-pc-windows-msvc"),
        ("Windows 11", "arm64", "aarch64-pc-windows-msvc"),
    ]:
        asserts.equals(env, triple, repository_testlib.host_triple(os_name, arch))

    return unittest.end(env)

host_triple_test = unittest.make(_host_triple_test_impl)

def repository_test_suite():
    unittest.suite(
        "repository_tests",
        feature_filegroups_exclude_pycache_test,
        stdlib_pyc_test,
        stdlib_bytecode_in_repository_test,
        host_triple_test,
        freethreaded_stdlib_excludes_test,
        windows_features_test,
        python_headers_gil_disabled_test,
        find_symlinks_test,
        relative_link_test,
        build_file_records_symlinks_test,
        py_cc_toolchain_platform_test,
        platform_markers_test,
        has_py_cc_platform_attrs_test,
    )
