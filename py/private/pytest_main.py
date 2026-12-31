# -*- mode: python -*-
# Copyright 2022 Aspect Build Systems, Inc. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import importlib
import sys
import os

import rules_py_launcher_env as launcher_env

launcher_env.set_test_tmpdir()

try:
    import pytest
except ModuleNotFoundError as e:
    print("ERROR: pytest must be included in the deps of the py_pytest_main or py_test target")
    raise e

from pytest_shard import ShardPlugin

# Short options in pytest that consume the next argument (or the remainder of
# their own token when attached, e.g. `-kverbose`). Used to avoid mistaking a
# flag's value for a verbosity or cacheprovider flag.
_VALUE_SHORT_FLAGS = frozenset({"-k", "-m", "-o", "-p", "-r", "-c", "-W"})

# Short boolean/count options in pytest that can be bundled before `-v`/`-q`
# (e.g. `-xq`, `-sv`). Any other letter starts a value-taking option.
_BOOL_SHORT_OPTS = frozenset({"s", "x", "l", "h", "V"})

# Flags registered by pytest's `cacheprovider` and `stepwise` plugins that
# require `cacheprovider` to stay loaded.
_CACHEPROVIDER_EXACT_FLAGS = frozenset({
    "--lf",
    "--last-failed",
    "--ff",
    "--failed-first",
    "--nf",
    "--new-first",
    "--cache-clear",
    "--sw",
    "--stepwise",
    "--sw-skip",
    "--stepwise-skip",
    "--sw-reset",
    "--stepwise-reset",
})

_CACHEPROVIDER_VALUE_FLAGS = (
    "--cache-show",
    "--lfnf",
    "--last-failed-no-failures",
)


def _has_verbosity_flag(caller_args: list[str]) -> bool:
    i = 0
    while i < len(caller_args):
        arg = caller_args[i]
        if arg == "--":
            break
        if arg in _VALUE_SHORT_FLAGS:
            i += 2
            continue
        if arg in ("--verbose", "--quiet", "--verbosity") or arg.startswith("--verbosity="):
            return True
        if arg.startswith("-") and not arg.startswith("--") and len(arg) > 1:
            for ch in arg[1:]:
                if ch in ("v", "q"):
                    return True
                if ch not in _BOOL_SHORT_OPTS:
                    break
        i += 1
    return False


def _needs_cacheprovider(caller_args: list[str]) -> bool:
    i = 0
    while i < len(caller_args):
        arg = caller_args[i]
        if arg == "--":
            break
        if arg == "-p":
            if i + 1 < len(caller_args) and caller_args[i + 1] == "cacheprovider":
                return True
            i += 2
            continue
        if arg == "-pcacheprovider":
            return True
        if arg in _VALUE_SHORT_FLAGS:
            i += 2
            continue
        if arg in _CACHEPROVIDER_EXACT_FLAGS:
            return True
        if any(arg == flag or arg.startswith(flag + "=") for flag in _CACHEPROVIDER_VALUE_FLAGS):
            return True
        i += 1
    return False


# Files pytest's config search checks in each directory, in its order.
_PYTEST_CONFIG_FILES = (
    "pytest.toml",
    ".pytest.toml",
    "pytest.ini",
    ".pytest.ini",
    "pyproject.toml",
    "tox.ini",
    "setup.cfg",
)


def _is_pytest_config(path: str) -> bool:
    name = os.path.basename(path)
    if name in ("pytest.toml", ".pytest.toml", "pytest.ini", ".pytest.ini"):
        return True
    try:
        if name == "pyproject.toml":
            toml_parser = importlib.import_module("tomllib" if sys.version_info >= (3, 11) else "tomli")
            with open(path, "rb") as f:
                return "pytest" in toml_parser.load(f).get("tool", {})
        import iniconfig

        section = "pytest" if name == "tox.ini" else "tool:pytest"
        return section in iniconfig.IniConfig(path).sections
    except Exception:
        # pytest reports an unreadable config file itself.
        return False


def _config_in_runfiles(paths: list[str], runfiles_root: str) -> bool:
    """Whether pytest's upward config search from `paths` stops inside `runfiles_root`."""
    try:
        start = os.path.commonpath([p if os.path.isdir(p) else os.path.dirname(p) for p in paths])
        if os.path.commonpath([start, runfiles_root]) != runfiles_root:
            return False
    except ValueError:
        # Paths on different drives.
        return False
    current = start
    while True:
        for name in _PYTEST_CONFIG_FILES:
            candidate = os.path.join(current, name)
            if os.path.isfile(candidate) and _is_pytest_config(candidate):
                return True
        if current == runfiles_root:
            return False
        current = os.path.dirname(current)


class _SkippedModules:
    """Tells whether every module skipped itself, so there was no test to collect."""

    def __init__(self) -> None:
        self._skipped = False
        self._other = False

    # Quoted, since pytest before 7 doesn't export the name.
    def pytest_collectreport(self, report: "pytest.CollectReport") -> None:
        if report.skipped:
            self._skipped = True
        elif not report.result:
            # A module without tests.
            self._other = True

    # Called before -k, -m, --deselect and sharding drop tests.
    def pytest_itemcollected(self) -> None:
        self._other = True

    def skipped_all(self) -> bool:
        return self._skipped and not self._other


