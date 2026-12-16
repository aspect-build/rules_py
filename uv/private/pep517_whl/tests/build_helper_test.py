"""Unit tests for build_helper's pure helpers.

These exist because build_helper.py is import-safe: the CLI body lives
under main(), so the module's functions can be exercised directly. The
import at the top of this file is itself the regression test for that
guard — before it, importing the module ran the build.
"""

import base64
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from os import chmod, makedirs, path
from unittest import mock

from uv.private.pep517_whl.tools import build_helper


def _make_executable(directory: str, name: str, content: str = "#!/bin/sh\n") -> str:
    exe = path.join(directory, name)
    with open(exe, "w") as f:
        f.write(content)
    os.chmod(exe, 0o755)
    return exe


class ImportSafetyTest(unittest.TestCase):
    def test_main_is_exposed_not_executed(self) -> None:
        self.assertTrue(callable(build_helper.main))


class AbsolutizePathTest(unittest.TestCase):
    def test_empty_stays_empty(self) -> None:
        self.assertEqual(build_helper._absolutize_path(""), "")

    def test_absolute_untouched(self) -> None:
        self.assertEqual(build_helper._absolutize_path("/usr/bin/cc"), "/usr/bin/cc")

    def test_bazel_placeholder_untouched(self) -> None:
        self.assertEqual(
            build_helper._absolutize_path("__BAZEL_XCODE_SDKROOT__"),
            "__BAZEL_XCODE_SDKROOT__",
        )

    def test_relative_resolves_against_cwd(self) -> None:
        self.assertEqual(
            build_helper._absolutize_path("bin/cc"),
            path.join(os.getcwd(), "bin/cc"),
        )


class ResolveCompilerPathTest(unittest.TestCase):
    def test_missing_key_returns_default(self) -> None:
        self.assertEqual(build_helper._resolve_compiler_path({}, "CC", "cc"), "cc")

    def test_empty_value_returns_default(self) -> None:
        self.assertEqual(build_helper._resolve_compiler_path({"CC": ""}, "CC", "cc"), "cc")

    def test_pathful_value_is_absolutized(self) -> None:
        env = {"CC": "external/toolchain/bin/gcc"}
        self.assertEqual(
            build_helper._resolve_compiler_path(env, "CC", "cc"),
            path.join(os.getcwd(), "external/toolchain/bin/gcc"),
        )

    def test_flags_after_the_driver_are_ignored(self) -> None:
        env = {"CC": "/opt/bin/gcc -pthread"}
        self.assertEqual(build_helper._resolve_compiler_path(env, "CC", "cc"), "/opt/bin/gcc")

    def test_bare_name_resolves_on_env_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            exe = _make_executable(tmp, "mycc")
            env = {"CC": "mycc", "PATH": tmp}
            self.assertEqual(build_helper._resolve_compiler_path(env, "CC", "cc"), exe)

    def test_bare_name_not_on_path_passes_through(self) -> None:
        env = {"CC": "no-such-compiler", "PATH": "/nonexistent"}
        self.assertEqual(
            build_helper._resolve_compiler_path(env, "CC", "cc"),
            "no-such-compiler",
        )


