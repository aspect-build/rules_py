"""Unit tests for build_helper's pure helpers.

These exist because build_helper.py is import-safe: the CLI body lives
under main(), so the module's functions can be exercised directly. The
import at the top of this file is itself the regression test for that
guard — before it, importing the module ran the build.
"""

import base64
import hashlib
import os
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
        for deployment, expected_major in (("11.0", 20), ("12.5", 21), ("15.0", 24), ("26.0", 25)):
            release = build_helper._darwin_kernel_release(deployment)
            self.assertEqual(expected_major, int(release.split(".")[0]))

    def test_unknown_falls_back(self) -> None:
        self.assertEqual("20.0.0", build_helper._darwin_kernel_release(None))
        self.assertEqual("20.0.0", build_helper._darwin_kernel_release("bogus"))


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
    """Runs the generated rustc wrapper around an argv-echoing fake rustc."""

    def _fake_rustc(self, tmp: str) -> str:
        rustc = path.join(tmp, "tc", "bin", "rustc")
        makedirs(path.dirname(rustc))
        with open(rustc, "w") as f:
            f.write('#!/bin/sh\nprintf \'%s\\n\' "$@"\n')
        os.chmod(rustc, 0o755)
        return rustc

    def test_target_crates_get_sysroot_and_one_codegen_unit(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", "aarch64-unknown-linux-gnu")
        argv = _run_wrapper(wrapper, ["--crate-name", "ext", "--target", "aarch64-unknown-linux-gnu"])
        self.assertEqual(["--sysroot", "/tc/sysroot"], argv[:2])
        self.assertIn("codegen-units=1", argv)
        self.assertEqual(["--crate-name", "ext", "--target", "aarch64-unknown-linux-gnu"], argv[-4:], "cargo's own arguments come last, untouched")

    def test_exec_platform_crates_keep_cargo_codegen(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", "aarch64-unknown-linux-gnu")
        argv = _run_wrapper(wrapper, ["--crate-name", "build_script_build"])
        self.assertNotIn("codegen-units=1", argv, "build scripts and proc-macros never reach the wheel")

    def test_native_build_treats_every_crate_as_target(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", None)
        argv = _run_wrapper(wrapper, ["--crate-name", "ext"])
        self.assertIn("codegen-units=1", argv)

    _TARGET = "aarch64-unknown-linux-gnu"
    _CRATE = ["--crate-name", "ext", "--crate-type", "cdylib", "--cfg", 'feature="fast"', "--cfg", "abi3"]
    _PKG = {"CARGO_PKG_NAME": "ext", "CARGO_PKG_VERSION": "1.2.3"}

    def _metadata(self, argv: list[str]) -> str:
        values = [argv[i + 1] for i, a in enumerate(argv) if a == "-C" and argv[i + 1].startswith("metadata=")]
        self.assertEqual(1, len(values), argv)
        return values[0][len("metadata="):]

    def test_target_crate_symbol_hash_is_host_independent(self) -> None:
        # Same toolchain, same crate, built from two sandboxes with different
        # cargo hashes: the mangled-symbol hash must agree.
        digests = []
        for cargo_hash in ("deadbeefcafef00d", "0123456789abcdef"):
            tmp = tempfile.mkdtemp()
            wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", self._TARGET)
            argv = _run_wrapper(
                wrapper,
                self._CRATE + ["-C", "metadata=" + cargo_hash, "-C", "extra-filename=-" + cargo_hash, "--target", self._TARGET],
                env=self._PKG,
            )
            digests.append(self._metadata(argv))
            self.assertIn("extra-filename=-" + cargo_hash, argv, "cargo's artifact names are left alone")
        self.assertEqual(digests[0], digests[1])
        self.assertRegex(digests[0], r"^[0-9a-f]{16}$")

    def test_symbol_hash_separates_crate_identities(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", self._TARGET)
        base = self._CRATE + ["-C", "metadata=aaaa", "--target", self._TARGET]
        same = self._metadata(_run_wrapper(wrapper, base, env=self._PKG))
        other_version = self._metadata(_run_wrapper(wrapper, base, env={**self._PKG, "CARGO_PKG_VERSION": "2.0.0"}))
        other_features = self._metadata(_run_wrapper(wrapper, base + ["--cfg", 'feature="extra"'], env=self._PKG))
        reordered = self._metadata(_run_wrapper(wrapper, ["--cfg", "abi3", "--cfg", 'feature="fast"', "--crate-type", "cdylib", "--crate-name", "ext", "-C", "metadata=bbbb", "--target", self._TARGET], env=self._PKG))
        self.assertNotEqual(same, other_version, "two versions of one package must not share symbol hashes")
        self.assertNotEqual(same, other_features)
        self.assertEqual(same, reordered, "argument order is cargo's business, not identity")

    def test_symbol_hash_includes_the_crate_manifest(self) -> None:
        # Two checkouts of the same crate with the same name and version but a
        # patched manifest are distinct units; cargo's own metadata would not
        # notice either (it is source-blind).
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", self._TARGET)
        fork_a = tempfile.mkdtemp()
        fork_b = tempfile.mkdtemp()
        with open(path.join(fork_a, "Cargo.toml"), "w") as f:
            f.write("[package]\nname = \"ext\"\nversion = \"1.2.3\"\n")
        with open(path.join(fork_b, "Cargo.toml"), "w") as f:
            f.write("[package]\nname = \"ext\"\nversion = \"1.2.3\"\n[dependencies]\ncfg-if = \"1.0.0\"\n")
        args = self._CRATE + ["-C", "metadata=aaaa", "--target", self._TARGET]
        a = self._metadata(_run_wrapper(wrapper, args, env={**self._PKG, "CARGO_MANIFEST_DIR": fork_a}))
        b = self._metadata(_run_wrapper(wrapper, args, env={**self._PKG, "CARGO_MANIFEST_DIR": fork_b}))
        again = self._metadata(_run_wrapper(wrapper, args, env={**self._PKG, "CARGO_MANIFEST_DIR": fork_a}))
        self.assertNotEqual(a, b, "a patched manifest is a different unit")
        self.assertEqual(a, again)

    def test_symbol_hash_tracks_the_toolchain(self) -> None:
        tmp_a, tmp_b = tempfile.mkdtemp(), tempfile.mkdtemp()
        rustc_b = self._fake_rustc(tmp_b)
        with open(rustc_b, "w") as f:
            f.write('#!/bin/sh\nif [ "$1" = --version ]; then echo "rustc 1.91.0 (other)"; exit 0; fi\nprintf \'%s\\n\' "$@"\n')
        args = self._CRATE + ["-C", "metadata=aaaa", "--target", self._TARGET]
        a = self._metadata(_run_wrapper(build_helper._write_rustc_wrapper(tmp_a, self._fake_rustc(tmp_a), "/s", self._TARGET), args, env=self._PKG))
        b = self._metadata(_run_wrapper(build_helper._write_rustc_wrapper(tmp_b, rustc_b, "/s", self._TARGET), args, env=self._PKG))
        self.assertNotEqual(a, b, "a toolchain upgrade must change the hashes")

    def test_profile_separates_the_two_native_compilations_of_one_crate(self) -> None:
        # A native build compiles a crate once for a proc-macro (build-override
        # profile) and once as a normal dependency when the profiles differ;
        # the two must not share a stable crate id. Paths in codegen options
        # are per sandbox and must not take part.
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", None)
        base = ["--crate-name", "proc_macro2", "--crate-type", "lib", "-C", "metadata=aaaa"]
        env = {"CARGO_PKG_NAME": "proc-macro2", "CARGO_PKG_VERSION": "1.0.90"}
        normal = self._metadata(_run_wrapper(wrapper, base + ["-C", "opt-level=3", "-C", "linker=" + tmp + "/cc"], env=env))
        override = self._metadata(_run_wrapper(wrapper, base + ["-C", "opt-level=0", "-C", "linker=" + tmp + "/cc"], env=env))
        other_linker = self._metadata(_run_wrapper(wrapper, base + ["-C", "opt-level=3", "-C", "linker=/elsewhere/cc"], env=env))
        joined = self._metadata(_run_wrapper(wrapper, base + ["-Copt-level=3", "--codegen", "linker=/x"], env=env))
        self.assertNotEqual(normal, override)
        self.assertEqual(normal, other_linker)
        self.assertEqual(normal, joined, "both spellings of a codegen option are one identity")

    def test_exec_platform_crates_keep_cargo_metadata(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", self._TARGET)
        argv = _run_wrapper(wrapper, ["--crate-name", "build_script_build", "-C", "metadata=cafe"], env=self._PKG)
        self.assertEqual("cafe", self._metadata(argv))

    def test_joined_metadata_spelling(self) -> None:
        tmp = tempfile.mkdtemp()
        wrapper = build_helper._write_rustc_wrapper(tmp, self._fake_rustc(tmp), "/tc/sysroot", None)
        argv = _run_wrapper(wrapper, ["--crate-name", "ext", "-Cmetadata=cafe"], env=self._PKG)
        joined = [a for a in argv if a.startswith("-Cmetadata=")]
        self.assertEqual(1, len(joined))
        self.assertNotEqual("-Cmetadata=cafe", joined[0])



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
        self.assertIn('"--sysroot", \'/tc/sysroot\'', content)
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


if __name__ == "__main__":
    unittest.main()