class _IgnoredFiles:
    """Applies collect_ignore, --ignore and pytest_ignore_collect to the test files.

    pytest only ignores files that it finds itself, but ours are passed by name.
    """

    @pytest.hookimpl(tryfirst=True)
    def pytest_make_collect_report(self, collector: pytest.Collector) -> "pytest.CollectReport | None":
        # Collector.path and the collection_path argument are new in pytest 7.
        if not isinstance(collector, pytest.Module) or not hasattr(collector, "path"):
            return None
        if not collector.ihook.pytest_ignore_collect(collection_path=collector.path, config=collector.config):
            return None
        reason = "Skipped: ignored by the pytest configuration"
        return pytest.CollectReport(collector.nodeid, "skipped", (str(collector.path), 1, reason), [])


def main() -> int:
    # Resolve the explicit test files from the .pytest_paths file written by the
    # pytest_paths rule before any chdir: the file and the paths it lists are
    # relative to the runfiles root, which is CWD at startup. Passing the files
    # (not their directory) scopes collection to this target's own srcs — a
    # workspace-root source would otherwise leave pytest to recurse the whole
    # runfiles tree.
    runfiles_root = os.getcwd()
    test_paths: list[str] = []
    target_name = os.environ.get("BAZEL_TARGET_NAME", "")
    target = os.environ.get("BAZEL_TARGET", "")
    if target:
        # BAZEL_TARGET is "//pkg:name" in the main repository and
        # "<canonical repo>//pkg:name" elsewhere. CWD is the main repository's
        # runfiles directory, so another repository's package lives at
        # ../<canonical repo>/<pkg>.
        repo, _, label = target.partition("//")
        package = label.split(":")[0]
        if repo:
            package = os.path.join("..", repo.lstrip("@"), package)
        paths_file = os.path.join(package, target_name + ".pytest_paths")
        if os.path.isfile(paths_file):
            with open(paths_file) as f:
                for line in f:
                    p = line.strip()
                    if p and os.path.exists(p):
                        test_paths.append(os.path.abspath(p))

    # This statement will be replaced if the user provides a chdir path
    _ = 0  # no-op

    # After the chdir so coverage discovers its config from the chdir target.
    cov = launcher_env.start_coverage(runfiles_root)

    os.environ["ENV"] = "testing"

    skipped_modules = _SkippedModules()
    plugins: list[object] = [skipped_modules, _IgnoredFiles()]
    args: list[str] = []

    # Apply each default only when the caller has not passed a flag that
    # controls it (#469), so unrelated flags (e.g. `-x`, `-k`, `-s`, `-o`)
    # preserve both defaults while `-q`/`-v`/`--verbosity` can override
    # verbosity and `--lf`/`--ff`/`-p cacheprovider` can re-enable the cache.
    # This list will be replaced if the user provides args to bake in
    user_args: list[str] = []
    cli_args = sys.argv[1:]
    caller_args = user_args + cli_args
    if not _has_verbosity_flag(caller_args):
        args.append("--verbose")
    if not _needs_cacheprovider(caller_args):
        # Avoid loading of the plugin "cacheprovider".
        args.extend(["-p", "no:cacheprovider"])

    # Root pytest in the runfiles tree. Otherwise a config file found above
    # it (e.g. a symlinked repo-root pyproject.toml) can pull the rootdir up
    # to the execroot, where pytest walks into local-spawn-runner.* temp
    # files and fails with FileNotFoundError on Windows. A config file the
    # target ships in its runfiles already keeps the rootdir inside the tree,
    # and its relative paths (testpaths, --deselect) assume its own directory.
    if not _config_in_runfiles(test_paths or [os.getcwd()], runfiles_root):
        args.append(f"--rootdir={runfiles_root}")

    # Ignore the legacy external/ symlink tree that Bazel may create
    # in WORKSPACE mode or as a compat shim under bzlmod.
    if os.path.isdir("external"):
        args.extend(["--ignore", "external"])

    junit_xml_out = os.environ.get("XML_OUTPUT_FILE")
    if junit_xml_out is not None:
        args.append(f"--junitxml={junit_xml_out}")

        suite_name = os.environ.get("BAZEL_TARGET")
        if suite_name:
            args.extend(["-o", f"junit_suite_name={suite_name}"])

    shard = launcher_env.shard_info()
    if shard is not None:
        shard_index, total_shards = shard
        args.extend([
            f"--shard-id={shard_index}",
            f"--num-shards={total_shards}",
        ])
        launcher_env.advertise_sharding()
        plugins.append(ShardPlugin())

    test_filter = os.environ.get("TESTBRIDGE_TEST_ONLY")
    if test_filter is not None:
        args.append(f"-k={test_filter}")

    if len(user_args) > 0:
        args.extend(user_args)

    if len(cli_args) > 0:
        args.extend(cli_args)

    # Pass the test files as positional args so pytest collects only this
    # target's own srcs instead of autodiscovering from CWD. Absolute so they
    # stay valid even if the user baked in a chdir.
    args.extend(test_paths)

    exit_code = pytest.main(args, plugins=plugins)

    # A test that skips itself passes, so a module that does must too.
    if exit_code == pytest.ExitCode.NO_TESTS_COLLECTED and skipped_modules.skipped_all():
        exit_code = pytest.ExitCode.OK

    if exit_code != 0:
        print("Pytest exit code: " + str(exit_code), file=sys.stderr)
        print("Ran pytest.main with " + str(args), file=sys.stderr)
    elif cov:
        launcher_env.write_lcov(cov)

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