class LocalCxxCompanionTest(unittest.TestCase):
    def test_no_current_returns_compiler(self) -> None:
        self.assertEqual(build_helper._local_cxx_companion(None, "/opt/gcc"), "/opt/gcc")

    def test_relative_current_returns_compiler(self) -> None:
        self.assertEqual(build_helper._local_cxx_companion("gcc", "/opt/gcc"), "/opt/gcc")

    def test_gcc_finds_sibling_gxx(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gcc = _make_executable(tmp, "gcc")
            gxx = _make_executable(tmp, "g++")
            self.assertEqual(build_helper._local_cxx_companion(gcc, gcc), gxx)

    def test_versioned_clang_finds_versioned_companion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            clang = _make_executable(tmp, "clang-15")
            clangxx = _make_executable(tmp, "clang++-15")
            self.assertEqual(build_helper._local_cxx_companion(clang, clang), clangxx)

    def test_prefixed_cc_finds_prefixed_cxx(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cc = _make_executable(tmp, "aarch64-linux-gnu-gcc")
            cxx = _make_executable(tmp, "aarch64-linux-gnu-g++")
            self.assertEqual(build_helper._local_cxx_companion(cc, cc), cxx)

    def test_missing_companion_returns_compiler(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            gcc = _make_executable(tmp, "gcc")
            self.assertEqual(build_helper._local_cxx_companion(gcc, gcc), gcc)

    def test_non_compiler_stem_returns_compiler(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tool = _make_executable(tmp, "rustc")
            _make_executable(tmp, "rustc++")
            self.assertEqual(build_helper._local_cxx_companion(tool, tool), tool)


class ArLibtoolWrapperTest(unittest.TestCase):
    """The llvm toolchain's static-library tool on a darwin exec host is
    llvm-libtool-darwin, which only speaks libtool-style argv; the wrapper
    must translate ar-style calls."""

    def _wrapper(self, tmp: str) -> str:
        # A fake libtool that echoes its argv and honors -o by creating the
        # output file, so append translations can be observed end to end.
        echo = path.join(tmp, "echo_libtool")
        with open(echo, "w") as f:
            f.write(
                '#!/bin/sh\n'
                'out=""\n'
                'prev=""\n'
                'for a in "$@"; do\n'
                '  if [ "$prev" = "-o" ]; then out="$a"; fi\n'
                '  prev="$a"\n'
                'done\n'
                'printf \'%s\\n\' "$@"\n'
                '[ -n "$out" ] && : > "$out"\n'
                'exit 0\n'
            )
        os.chmod(echo, 0o755)
        return build_helper._make_ar_libtool_wrapper(tmp, echo)

    def test_ar_style_translated(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            # distutils "rcs", meson "csr", CMake "qc" all collapse to the
            # same full-archive rewrite.
            for ops in ("rcs", "csr", "qc"):
                # Distinct archive per iteration: an existing archive (the
                # fake libtool creates it via -o) triggers the append path.
                archive = path.join(tmp, "out_{}.a".format(ops))
                argv = _run_wrapper(wrapper, [ops, archive, "a.o", "b.o"])
                self.assertEqual(["-static", "-o", archive, "a.o", "b.o"], argv)

    def test_leading_dash_ops_translated(self) -> None:
        # ar's grammar makes the dash optional ([-]{dmpqrstx}); "-rcs" must
        # not be mistaken for a libtool flag.
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            argv = _run_wrapper(wrapper, ["-rcs", path.join(tmp, "out.a"), "a.o"])
            self.assertEqual(["-static", "-o", path.join(tmp, "out.a"), "a.o"], argv)

    def test_probes_pass_through(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            self.assertEqual(["--version"], _run_wrapper(wrapper, ["--version"]))
            self.assertEqual(["-V"], _run_wrapper(wrapper, ["-V"]))

    def test_append_preserves_existing_members(self) -> None:
        # CMake's ARCHIVE_APPEND is `ar q out.a batch2.o`: only the new
        # batch. libtool can only rewrite whole archives, so the existing
        # archive must be fed back as an input or its members are lost.
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            archive = path.join(tmp, "out.a")
            with open(archive, "w") as f:
                f.write("batch1")
            argv = _run_wrapper(wrapper, ["q", archive, "b.o"])
            self.assertIn(archive, argv[3:], argv)
            self.assertEqual(["-static", "-o", archive + ".libtool.tmp", archive, "b.o"], argv)
            # The temp output replaced the archive in place.
            self.assertTrue(path.exists(archive))
            self.assertFalse(path.exists(archive + ".libtool.tmp"))

    def test_index_only_rewrites_from_itself(self) -> None:
        # "ar s out.a" (ranlib-mode, no members): rewriting the archive from
        # itself refreshes the index without dropping members.
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            archive = path.join(tmp, "out.a")
            with open(archive, "w") as f:
                f.write("members")
            argv = _run_wrapper(wrapper, ["s", archive])
            self.assertEqual(["-static", "-o", archive + ".libtool.tmp", archive], argv)


class AbsolutizeToolPathsTest(unittest.TestCase):
    def test_rust_keys_absolutized(self) -> None:
        env = {"CARGO": "bazel-out/bin/rust/bin/cargo", "RUSTC": "bazel-out/bin/rust/bin/rustc", "RULES_PY_RUST_HOST_SYSROOT": "bazel-out/bin/rust"}
        build_helper._absolutize_tool_paths(env)
        for key in ("CARGO", "RUSTC", "RULES_PY_RUST_HOST_SYSROOT"):
            self.assertTrue(path.isabs(env[key]), key)

    def test_ant_keys_absolutized(self) -> None:
        env = {"ANT_HOME": "bazel-out/bin/ant", "RULES_PY_ANT_BIN_DIR": "bazel-out/bin/ant/bin"}
        build_helper._absolutize_tool_paths(env)
        for key in ("ANT_HOME", "RULES_PY_ANT_BIN_DIR"):
            self.assertTrue(path.isabs(env[key]), key)


class OverrideToolTest(unittest.TestCase):
    def test_absent_key_is_untouched(self) -> None:
        env = {}
        build_helper._override_tool(env, "CC", "/wrap/cc")
        self.assertNotIn("CC", env)

    def test_driver_swapped_flags_preserved(self) -> None:
        env = {"LDSHARED": "gcc -shared -pthread"}
        build_helper._override_tool(env, "LDSHARED", "/wrap/cc")
        self.assertEqual(env["LDSHARED"], "/wrap/cc -shared -pthread")


class NeedsCargoCrossEnvTest(unittest.TestCase):
    def test_cargo_wired_by_the_rule_is_the_signal(self) -> None:
        self.assertTrue(build_helper._needs_cargo_cross_env({"CARGO": "/tc/bin/cargo", "RUSTC": "/tc/bin/rustc"}))

    def test_no_rust_toolchain_no_cargo_env(self) -> None:
        self.assertFalse(build_helper._needs_cargo_cross_env({}))
        self.assertFalse(build_helper._needs_cargo_cross_env({"CARGO": ""}), "an empty CARGO is not a toolchain")


class MakeCompilerWrapperTest(unittest.TestCase):
    def test_wrapper_is_executable_and_bakes_the_driver(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = build_helper._make_compiler_wrapper(tmp, "cc", "/opt/real-cc")
            self.assertTrue(os.access(wrapper, os.X_OK))
            with open(wrapper) as f:
                content = f.read()
            self.assertIn("/opt/real-cc", content)
            self.assertIn(build_helper._DEBUG_FLAG, content)


class LegacyMetadataConflictTest(unittest.TestCase):
    def _worktree(
        self,
        tmp: str,
        pyproject: str | None = None,
        setup_py: str | None = None,
        setup_cfg: str | None = None,
    ) -> str:
        if pyproject is not None:
            with open(path.join(tmp, "pyproject.toml"), "w") as f:
                f.write(pyproject)
        if setup_py is not None:
            with open(path.join(tmp, "setup.py"), "w") as f:
                f.write(setup_py)
        if setup_cfg is not None:
            with open(path.join(tmp, "setup.cfg"), "w") as f:
                f.write(setup_cfg)
        return tmp

    _SETUPTOOLS_PYPROJECT = (
        '[build-system]\nbuild-backend = "setuptools.build_meta"\n'
        '[project]\nname = "pkg"\nversion = "1.0"\n'
    )

    def test_no_pyproject_is_no_conflict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(tmp, setup_py="install_requires=['x']")
            self.assertFalse(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))

    def test_setup_py_install_requires_undeclared_in_pyproject_conflicts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(
                tmp,
                pyproject=self._SETUPTOOLS_PYPROJECT,
                setup_py="setup(install_requires=['x'])",
            )
            self.assertTrue(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))

    def test_static_dependencies_win_over_setup_py(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(
                tmp,
                pyproject=self._SETUPTOOLS_PYPROJECT + 'dependencies = ["y"]\n',
                setup_py="setup(install_requires=['x'])",
            )
            self.assertFalse(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))

    def test_dynamic_dependencies_declaration_is_no_conflict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(
                tmp,
                pyproject=self._SETUPTOOLS_PYPROJECT + 'dynamic = ["dependencies"]\n',
                setup_py="setup(install_requires=['x'])",
            )
            self.assertFalse(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))

    def test_non_setuptools_backend_is_no_conflict(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(
                tmp,
                pyproject=(
                    '[build-system]\nbuild-backend = "mesonpy"\n'
                    '[project]\nname = "pkg"\nversion = "1.0"\n'
                ),
                setup_py="setup(install_requires=['x'])",
            )
            self.assertFalse(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))

    def test_extras_require_in_setup_cfg_conflicts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self._worktree(
                tmp,
                pyproject=self._SETUPTOOLS_PYPROJECT + 'dependencies = ["y"]\n',
                setup_py="setup()",
                setup_cfg="[options.extras_require]\ndev = pytest",
            )
            self.assertTrue(build_helper._legacy_metadata_conflicts_with_pyproject(tmp))


class WheelPlatformIdentityTest(unittest.TestCase):
    def test_table(self) -> None:
        for target_os, target_cpu, expected in (
            ("linux", "x86_64", ("linux", "x86_64")),
            ("linux", "aarch64", ("linux", "aarch64")),
            ("linux", "x86", ("linux", "i686")),
            ("linux", "arm", ("linux", "armv7l")),
            ("darwin", "aarch64", ("macosx", "arm64")),
            ("darwin", "x86_64", ("macosx", "x86_64")),
            ("windows", "x86_64", ("win", "amd64")),
            ("windows", "aarch64", ("win", "arm64")),
        ):
            with self.subTest(target_os=target_os, target_cpu=target_cpu):
                self.assertEqual(
                    build_helper._wheel_platform_identity(target_os, target_cpu), expected
                )


class WheelPlatformErrorTest(unittest.TestCase):
    def test_no_target_requested_is_exempt(self) -> None:
        self.assertIsNone(
            build_helper._wheel_platform_error(
                "pkg-1.0-cp313-cp313-macosx_11_0_arm64.whl", "", "", host_os="linux"
            )
        )

    def test_none_any_wheels_are_exempt(self) -> None:
        self.assertIsNone(
            build_helper._wheel_platform_error(
                "pkg-1.0-py3-none-any.whl", "linux", "aarch64", host_os="linux"
            )
        )

    def test_matching_tags_pass(self) -> None:
        for filename, target_os, target_cpu, host_os in (
            ("pkg-1.0-cp313-cp313-manylinux_2_17_x86_64.whl", "linux", "x86_64", "linux"),
            ("pkg-1.0-cp313-cp313-musllinux_1_2_x86_64.whl", "linux", "x86_64", "linux"),
            ("pkg-1.0-cp313-cp313-linux_aarch64.whl", "linux", "aarch64", "darwin"),
            ("pkg-1.0-cp313-cp313-linux_armv7l.whl", "linux", "arm", "linux"),
            ("pkg-1.0-cp313-cp313-macosx_11_0_arm64.whl", "darwin", "aarch64", "darwin"),
            ("pkg-1.0-cp313-cp313-macosx_10_9_x86_64.whl", "darwin", "x86_64", "linux"),
            ("PKG-1.0-cp313-cp313-MACOSX_11_0_ARM64.whl", "darwin", "aarch64", "darwin"),
            ("pkg-1.0-cp313-cp313-win_amd64.whl", "windows", "x86_64", "linux"),
            ("pkg-1.0-cp313-cp313-win_arm64.whl", "windows", "aarch64", "linux"),
            ("pkg-1.0-cp313-cp313-macosx_11_0_universal2.whl", "darwin", "aarch64", "darwin"),
            ("pkg-1.0-cp313-cp313-macosx_10_9_universal2.whl", "darwin", "x86_64", "darwin"),
        ):
            with self.subTest(filename=filename):
                self.assertIsNone(
                    build_helper._wheel_platform_error(
                        filename, target_os, target_cpu, host_os=host_os
                    )
                )

    def test_host_os_leak_is_reported_as_leak(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-macosx_11_0_arm64.whl", "linux", "aarch64", host_os="darwin"
        )
        assert error is not None
        self.assertIn("exec host OS 'macosx'", error)

    def test_linux_tag_for_darwin_target_on_linux_host_is_a_leak(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-manylinux_2_17_aarch64.whl", "darwin", "aarch64", host_os="linux"
        )
        assert error is not None
        self.assertIn("exec host OS 'linux'", error)

    def test_wrong_os_without_leak_reports_missing_target_os(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-macosx_10_9_x86_64.whl", "windows", "x86_64", host_os="linux"
        )
        assert error is not None
        self.assertIn("does not contain target OS 'win'", error)

    def test_wrong_cpu_reports_missing_target_cpu(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-manylinux_2_17_x86_64.whl", "linux", "aarch64", host_os="linux"
        )
        assert error is not None
        self.assertIn("does not contain target CPU 'aarch64'", error)

    def test_darwin_tag_spelled_aarch64_fails_cpu_check(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-macosx_11_0_aarch64.whl", "darwin", "aarch64", host_os="darwin"
        )
        assert error is not None
        self.assertIn("target CPU 'arm64'", error)

    def test_universal2_does_not_bypass_non_darwin_targets(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-macosx_11_0_universal2.whl", "linux", "aarch64", host_os="linux"
        )
        assert error is not None
        self.assertIn("does not contain target OS 'linux'", error)

    def test_bare_linux_arm_tag_fails_armv7l_check(self) -> None:
        error = build_helper._wheel_platform_error(
            "pkg-1.0-cp313-cp313-linux_arm.whl", "linux", "arm", host_os="linux"
        )
        assert error is not None
        self.assertIn("target CPU 'armv7l'", error)


class TargetFlagsTest(unittest.TestCase):
    def test_parser_accepts_and_defaults_target_flags(self) -> None:
        opts, _ = build_helper.PARSER.parse_known_args(["src.tar.gz", "out.whl"])
        self.assertEqual(opts.target_os, "")
        self.assertEqual(opts.target_cpu, "")
        opts, _ = build_helper.PARSER.parse_known_args(
            ["src.tar.gz", "out.whl", "--target-os", "linux", "--target-cpu", "aarch64"]
        )
        self.assertEqual(opts.target_os, "linux")
        self.assertEqual(opts.target_cpu, "aarch64")



def _run_wrapper(wrapper: str, args: list[str], env: dict[str, str] | None = None) -> list[str]:
    import subprocess

    result = subprocess.run(
        [wrapper] + args,
        capture_output=True,
        text=True,
        check=True,
        env={**os.environ, **env} if env else None,
    )
    return result.stdout.split()


class CrossCompilerWrapperTest(unittest.TestCase):
    """Generates a cross wrapper around an argv-echoing fake compiler and
    asserts the transformed command line."""

    def _wrapper(
        self,
        tmp: str,
        is_darwin: bool = False,
        wrapper_flags: list[str] | None = None,
        static_runtime_archives: list[str] | None = None,
        exe_link_flags: list[str] | None = None,
    ) -> str:
        echo = path.join(tmp, "echo_cc")
        with open(echo, "w") as f:
            f.write('#!/bin/sh\nprintf \'%s\\n\' "$@"\n')
        os.chmod(echo, 0o755)
        return build_helper._make_cross_compiler_wrapper(
            tmp,
            "cc",
            echo,
            wrapper_flags or [],
            is_darwin=is_darwin,
            static_runtime_archives=static_runtime_archives,
            exe_link_flags=exe_link_flags,
        )

    def test_identity_flags_are_reinjected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, wrapper_flags=["-target", "aarch64-linux-gnu"])
            argv = _run_wrapper(wrapper, ["-c", "x.c"])
            self.assertEqual(["-target", "aarch64-linux-gnu", "-c", "x.c"], argv)

    def test_host_linker_leaks_are_dropped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            argv = _run_wrapper(
                wrapper,
                ["-bundle", "-undefined", "dynamic_lookup", "-arch", "arm64", "-shared", "a.o"],
            )
            self.assertEqual(["-shared", "a.o"], argv)

    def test_darwin_target_keeps_bundle_and_adds_dynamic_lookup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, is_darwin=True)
            argv = _run_wrapper(wrapper, ["-bundle", "a.o"])
            self.assertEqual(["-bundle", "a.o", "-Wl,-undefined,dynamic_lookup"], argv)

    def test_darwin_target_respects_existing_dynamic_lookup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, is_darwin=True)
            argv = _run_wrapper(wrapper, ["-bundle", "-undefined", "dynamic_lookup", "a.o"])
            self.assertEqual(["-bundle", "-undefined", "dynamic_lookup", "a.o"], argv)

    def test_probe_invocations_are_left_alone(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, is_darwin=True)
            argv = _run_wrapper(wrapper, ["--version"])
            self.assertEqual(["--version"], argv)

    def test_debug_flag_is_stripped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp)
            argv = _run_wrapper(wrapper, [build_helper._DEBUG_FLAG, "-c", "x.c"])
            self.assertEqual(["-c", "x.c"], argv)

    def test_exe_link_flags_on_every_link(self) -> None:
        # rustc invokes the wrapper as "-C linker" with cargo's own argv —
        # $LDSHARED never reaches it, so the toolchain's crt/search-path
        # flags must be baked in.
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, exe_link_flags=["-B/sys/lib", "--sysroot=/sys"])
            argv = _run_wrapper(wrapper, ["main.o", "-o", "probe"])
            self.assertEqual(["main.o", "-o", "probe", "-B/sys/lib", "--sysroot=/sys"], argv)

    def test_exe_link_flags_not_on_compile_or_probe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, exe_link_flags=["-B/sys/lib"])
            self.assertEqual(["-c", "x.c"], _run_wrapper(wrapper, ["-c", "x.c"]))
            self.assertEqual(["--version"], _run_wrapper(wrapper, ["--version"]))

    def test_lgcc_s_dropped_with_static_runtime(self) -> None:
        # rustc hardcodes -lgcc_s on *-linux-gnu; the llvm toolchain has no
        # libgcc — the unwinder arrives via the static runtime archives.
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, static_runtime_archives=["/tc/libunwind.a"], exe_link_flags=["-B/sys/lib"])
            argv = _run_wrapper(wrapper, ["main.o", "-lgcc_s", "-o", "probe"])
            self.assertNotIn("-lgcc_s", argv)
            self.assertEqual(["main.o", "-o", "probe", "-B/sys/lib", "/tc/libunwind.a"], argv)

    def test_lgcc_s_becomes_lunwind_without_static_runtime(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, exe_link_flags=["-B/sys/lib"])
            argv = _run_wrapper(wrapper, ["main.o", "-lgcc_s", "-o", "probe"])
            self.assertEqual(["main.o", "-lunwind", "-o", "probe", "-B/sys/lib"], argv)

    def test_lgcc_s_kept_when_toolchain_links_it(self) -> None:
        # A libstdc++ toolchain links libgcc_s itself and ships no libunwind.
        with tempfile.TemporaryDirectory() as tmp:
            link_flags = ["-nostdlib++", "-lstdc++", "-lgcc_s", "--unwindlib=none"]
            wrapper = self._wrapper(tmp, exe_link_flags=link_flags)
            argv = _run_wrapper(wrapper, ["a.o", "-shared", "-lgcc_s", "-o", "ext.so"])
            self.assertNotIn("-lunwind", argv)
            self.assertEqual(["a.o", "-shared", "-lgcc_s", "-o", "ext.so"] + link_flags, argv)

    def test_shared_link_lists_static_runtime_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, static_runtime_archives=["/tc/libunwind.a"], exe_link_flags=["-B/sys/lib"])
            argv = _run_wrapper(wrapper, ["a.o", "-shared", "-o", "ext.so"])
            self.assertEqual(1, argv.count("/tc/libunwind.a"))
            self.assertEqual(["a.o", "-shared", "-o", "ext.so", "/tc/libunwind.a", "-B/sys/lib"], argv)


class WrapperFlagExtractionTest(unittest.TestCase):
    def test_identity_flags_extracted_from_cflags(self) -> None:
        self.assertEqual(
            ["-target", "aarch64-linux-gnu", "--sysroot=/abs/sysroot"],
            build_helper._get_wrapper_flags(
                "-O2 -target aarch64-linux-gnu --sysroot=/abs/sysroot -fPIC"
            ),
        )

    def test_relative_sysroot_is_marked(self) -> None:
        flags = build_helper._get_wrapper_flags("--sysroot=external/llvm/sysroot")
        self.assertEqual(1, len(flags))
        self.assertTrue(flags[0].startswith("--sysroot="))
        self.assertIn("external/llvm/sysroot", flags[0])
        self.assertNotEqual("--sysroot=external/llvm/sysroot", flags[0])

    def test_no_identity_flags(self) -> None:
        self.assertEqual([], build_helper._get_wrapper_flags("-O2 -fPIC"))


class GenerateCrossSiteTest(unittest.TestCase):
    def _site(self, target_os: str, target_cpu: str, macos_deployment_target: str | None = None) -> str:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        site_dir = build_helper._generate_cross_site(self.tmp.name, target_os, target_cpu, macos_deployment_target)
        with open(path.join(site_dir, "sitecustomize.py")) as f:
            return f.read()

    def test_linux_identity(self) -> None:
        content = self._site("linux", "aarch64")
        self.assertIn("'aarch64'", content)
        self.assertIn("'Linux'", content)
        self.assertIn("sys.platform = 'linux'", content)

    def test_darwin_machine_is_arm64(self) -> None:
        content = self._site("darwin", "aarch64")
        self.assertIn("'arm64'", content)
        self.assertNotIn("'aarch64'", content)
        self.assertIn("sys.platform = 'darwin'", content)

    def _run_in_site(self, code: str) -> str:
        env = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
        env["PYTHONPATH"] = path.join(self.tmp.name, ".cross_site")
        result = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout.strip()

    def test_darwin_site_runs_off_macos(self) -> None:
        # urllib.request imports _scproxy under sys.platform == "darwin" and
        # consults it for a dotless host; packaging.tags reads the macOS
        # version and arch from platform.mac_ver(), whose arguments are only
        # fallbacks for when the version can't be read.
        for target_cpu, deployment_target, expected in (
            ("aarch64", None, "11.0 arm64"),
            ("x86_64", "10.15", "10.15 x86_64"),
            ("aarch64", "11", "11.0 arm64"),
        ):
            with self.subTest(target_cpu=target_cpu, deployment_target=deployment_target):
                self._site("darwin", target_cpu, deployment_target)
                out = self._run_in_site(
                    "import platform, urllib.request; urllib.request.proxy_bypass('localhost'); "
                    "v = platform.mac_ver('9.9', ('', '', ''), machine='ppc'); print(v[0], v[2])"
                )
                self.assertEqual(expected, out)

    def test_manylinux_hook_refuses_compatibility(self) -> None:
        self._site("linux", "x86_64")
        with open(path.join(self.tmp.name, ".cross_site", "_manylinux.py")) as f:
            hook = f.read()
        self.assertIn("return False", hook)


class DarwinKernelReleaseTest(unittest.TestCase):
    def test_known_versions(self) -> None:
        for deployment, expected_major in (
            ("10.2", 6),
            ("10.15", 19),
            ("11.0", 20),
            ("12.5", 21),
            ("15.0", 24),
            ("26.0", 25),
        ):
            release = build_helper._darwin_kernel_release(deployment)
            self.assertEqual(expected_major, int(release.split(".")[0]))

    def test_unknown_falls_back(self) -> None:
        self.assertEqual("20.0.0", build_helper._darwin_kernel_release(None))
        self.assertEqual("20.0.0", build_helper._darwin_kernel_release("bogus"))
        self.assertEqual("20.0.0", build_helper._darwin_kernel_release("10"))


class MacosDeploymentTargetTest(unittest.TestCase):
    def test_parses_sysconfigdata_literal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            f = path.join(tmp, "_sysconfigdata__darwin_arm64.py")
            with open(f, "w") as fh:
                fh.write("build_time_vars = {'MACOSX_DEPLOYMENT_TARGET': '11.0'}\n")
            self.assertEqual("11.0", build_helper._macosx_deployment_target(f))

    def test_missing_file_returns_none(self) -> None:
        self.assertIsNone(build_helper._macosx_deployment_target("/nonexistent"))



class MesonCrossFileTest(unittest.TestCase):
    def _cross_file(self, target_os: str, target_cpu: str) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            env = {"CC": "/wrap/cc", "CXX": "/wrap/c++", "AR": "/tools/ar", "STRIP": "/tools/strip"}
            cross_file = build_helper._generate_meson_cross_file(tmp, env, target_os, target_cpu)
            with open(cross_file) as f:
                return f.read()

    def test_binaries_and_host_machine(self) -> None:
        content = self._cross_file("linux", "aarch64")
        self.assertIn("c = '/wrap/cc'", content)
        self.assertIn("cpp = '/wrap/c++'", content)
        self.assertIn("ar = '/tools/ar'", content)
        self.assertIn("system = 'linux'", content)
        self.assertIn("cpu_family = 'aarch64'", content)
        self.assertIn("needs_exe_wrapper = true", content)
        # Anchored to line start: "needs_exe_wrapper" contains the substring.
        self.assertNotIn("\nexe_wrapper =", content)

    def test_longdouble_property_for_known_abis(self) -> None:
        self.assertIn("longdouble_format = 'IEEE_QUAD_LE'", self._cross_file("linux", "aarch64"))
        self.assertIn(
            "longdouble_format = 'INTEL_EXTENDED_16_BYTES_LE'",
            self._cross_file("linux", "x86_64"),
        )
        self.assertIn("longdouble_format = 'IEEE_DOUBLE_LE'", self._cross_file("darwin", "aarch64"))

    def test_no_longdouble_for_unknown_abi(self) -> None:
        self.assertNotIn("longdouble_format", self._cross_file("linux", "arm"))


class CmakeToolchainFileTest(unittest.TestCase):
    def _toolchain(self, target_os: str, target_cpu: str, env: dict[str, str] | None = None) -> tuple[str, str]:
        tmp = tempfile.mkdtemp()
        build_env = env if env is not None else {"CC": "/wrap/cc", "CXX": "/wrap/c++", "AR": "/tools/ar", "STRIP": "/tools/strip"}
        toolchain = build_helper._generate_cmake_toolchain_file(tmp, build_env, target_os, target_cpu)
        with open(toolchain) as f:
            return f.read(), tmp

    def test_compilers_and_system(self) -> None:
        content, _ = self._toolchain("linux", "aarch64")
        self.assertIn('set(CMAKE_SYSTEM_NAME "Linux")', content)
        self.assertIn('set(CMAKE_SYSTEM_PROCESSOR "aarch64")', content)
        self.assertIn('set(CMAKE_C_COMPILER "/wrap/cc")', content)
        self.assertIn('set(CMAKE_CXX_COMPILER "/wrap/c++")', content)
        self.assertIn('set(CMAKE_AR "/tools/ar")', content)
        self.assertIn('set(CMAKE_STRIP "/tools/strip")', content)

    def test_os_titlecased(self) -> None:
        content, _ = self._toolchain("darwin", "aarch64")
        self.assertIn('set(CMAKE_SYSTEM_NAME "Darwin")', content)

    def test_unknown_os_passes_through(self) -> None:
        content, _ = self._toolchain("freebsd", "x86_64")
        self.assertIn('set(CMAKE_SYSTEM_NAME "freebsd")', content)

    def test_ar_strip_default_to_bare_names(self) -> None:
        content, _ = self._toolchain("linux", "x86_64", env={"CC": "/wrap/cc", "CXX": "/wrap/c++"})
        self.assertIn('set(CMAKE_AR "ar")', content)
        self.assertIn('set(CMAKE_STRIP "strip")', content)

    def test_ranlib_routes_ar_s(self) -> None:
        # CMake runs an auto-discovered CMAKE_RANLIB after `ar qc`; left unset
        # that is the host's ranlib against the target's archives. The wrapper
        # must route `ar s` (ranlib's POSIX spelling) through our AR.
        content, tmp = self._toolchain("linux", "x86_64")
        ranlib = path.join(tmp, ".rules_py_compilers", "ranlib")
        self.assertIn('set(CMAKE_RANLIB "{}")'.format(ranlib), content)
        with open(ranlib) as f:
            wrapper = f.read()
        self.assertIn('exec "/tools/ar" s "$@"', wrapper)
        self.assertTrue(os.access(ranlib, os.X_OK))

    def test_paths_with_spaces_stay_quoted(self) -> None:
        content, _ = self._toolchain("linux", "x86_64", env={"CC": "/tmp/with space/cc", "CXX": "/tmp/with space/c++"})
        self.assertIn('set(CMAKE_C_COMPILER "/tmp/with space/cc")', content)
        self.assertIn('set(CMAKE_CXX_COMPILER "/tmp/with space/c++")', content)


class ConfigureCargoCrossEnvTest(unittest.TestCase):
    def _env(self) -> dict[str, str]:
        return {"CC": "/wrap/cc", "RUSTC": "/rust/toolchain/bin/rustc"}

    def test_triple_glibc_and_musl(self) -> None:
        env = self._env()
        build_helper._configure_cargo_cross_env(env, tempfile.mkdtemp(), "linux", "aarch64", "glibc")
        self.assertEqual("aarch64-unknown-linux-gnu", env["CARGO_BUILD_TARGET"])
        self.assertEqual("/wrap/cc", env["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER"])

        env = self._env()
        build_helper._configure_cargo_cross_env(env, tempfile.mkdtemp(), "linux", "aarch64", "musl")
        self.assertEqual("aarch64-unknown-linux-musl", env["CARGO_BUILD_TARGET"])
        self.assertEqual("/wrap/cc", env["CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER"])

    def test_triple_darwin(self) -> None:
        env = self._env()
        build_helper._configure_cargo_cross_env(env, tempfile.mkdtemp(), "darwin", "aarch64", "libsystem")
        self.assertEqual("aarch64-apple-darwin", env["CARGO_BUILD_TARGET"])

    def test_unknown_libc_fails_loudly(self) -> None:
        # A hardcoded -gnu suffix would silently target the wrong ABI; the
        # mapping must refuse what it does not know.
        with self.assertRaises(ValueError):
            build_helper._configure_cargo_cross_env(self._env(), tempfile.mkdtemp(), "linux", "aarch64", "uclibc")

    def test_pyo3_and_maturin_args(self) -> None:
        env = self._env()
        build_helper._configure_cargo_cross_env(env, tempfile.mkdtemp(), "linux", "x86_64", "glibc")
        expected = "{}.{}".format(sys.version_info.major, sys.version_info.minor)
        self.assertEqual(expected, env["PYO3_CROSS_PYTHON_VERSION"])
        self.assertEqual("--interpreter python" + expected, env["MATURIN_PEP517_ARGS"])

    def test_maturin_args_preserve_package_values(self) -> None:
        env = self._env()
        env["MATURIN_PEP517_ARGS"] = "--cargo-extra-args=--features foo"
        build_helper._configure_cargo_cross_env(env, tempfile.mkdtemp(), "linux", "x86_64", "glibc")
        expected = "{}.{}".format(sys.version_info.major, sys.version_info.minor)
        self.assertEqual(
            "--interpreter python{} --cargo-extra-args=--features foo".format(expected),
            env["MATURIN_PEP517_ARGS"],
        )

    def test_rustc_wrapper_uses_merged_sysroot(self) -> None:
        tmp = tempfile.mkdtemp()
        # Fake target toolchain (bin/rustc) and host sysroot with an exec-std entry.
        target_rustc = path.join(tmp, "target_tc", "bin", "rustc")
        makedirs(path.dirname(target_rustc))
        open(target_rustc, "w").close()
        makedirs(path.join(tmp, "target_tc", "lib", "rustlib", "aarch64-unknown-linux-gnu"))
        host_sysroot = path.join(tmp, "host_sysroot")
        makedirs(path.join(host_sysroot, "lib", "rustlib", "aarch64-apple-darwin"))

        env = self._env()
        env["RUSTC"] = target_rustc
        env["RULES_PY_RUST_HOST_SYSROOT"] = host_sysroot
        build_helper._configure_cargo_cross_env(env, tmp, "linux", "aarch64", "glibc")

        wrapper = env["RUSTC"]
        self.assertNotEqual(target_rustc, wrapper)
        with open(wrapper) as f:
            content = f.read()
        self.assertIn("--sysroot", content)
        self.assertTrue(os.access(wrapper, os.X_OK))
        # The merged sysroot exposes the host's rustlib entries (exec std for
        # build scripts) alongside the target's.
        merged = path.join(tmp, ".rust_sysroot", "lib", "rustlib")
        self.assertTrue(path.islink(path.join(merged, "aarch64-apple-darwin")))
        self.assertTrue(path.islink(path.join(merged, "aarch64-unknown-linux-gnu")))


    def test_target_sysroot_from_toolchain_wins_over_rustc_location(self) -> None:
        # rules_rs-style layout: rustc in one repository, rust-std in another,
        # both assembled into the toolchain's generated sysroot.
        tmp = tempfile.mkdtemp()
        target_rustc = path.join(tmp, "rustc_repo", "bin", "rustc")
        makedirs(path.dirname(target_rustc))
        open(target_rustc, "w").close()
        generated = path.join(tmp, "generated_sysroot")
        makedirs(path.join(generated, "lib", "rustlib", "aarch64-unknown-linux-gnu"))
        host_sysroot = path.join(tmp, "host_sysroot")
        makedirs(path.join(host_sysroot, "lib", "rustlib", "x86_64-unknown-linux-gnu"))

        env = self._env()
        env["RUSTC"] = target_rustc
        env["RULES_PY_RUST_SYSROOT"] = generated
        env["RULES_PY_RUST_HOST_SYSROOT"] = host_sysroot
        build_helper._configure_cargo_cross_env(env, tmp, "linux", "aarch64", "glibc")

        merged = path.join(tmp, ".rust_sysroot", "lib", "rustlib")
        self.assertTrue(path.islink(path.join(merged, "aarch64-unknown-linux-gnu")))
        self.assertTrue(path.islink(path.join(merged, "x86_64-unknown-linux-gnu")))


class InjectCargoLockTest(unittest.TestCase):
    def _tree(self, manifest_rel: str, pyproject: str | None = None) -> tuple[str, str, str]:
        tmp = tempfile.mkdtemp()
        manifest = path.join(tmp, "worktree", manifest_rel)
        makedirs(path.dirname(manifest), exist_ok=True)
        open(manifest, "w").close()
        if pyproject is not None:
            with open(path.join(tmp, "worktree", "pyproject.toml"), "w") as f:
                f.write(pyproject)
        # A stub cargo answering `locate-project --workspace` with the crate's
        # own manifest: the test pins where cargo says the workspace root is.
        cargo = path.join(tmp, "cargo")
        with open(cargo, "w") as f:
            f.write(
                "#!/bin/sh\n"
                'while [ "$#" -gt 0 ]; do case "$1" in --manifest-path) manifest="$2";; esac; shift; done\n'
                'echo "$manifest"\n'
            )
        chmod(cargo, 0o755)
        lock = path.join(tmp, "user.Cargo.lock")
        with open(lock, "w") as f:
            f.write("version = 4\n")
        return path.join(tmp, "worktree"), lock, cargo

    def test_lock_lands_next_to_the_root_manifest(self) -> None:
        worktree, lock, cargo = self._tree("Cargo.toml")
        dest = build_helper._inject_cargo_lock(worktree, lock, cargo)
        self.assertEqual(path.join(worktree, "Cargo.lock"), dest)
        assert dest is not None
        with open(dest) as f:
            self.assertEqual("version = 4\n", f.read())

    def test_nested_manifest_is_found_at_any_depth(self) -> None:
        # bcrypt keeps its crate under src/_bcrypt/.
        worktree, lock, cargo = self._tree(path.join("src", "_bcrypt", "Cargo.toml"))
        self.assertEqual(path.join(worktree, "src", "_bcrypt", "Cargo.lock"), build_helper._inject_cargo_lock(worktree, lock, cargo))

    def test_maturin_manifest_path_is_honored(self) -> None:
        worktree, lock, cargo = self._tree(
            path.join("src", "_bcrypt", "Cargo.toml"),
            pyproject="[build-system]\nbuild-backend = 'maturin'\n\n[tool.maturin]\nmanifest-path = 'src/_bcrypt/Cargo.toml'\n",
        )
        deeper = path.join(worktree, "vendor", "dep", "Cargo.toml")
        makedirs(path.dirname(deeper))
        open(deeper, "w").close()
        self.assertEqual(path.join(worktree, "src", "_bcrypt", "Cargo.lock"), build_helper._inject_cargo_lock(worktree, lock, cargo))

    def test_no_manifest_is_a_rejected_inconsistency(self) -> None:
        # A declared lock over a manifest-less tree cannot be placed; that is
        # an inconsistent override, not a silent no-op.
        worktree = tempfile.mkdtemp()
        with self.assertRaises(SystemExit):
            build_helper._inject_cargo_lock(worktree, "/nonexistent/Cargo.lock", "/bin/true")
        self.assertIsNone(build_helper._inject_cargo_lock(worktree, "", None))

    def test_setuptools_rust_declarative_ext_module_path_is_honored(self) -> None:
        worktree, lock, cargo = self._tree(
            path.join("rust", "Cargo.toml"),
            pyproject=(
                "[build-system]\n"
                'requires = ["setuptools", "setuptools-rust"]\n'
                'build-backend = "setuptools.build_meta"\n\n'
                "[[tool.setuptools-rust.ext-modules]]\n"
                'target = "pkg._native"\n'
                'path = "rust/Cargo.toml"\n'
            ),
        )
        other = path.join(worktree, "extra", "Cargo.toml")
        makedirs(path.dirname(other))
        with open(other, "w") as f:
            f.write('[package]\nname = "other"\nversion = "0.1.0"\n')
        self.assertEqual(
            path.join(worktree, "rust", "Cargo.lock"),
            build_helper._inject_cargo_lock(worktree, lock, cargo),
        )

    def test_setuptools_rust_single_workspace_multiple_manifests_resolves_root(self) -> None:
        worktree, lock, cargo = self._tree(
            "Cargo.toml",
            pyproject=(
                "[build-system]\n"
                'requires = ["setuptools", "setuptools-rust"]\n'
                'build-backend = "setuptools.build_meta"\n'
            ),
        )
        with open(path.join(worktree, "Cargo.toml"), "w") as f:
            f.write('[workspace]\nmembers = ["crates/ext"]\n')
        member = path.join(worktree, "crates", "ext", "Cargo.toml")
        makedirs(path.dirname(member))
        with open(member, "w") as f:
            f.write('[package]\nname = "ext"\nversion = "0.1.0"\n')
        self.assertEqual(
            path.join(worktree, "Cargo.lock"),
            build_helper._inject_cargo_lock(worktree, lock, cargo),
        )

    def test_setuptools_rust_independent_workspaces_are_rejected(self) -> None:
        worktree, lock, cargo = self._tree(
            path.join("a", "Cargo.toml"),
            pyproject=(
                "[build-system]\n"
                'requires = ["setuptools", "setuptools-rust"]\n'
                'build-backend = "setuptools.build_meta"\n'
            ),
        )
        other = path.join(worktree, "b", "Cargo.toml")
        makedirs(path.dirname(other))
        with open(other, "w") as f:
            f.write('[package]\nname = "b"\nversion = "0.1.0"\n')
        with self.assertRaises(SystemExit):
            build_helper._inject_cargo_lock(worktree, lock, cargo)

    def test_explicit_workspace_root_places_lock_and_verifies_post_patch_workspace(self) -> None:
        worktree, lock, cargo = self._tree(path.join("src", "_bcrypt", "Cargo.toml"))
        dest = build_helper._inject_cargo_lock(worktree, lock, cargo, workspace_root="src/_bcrypt")
        self.assertEqual(path.join(worktree, "src", "_bcrypt", "Cargo.lock"), dest)
        assert dest is not None
        with open(dest) as f:
            self.assertEqual("version = 4\n", f.read())

        root_tree, root_lock, root_cargo = self._tree("Cargo.toml")
        root_dest = build_helper._inject_cargo_lock(root_tree, root_lock, root_cargo, workspace_root=".")
        self.assertEqual(path.join(root_tree, "Cargo.lock"), root_dest)

        with self.assertRaises(SystemExit):
            build_helper._inject_cargo_lock(worktree, lock, cargo, workspace_root="missing")

        other = path.join(worktree, "Cargo.toml")
        with open(other, "w") as f:
            f.write('[package]\nname = "root"\nversion = "0.1.0"\n')
        mismatch_cargo = path.join(path.dirname(worktree), "cargo_mismatch")
        with open(mismatch_cargo, "w") as f:
            f.write(f"#!/bin/sh\necho '{other}'\n")
        chmod(mismatch_cargo, 0o755)
        with self.assertRaises(SystemExit):
            build_helper._inject_cargo_lock(worktree, lock, mismatch_cargo, workspace_root="src/_bcrypt")


class ForbidBackendToolchainDownloadsTest(unittest.TestCase):
    def test_maturin_may_not_download_rust(self) -> None:
        env: dict[str, str] = {}
        build_helper._forbid_backend_toolchain_downloads(env)
        self.assertEqual("1", env["MATURIN_NO_INSTALL_RUST"])

    def test_explicit_package_env_wins(self) -> None:
        env = {"MATURIN_NO_INSTALL_RUST": "0"}
        build_helper._forbid_backend_toolchain_downloads(env)
        self.assertEqual("0", env["MATURIN_NO_INSTALL_RUST"])


class CargoOfflineTest(unittest.TestCase):
    def test_vendor_dir_replaces_crates_io_and_forbids_network(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "CARGO_HOME": path.join(tmp, ".cargo_home")}
        build_helper._configure_cargo_offline(env, "/exec/external/repo/vendor")
        with open(path.join(tmp, ".cargo_home", "config.toml")) as f:
            config = f.read()
        self.assertIn('[source.crates-io]\nreplace-with = "vendored-sources"', config)
        self.assertIn('[source.vendored-sources]\ndirectory = "/exec/external/repo/vendor"', config)
        self.assertEqual("true", env["CARGO_NET_OFFLINE"])

    def test_no_cargo_home_means_no_cargo(self) -> None:
        env = {"RUSTC": "/usr/bin/rustc"}
        build_helper._configure_cargo_offline(env, "/vendor")
        self.assertNotIn("CARGO_NET_OFFLINE", env)

    def test_no_vendor_dir_leaves_cargo_online(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "CARGO_HOME": tmp}
        build_helper._configure_cargo_offline(env, "")
        self.assertNotIn("CARGO_NET_OFFLINE", env)
        self.assertFalse(path.exists(path.join(tmp, "config.toml")))

    def test_declared_workspace_only_lock_still_forbids_network(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "CARGO_HOME": tmp}
        build_helper._configure_cargo_offline(env, "", has_cargo_lock=True)
        self.assertEqual("true", env["CARGO_NET_OFFLINE"])
        self.assertFalse(path.exists(path.join(tmp, "config.toml")))


class RustcWrapperTest(unittest.TestCase):
    """Runs the unified rustc wrapper around an argv-echoing fake rustc."""

    def _fake_rustc(self, tmp: str) -> str:
        rustc = path.join(tmp, "tc", "bin", "rustc")
        makedirs(path.dirname(rustc))
        with open(rustc, "w") as f:
            f.write('#!/bin/sh\nprintf \'%s\\n\' "$@"\n')
        os.chmod(rustc, 0o755)
        return rustc

    def test_target_crates_get_remap_sysroot_and_one_codegen_unit(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"RUSTC": self._fake_rustc(tmp)}
        build_helper._wrap_rustc(
            env,
            path.join(tmp, ".rules_py_rustc"),
            ["--remap-path-prefix=/exec=.", "--sysroot", "/tc/sysroot"],
            target_args=["-C", "codegen-units=1"],
            target_triple="aarch64-unknown-linux-gnu",
        )
        argv = _run_wrapper(env["RUSTC"], ["--crate-name", "ext", "--target", "aarch64-unknown-linux-gnu"])
        self.assertEqual(
            [
                "--remap-path-prefix=/exec=.",
                "--sysroot",
                "/tc/sysroot",
                "-C",
                "codegen-units=1",
                "--crate-name",
                "ext",
                "--target",
                "aarch64-unknown-linux-gnu",
            ],
            argv,
        )

    def test_exec_platform_crates_keep_cargo_codegen(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"RUSTC": self._fake_rustc(tmp)}
        build_helper._wrap_rustc(
            env,
            path.join(tmp, ".rules_py_rustc"),
            ["--sysroot", "/tc/sysroot"],
            target_args=["-C", "codegen-units=1"],
            target_triple="aarch64-unknown-linux-gnu",
        )
        argv = _run_wrapper(env["RUSTC"], ["--crate-name", "build_script_build"])
        self.assertNotIn("codegen-units=1", argv, "build scripts and proc-macros never reach the wheel")

    def test_native_build_treats_every_crate_as_target(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"RUSTC": self._fake_rustc(tmp)}
        build_helper._wrap_rustc(
            env,
            path.join(tmp, ".rules_py_rustc"),
            ["--sysroot", "/tc/sysroot"],
            target_args=["-C", "codegen-units=1"],
            target_triple=None,
        )
        argv = _run_wrapper(env["RUSTC"], ["--crate-name", "ext"])
        self.assertIn("codegen-units=1", argv)

    def test_cargo_metadata_is_preserved_verbatim(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"RUSTC": self._fake_rustc(tmp)}
        build_helper._wrap_rustc(
            env,
            path.join(tmp, ".rules_py_rustc"),
            ["--remap-path-prefix=/exec=.", "--sysroot", "/tc/sysroot"],
            target_args=["-C", "codegen-units=1"],
            target_triple="aarch64-unknown-linux-gnu",
        )
        argv = _run_wrapper(
            env["RUSTC"],
            ["--crate-name", "ext", "-C", "metadata=deadbeef", "-Cmetadata=cafe", "--target", "aarch64-unknown-linux-gnu"],
        )
        self.assertIn("metadata=deadbeef", argv)
        self.assertIn("-Cmetadata=cafe", argv)

    def test_native_env_writes_single_wrapper_with_remap_and_sysroot(self) -> None:
        tmp = tempfile.mkdtemp()
        real_rustc = self._fake_rustc(tmp)
        env = {"CARGO": "/tc/bin/cargo", "RUSTC": real_rustc, "RULES_PY_RUST_SYSROOT": "/tc/sysroot"}
        wrapped = build_helper._configure_cargo_native_env(env, tmp, execroot="/sandbox/execroot")
        self.assertTrue(wrapped)
        with open(env["RUSTC"]) as f:
            content = f.read()
        self.assertIn(real_rustc, content)
        argv = _run_wrapper(env["RUSTC"], ["--crate-name", "ext"])
        self.assertEqual(
            ["--remap-path-prefix=/sandbox/execroot=.", "--sysroot", "/tc/sysroot", "-C", "codegen-units=1", "--crate-name", "ext"],
            argv,
        )



class CcRsEnvTest(unittest.TestCase):
    def test_cc_rs_finds_the_wired_toolchain_under_both_spellings(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CC": "/w/cc", "CXX": "/w/c++", "AR": "/w/ar"}
        build_helper._cc_rs_env(env, tmp, "aarch64-unknown-linux-gnu")
        for spelling in ("aarch64-unknown-linux-gnu", "aarch64_unknown_linux_gnu"):
            self.assertEqual("/w/cc", env["CC_" + spelling])
            self.assertEqual("/w/c++", env["CXX_" + spelling])
            self.assertEqual("/w/ar", env["AR_" + spelling])
            ranlib = env["RANLIB_" + spelling]
            self.assertTrue(os.access(ranlib, os.X_OK))
            with open(ranlib) as f:
                self.assertIn('exec "/w/ar" s "$@"', f.read())

    def test_no_ar_no_archiver_vars(self) -> None:
        env = {"CC": "/w/cc", "CXX": "/w/c++"}
        build_helper._cc_rs_env(env, tempfile.mkdtemp(), "x86_64-unknown-linux-gnu")
        self.assertNotIn("AR_x86_64-unknown-linux-gnu", env)
        self.assertNotIn("RANLIB_x86_64_unknown_linux_gnu", env)
        self.assertEqual("/w/cc", env["CC_x86_64_unknown_linux_gnu"])

    def test_cross_env_exports_cc_rs_vars(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "RUSTC": "/tc/bin/rustc", "CC": "/w/cc", "CXX": "/w/c++", "AR": "/w/ar"}
        build_helper._configure_cargo_cross_env(env, tmp, "linux", "x86_64", "musl")
        self.assertEqual("/w/cc", env["CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER"])
        self.assertEqual("/w/cc", env["CC_x86_64-unknown-linux-musl"])
        self.assertEqual("/w/c++", env["CXX_x86_64_unknown_linux_musl"])


class CargoNativeEnvTest(unittest.TestCase):
    def test_rustc_gets_the_toolchain_sysroot(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "RUSTC": "/tc/bin/rustc", "RULES_PY_RUST_SYSROOT": "/tc/sysroot", "RULES_PY_RUST_HOST_SYSROOT": "/exec/sysroot"}
        build_helper._configure_cargo_native_env(env, tmp)
        with open(env["RUSTC"]) as f:
            content = f.read()
        self.assertIn("'--sysroot', '/tc/sysroot'", content)
        self.assertIn("/tc/bin/rustc", content)
        self.assertTrue(os.access(env["RUSTC"], os.X_OK))

    def test_host_sysroot_is_the_fallback(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"CARGO": "/tc/bin/cargo", "RUSTC": "/tc/bin/rustc", "RULES_PY_RUST_HOST_SYSROOT": "/exec/sysroot"}
        build_helper._configure_cargo_native_env(env, tmp)
        with open(env["RUSTC"]) as f:
            self.assertIn("/exec/sysroot", f.read())

    def test_no_rust_toolchain_leaves_rustc_alone(self) -> None:
        tmp = tempfile.mkdtemp()
        env = {"RUSTC": "/usr/bin/rustc"}
        build_helper._configure_cargo_native_env(env, tmp)
        self.assertEqual("/usr/bin/rustc", env["RUSTC"])


class BuildBackendTest(unittest.TestCase):
    def test_declared_backend(self) -> None:
        data = {"build-system": {"build-backend": "mesonpy"}}
        self.assertEqual("mesonpy", build_helper._build_backend(data))

    def test_missing_cases(self) -> None:
        for data in (None, {}, {"build-system": {}}, {"build-system": "bogus"}, {"build-system": {"build-backend": 3}}):
            self.assertIsNone(build_helper._build_backend(data))


class StaticRuntimeArchivesTest(unittest.TestCase):
    def _wrapper(self, tmp: str, archives: list[str]) -> str:
        echo = path.join(tmp, "echo_cc")
        with open(echo, "w") as f:
            f.write('#!/bin/sh\nprintf \'%s\\n\' "$@"\n')
        os.chmod(echo, 0o755)
        return build_helper._make_cross_compiler_wrapper(
            tmp, "c++", echo, [], static_runtime_archives=archives
        )

    def test_shared_links_append_runtime_archives(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, ["/rt/libc++.a", "/rt/libc++abi.a"])
            argv = _run_wrapper(wrapper, ["-shared", "a.o"])
            self.assertEqual(["-shared", "a.o", "/rt/libc++.a", "/rt/libc++abi.a"], argv)

    def test_compiles_and_probes_untouched(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, ["/rt/libc++.a"])
            self.assertEqual(["-c", "x.cc"], _run_wrapper(wrapper, ["-c", "x.cc"]))
            self.assertEqual(["--version"], _run_wrapper(wrapper, ["--version"]))

    def test_no_archives_no_append(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = self._wrapper(tmp, [])
            self.assertEqual(["-shared", "a.o"], _run_wrapper(wrapper, ["-shared", "a.o"]))



class MsvcCompilerEnvTest(unittest.TestCase):
    def test_cl_exe_is_driven_by_the_environment(self) -> None:
        ambient = {
            "CC": "gcc",
            "CXX": "g++",
            "CPP": "cpp",
            "AR": "ar",
            "LDSHARED": "gcc -shared",
            "LDCXXSHARED": "g++ -shared",
            "INCLUDE": "__EXECROOT__/sdk/include",
        }
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, ambient):
            env = build_helper._compiler_env(tmp, "__EXECROOT__", msvc=True)
        for key in ambient:
            if key != "INCLUDE":
                self.assertNotIn(key, env)
        self.assertEqual("1", env["DISTUTILS_USE_SDK"])
        self.assertEqual("1", env["MSSdk"])
        self.assertEqual(os.getcwd() + "/sdk/include", env["INCLUDE"])

    def test_cargo_links_msvc_targets_with_rust_lld(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = build_helper._compiler_env(tmp, msvc=True)
        self.assertEqual("rust-lld", env["CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER"])
        self.assertEqual("rust-lld", env["CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_LINKER"])

    def test_cargo_linker_set_by_the_environment_is_kept(self) -> None:
        ambient = {"CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER": "C:/llvm/lld-link.exe"}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, ambient):
            env = build_helper._compiler_env(tmp, msvc=True)
        self.assertEqual("C:/llvm/lld-link.exe", env["CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER"])

    def test_cargo_still_reaches_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CARGO": "/rust/bin/cargo"}):
            env = build_helper._compiler_env(tmp, msvc=True)
        self.assertTrue(env["PATH"].startswith("/rust/bin" + os.pathsep))
        self.assertEqual(path.join(tmp, ".cargo_home"), env["CARGO_HOME"])

    def test_default_keeps_gnu_variables(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CC": "/usr/bin/cc"}):
            env = build_helper._compiler_env(tmp)
        self.assertNotIn("DISTUTILS_USE_SDK", env)
        self.assertIn("CC", env)


class ClangClCompilerEnvTest(unittest.TestCase):
    _MSVC_MODULES = (
        "distutils._msvccompiler",
        "distutils.compilers.C.msvc",
        "setuptools._distutils._msvccompiler",
        "setuptools._distutils.compilers.C.msvc",
    )

    def setUp(self) -> None:
        # The toolchain hands over execroot-relative paths; run from a fake execroot.
        self.execroot = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.execroot)
        cwd = os.getcwd()
        os.chdir(self.execroot)
        self.addCleanup(os.chdir, cwd)
        for directory in ("llvm/bin", "llvm/include", "llvm/libcxx", "llvm/sysroot/lib", "llvm/resource/lib/windows"):
            makedirs(directory)
        self.tmp = path.join(self.execroot, "tmp")
        makedirs(self.tmp)

    def _env(self, flags: dict[str, list[str]] | None = None, extra: dict[str, str] | None = None) -> dict[str, str]:
        flags_path = path.join(self.execroot, "clang_cl_flags.json")
        with open(flags_path, "w") as f:
            json.dump(flags or {}, f)
        ambient = {
            "CC": "llvm/bin/clang-cl.exe",
            "CXX": "llvm/bin/clang-cl.exe",
            "AR": "llvm/bin/llvm-lib.exe",
            "CPP": "cpp",
            "LDSHARED": "gcc -shared",
            "PYTHONPATH": "/existing",
        } | (extra or {})
        with mock.patch.dict(os.environ, ambient):
            return build_helper._compiler_env(self.tmp, "__EXECROOT__", toolchain_flags=True, clang_cl_flags=flags_path)

    def _abs(self, *parts: str) -> str:
        return path.abspath(path.join(*parts))

    def test_tells_setuptools_no_visual_studio_is_needed(self) -> None:
        env = self._env()
        for key in ("CC", "CXX", "CPP", "AR", "LDSHARED", "LDCXXSHARED"):
            self.assertNotIn(key, env)
        self.assertEqual("1", env["DISTUTILS_USE_SDK"])
        self.assertEqual("1", env["MSSdk"])

    def test_cargo_links_with_the_toolchains_lld_link(self) -> None:
        env = self._env(extra={"CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER": "link.exe"})
        lld_link = self._abs("llvm", "bin", "lld-link.exe")
        self.assertEqual(lld_link, env["CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER"])
        self.assertEqual(lld_link, env["CARGO_TARGET_AARCH64_PC_WINDOWS_MSVC_LINKER"])

    def test_missing_compiler_fails_clearly(self) -> None:
        stderr = io.StringIO()
        with mock.patch.dict(os.environ, {}), mock.patch("sys.stderr", stderr), self.assertRaises(SystemExit):
            os.environ.pop("CC", None)
            flags_path = path.join(self.execroot, "clang_cl_flags.json")
            with open(flags_path, "w") as f:
                json.dump({}, f)
            build_helper._compiler_env(self.tmp, toolchain_flags=True, clang_cl_flags=flags_path)
        self.assertIn("has no c_compile tool", stderr.getvalue())

    def test_toolchain_flags_reach_cl_and_link(self) -> None:
        env = self._env({
            "cflags": ["/imsvcllvm/include", "-fPIC", "__EXECROOT__/llvm/include/x.h", "/DFOO"],
            "cxxflags": ["/imsvcllvm/include", "/clang:-isystem", "/clang:llvm/libcxx"],
            "ldshared_flags": [
                "/clang:-Xlinker",
                "/clang:/DLL",
                "/clang:-Xlinker",
                "/clang:/LIBPATH:llvm/sysroot/lib",
                "-resource-dir=__EXECROOT__/llvm/resource",
            ],
        })
        self.assertEqual(
            subprocess.list2cmdline([
                "/imsvc" + self._abs("llvm", "include"),
                os.getcwd() + "/llvm/include/x.h",
                "/DFOO",
                "/clang:-isystem",
                "/clang:" + self._abs("llvm", "libcxx"),
            ]),
            env["CL"],
        )
        self.assertEqual(
            subprocess.list2cmdline([
                "/LIBPATH:" + self._abs("llvm", "sysroot", "lib"),
                "/LIBPATH:" + self._abs(os.getcwd() + "/llvm/resource", "lib/windows"),
            ]),
            env["_LINK_"],
        )

    def test_flags_with_spaces_stay_one_argument(self) -> None:
        makedirs("Program Files/LLVM/include")
        env = self._env({
            "cflags": ["/imsvcProgram Files/LLVM/include", "/imsvc__EXECROOT__/Program Files/LLVM/include"],
            "cxxflags": [],
            "ldshared_flags": ["/clang:-Xlinker", "/clang:/LIBPATH:C:/Program Files/LLVM/lib"],
        })
        include = "/imsvc" + self._abs("Program Files", "LLVM", "include")
        self.assertEqual(
            '"{}" "/imsvc{}/Program Files/LLVM/include"'.format(include, os.getcwd()),
            env["CL"],
        )
        self.assertEqual('"/LIBPATH:C:/Program Files/LLVM/lib"', env["_LINK_"])

    def test_sitecustomize_points_every_msvc_module_at_the_toolchain(self) -> None:
        env = self._env()
        site_dir = path.join(self.tmp, ".clang_cl_site")
        self.assertEqual([site_dir, "/existing"], env["PYTHONPATH"].split(os.pathsep))

        # Stand-ins for the stdlib, distutils-hack and setuptools layouts;
        # setuptools >= 75's _msvccompiler is a shim without _find_exe.
        fakes = path.join(self.execroot, "fakes")
        find_exe = "def _find_exe(exe, paths=None):\n    return 'searched:' + exe\n"
        for name in self._MSVC_MODULES:
            parts = name.split(".")
            for depth in range(1, len(parts)):
                package = path.join(fakes, *parts[:depth])
                makedirs(package, exist_ok=True)
                open(path.join(package, "__init__.py"), "a").close()
            shim = name == "setuptools._distutils._msvccompiler"
            with open(path.join(fakes, *parts) + ".py", "w") as f:
                f.write("" if shim else find_exe)

        probe = "\n".join([
            "import importlib",
            "for name in {!r}:".format(self._MSVC_MODULES),
            "    module = importlib.import_module(name)",
            "    if not hasattr(module, '_find_exe'):",
            "        print(name, 'shim')",
            "        continue",
            "    print(name, module._find_exe('CL.exe'), module._find_exe('link.exe', []), module._find_exe('rc.exe'))",
        ])
        # sitecustomize is imported only by site, so run a fresh interpreter;
        # -s keeps a user site-packages from shadowing the fakes.
        child_env = {"PYTHONPATH": os.pathsep.join([site_dir, fakes]), "SETUPTOOLS_USE_DISTUTILS": "stdlib"}
        if "SYSTEMROOT" in os.environ:
            child_env["SYSTEMROOT"] = os.environ["SYSTEMROOT"]
        output = subprocess.check_output([sys.executable, "-s", "-c", probe], env=child_env, cwd=self.execroot, text=True)
        clang_cl = self._abs("llvm", "bin", "clang-cl.exe")
        lld_link = self._abs("llvm", "bin", "lld-link.exe")
        hooked = "{} " + clang_cl + " " + lld_link + " searched:rc.exe"
        self.assertEqual(
            [
                hooked.format("distutils._msvccompiler"),
                hooked.format("distutils.compilers.C.msvc"),
                "setuptools._distutils._msvccompiler shim",
                hooked.format("setuptools._distutils.compilers.C.msvc"),
            ],
            output.splitlines(),
        )


@unittest.skipIf(os.name == "nt", "the rustc wrapper is a script")
class RemapRustPathsTest(unittest.TestCase):
    def _echo_rustc(self, tmp: str) -> str:
        return _make_executable(tmp, "rustc", '#!/bin/sh\nprintf \'%s\\n\' "$@"\n')

    def test_rustc_gets_the_remap_before_its_args(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {"RUSTC": self._echo_rustc(tmp), "RUSTFLAGS": "-g"}
            build_helper._remap_rust_paths(env, tmp, "/sandbox/execroot")
            argv = _run_wrapper(env["RUSTC"], ["--crate-name", "x"])
        self.assertEqual(["--remap-path-prefix=/sandbox/execroot=.", "--crate-name", "x"], argv)
        self.assertEqual("-g", env["RUSTFLAGS"])
        self.assertNotIn("CARGO_ENCODED_RUSTFLAGS", env)
        self.assertNotIn("CARGO_BUILD_RUSTFLAGS", env)

    def test_remap_wraps_the_cross_sysroot_wrapper(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target_rustc = path.join(tmp, "target_tc", "bin", "rustc")
            makedirs(path.dirname(target_rustc))
            self._echo_rustc(path.dirname(target_rustc))
            makedirs(path.join(tmp, "target_tc", "lib", "rustlib"))
            host_sysroot = path.join(tmp, "host_sysroot")
            makedirs(path.join(host_sysroot, "lib", "rustlib"))
            env = {"CC": "/wrap/cc", "RUSTC": target_rustc, "RULES_PY_RUST_HOST_SYSROOT": host_sysroot}
            # Same order as main().
            build_helper._configure_cargo_cross_env(env, tmp, "linux", "aarch64", "glibc")
            build_helper._remap_rust_paths(env, tmp, "/sandbox/execroot")
            argv = _run_wrapper(env["RUSTC"], ["-vV"])
            merged = path.join(tmp, ".rust_sysroot")
        self.assertEqual(["--sysroot", merged, "--remap-path-prefix=/sandbox/execroot=.", "-vV"], argv)

    def test_without_rustc_nothing_is_wrapped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {}
            build_helper._remap_rust_paths(env, tmp, "/sandbox/execroot")
        self.assertEqual({}, env)


class RemapRustPathsWindowsTest(unittest.TestCase):
    def _remap(self, env: dict[str, str]) -> dict[str, str]:
        with mock.patch.object(os, "name", "nt"):
            build_helper._remap_rust_paths(env, "unused", "C:/sandbox/execroot")
        return env

    def test_remap_extends_the_rustflags_the_build_set(self) -> None:
        env = self._remap({"RUSTFLAGS": "-C target-feature=+crt-static"})
        self.assertEqual(
            "-C\x1ftarget-feature=+crt-static\x1f--remap-path-prefix=C:/sandbox/execroot=.",
            env["CARGO_ENCODED_RUSTFLAGS"],
        )

    def test_remap_extends_encoded_rustflags(self) -> None:
        env = self._remap({"CARGO_ENCODED_RUSTFLAGS": "-g"})
        self.assertEqual("-g\x1f--remap-path-prefix=C:/sandbox/execroot=.", env["CARGO_ENCODED_RUSTFLAGS"])

    def test_without_rustflags_the_package_keeps_its_own(self) -> None:
        self.assertEqual({"RUSTC": "rustc.exe"}, self._remap({"RUSTC": "rustc.exe"}))


class OpenBuildLogTest(unittest.TestCase):
    def test_backend_output_that_is_not_utf8_is_read_back(self) -> None:
        with build_helper._open_build_log() as log:
            subprocess.run(
                [sys.executable, "-c", "import sys; sys.stdout.buffer.write(b'before \\xff after')"],
                stdout=log,
                check=True,
            )
            log.seek(0)
            self.assertEqual("before \ufffd after", log.read())


class StabilizeSbomsTest(unittest.TestCase):
    _SBOM = "pkg-1.0.dist-info/sboms/pkg.cyclonedx.json"
    _RECORD = "pkg-1.0.dist-info/RECORD"

    def _write_wheel(self, directory: str, source_root: str) -> str:
        sbom = '{"bom-ref": "path+file://%s#pkg@1.0"}' % source_root
        wheel = path.join(directory, "pkg-1.0-cp312-cp312-linux_x86_64.whl")
        with zipfile.ZipFile(wheel, "w") as zf:
            zf.writestr("pkg/__init__.py", "")
            zf.writestr(self._SBOM, sbom)
            zf.writestr(
                self._RECORD,
                "pkg/__init__.py,sha256=x,0\n{},sha256=y,{}\n{},,\n".format(self._SBOM, len(sbom), self._RECORD),
            )
        return wheel

    def test_source_url_is_percent_encoded_like_cargo(self) -> None:
        self.assertEqual("file:///s%20b/x%23y", build_helper._sbom_source_url("/s b/x#y"))
        self.assertEqual("file:///C:/a%20b/pkg", build_helper._sbom_source_url("C:\\a b\\pkg"))

    def test_source_root_becomes_its_basename(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            first = self._write_wheel(tmp, "/sandbox/1/worktree/pkg-1.0")
            build_helper._stabilize_sboms(first, "/sandbox/1/worktree/pkg-1.0")
            with zipfile.ZipFile(first) as zf:
                first_sbom = zf.read(self._SBOM)
                record = zf.read(self._RECORD).decode()
                names = zf.namelist()
            os.remove(first)
            second = self._write_wheel(tmp, "/sandbox/2/worktree/pkg-1.0")
            build_helper._stabilize_sboms(second, "/sandbox/2/worktree/pkg-1.0")
            with zipfile.ZipFile(second) as zf:
                second_sbom = zf.read(self._SBOM)
        self.assertEqual(b'{"bom-ref": "path+file:///pkg-1.0#pkg@1.0"}', first_sbom)
        self.assertEqual(first_sbom, second_sbom)
        self.assertEqual(["pkg/__init__.py", self._SBOM, self._RECORD], names)
        digest = base64.urlsafe_b64encode(hashlib.sha256(first_sbom).digest()).rstrip(b"=").decode()
        self.assertIn("{},sha256={},{}\n".format(self._SBOM, digest, len(first_sbom)), record)
        self.assertIn("pkg/__init__.py,sha256=x,0\n", record)

    def test_wheel_without_the_source_root_is_untouched(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            wheel = self._write_wheel(tmp, "/elsewhere/pkg-1.0")
            with open(wheel, "rb") as f:
                before = f.read()
            build_helper._stabilize_sboms(wheel, "/sandbox/worktree/pkg-1.0")
            with open(wheel, "rb") as f:
                self.assertEqual(before, f.read())


class ShortInterpreterTest(unittest.TestCase):
    LONG_EXECUTABLE = "C:/" + "d/" * 130 + "python.exe"

    def _short_interpreter(self, env: dict[str, str], tmpdir: str, executable: str, base_executable: str) -> str:
        return build_helper._short_interpreter(
            env, tmpdir, executable, base_executable, "/venv", ["/venv/site-packages", "", "/lib"]
        )

    def test_short_executable_is_kept(self) -> None:
        env: dict[str, str] = {}
        self.assertEqual(self._short_interpreter(env, "/unused", "C:/py/venv/python.exe", "C:/py/python.exe"), "C:/py/venv/python.exe")
        self.assertEqual(env, {})

    def test_long_executable_is_kept_without_a_shorter_base_interpreter(self) -> None:
        for base_executable in ("", self.LONG_EXECUTABLE, self.LONG_EXECUTABLE + "w"):
            env: dict[str, str] = {}
            self.assertEqual(self._short_interpreter(env, "/unused", self.LONG_EXECUTABLE, base_executable), self.LONG_EXECUTABLE)
            self.assertEqual(env, {})

    def test_long_executable_falls_back_to_the_base_interpreter(self) -> None:
        self.assertGreaterEqual(len(self.LONG_EXECUTABLE), 250)
        with tempfile.TemporaryDirectory() as tmp:
            env = {"PYTHONPATH": "/from/env", "PYTHONNOUSERSITE": "1"}
            result = self._short_interpreter(env, tmp, self.LONG_EXECUTABLE, "C:/py/python.exe")
            self.assertEqual(result, "C:/py/python.exe")
            site_dir = path.join(tmp, ".venv_pth_site")
            self.assertTrue(path.isfile(path.join(site_dir, "usercustomize.py")))
            self.assertEqual(env["PYTHONPATH"], os.pathsep.join([site_dir, "/venv/site-packages", "/lib", "/from/env"]))
            self.assertNotIn("PYTHONNOUSERSITE", env)

    def test_base_interpreter_runs_the_venv_pth_files(self) -> None:
        # PYTHONPATH alone skips .pth files; their code lines must still run,
        # against the venv's sys.prefix and sys.executable.
        import site

        with tempfile.TemporaryDirectory() as tmp:
            prefix = path.join(tmp, "venv")
            site_packages = site.getsitepackages([prefix])[-1]
            makedirs(site_packages)
            with open(path.join(site_packages, "hook.pth"), "w") as f:
                f.write('import os, sys; os.environ["PTH_RAN"] = sys.prefix + "|" + sys.executable\n')
            env = {key: value for key, value in os.environ.items() if key != "PYTHONPATH"}
            env["PYTHONNOUSERSITE"] = "1"
            base_executable = build_helper._short_interpreter(
                env, tmp, self.LONG_EXECUTABLE, getattr(sys, "_base_executable", sys.executable), prefix, []
            )
            out = subprocess.run(
                [base_executable, "-c", "import os, sys; print(os.environ.get('PTH_RAN')); print(sys.prefix)"],
                env=env,
                check=True,
                capture_output=True,
                text=True,
            ).stdout.splitlines()
            self.assertEqual(out[0], prefix + "|" + self.LONG_EXECUTABLE)
            # The base interpreter's own prefix is restored afterwards.
            self.assertNotEqual(out[1], prefix)


class ShortWorktreeTest(unittest.TestCase):
    def test_root_is_short_and_per_output(self) -> None:
        a = build_helper._short_worktree_root("bazel-out/a/pkg.whl")
        self.assertEqual(a, build_helper._short_worktree_root("bazel-out/a/pkg.whl"))
        self.assertNotEqual(a, build_helper._short_worktree_root("bazel-out/b/pkg.whl"))
        self.assertLess(len(a), len(tempfile.gettempdir()) + 20)

    def test_only_whl_install_bin_dirs_are_copied(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = path.join(tmp, "deep", "actual_install.install", "bin")
            other = path.join(tmp, "other", "bin")
            for d in (bin_dir, other):
                makedirs(d)
            _make_executable(bin_dir, "maturin")
            short_root = path.join(tmp, "short")
            env = {"PATH": os.pathsep.join([other, bin_dir, "/usr/bin"])}
            build_helper._shorten_bin_dirs(env, short_root)
            entries = env["PATH"].split(os.pathsep)
            self.assertEqual(entries[0], other)
            self.assertEqual(entries[2], "/usr/bin")
            self.assertTrue(entries[1].startswith(short_root))
            self.assertTrue(path.isfile(path.join(entries[1], "maturin")))

    def test_read_only_tree_is_removed(self) -> None:
        # copytree keeps the read-only modes of Bazel inputs; a tree left
        # behind would make the next copytree into it fail.
        with tempfile.TemporaryDirectory() as tmp:
            root = path.join(tmp, "short")
            bin_dir = path.join(root, "bin", "0")
            makedirs(bin_dir)
            exe = _make_executable(bin_dir, "maturin")
            os.chmod(exe, 0o444)
            os.chmod(bin_dir, 0o555)
            build_helper._remove_tree(root)
            self.assertFalse(path.lexists(root))
            build_helper._remove_tree(root)


if __name__ == "__main__":
    unittest.main()
