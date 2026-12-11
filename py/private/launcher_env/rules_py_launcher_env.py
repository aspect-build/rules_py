# -*- mode: python -*-
"""Bazel test-environment setup shared by the generated test launchers.

Both pytest_main.py and unittest_main.py import this before anything else
resolves the environment they set up, so the two drivers cannot drift apart.
"""

import atexit
import hashlib
import os
import stat
import sys
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from coverage import Coverage

# Maps resolved source paths back to manifest entries: coveragepy follows
# symlinks (coveragepy#963) and writes paths under its start directory
# relative to it, while Bazel wants the manifest spelling in the LCOV.
_absfile_mapping: dict[str, str] = {}

_DEFAULT_DATA_FILE = ".coverage"

_PROCESS_CONFIG_ENV = "COVERAGE_PROCESS_CONFIG"


def _alias_dir() -> str | None:
    """A short directory to hold temp dir aliases, or None if this host won't
    give us one only we can write to.

    Traversable by others (0711) so a test that drops privileges can still
    reach its own TMPDIR; planting an alias needs write, which they lack.
    """
    path = "/tmp/rpy-%d" % os.getuid()
    try:
        os.mkdir(path, 0o711)
        return path
    except FileExistsError:
        pass
    except OSError:
        return None
    # Only reuse an existing entry nobody else can write to; otherwise the
    # aliases inside it are attacker-controlled.
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        return None
    return path if not stat.S_IMODE(st.st_mode) & 0o022 else None


def _unlink_alias(path: str, owner_pid: int) -> None:
    # A fork inherits atexit callbacks, so a child exiting normally would take
    # away the TMPDIR its parent is still using.
    if os.getpid() != owner_pid:
        return
    try:
        os.unlink(path)
    except OSError:
        pass


def _short_tmpdir(real: str) -> str:
    """A short alias for `real`, or `real` itself if none can be made."""
    if os.name != "posix":
        return real
    directory = _alias_dir()
    if directory is None:
        return real
    # Named for the target, not the invocation: a run killed before its exit
    # hook leaves one entry, which its next run reuses instead of adding another.
    # fsencode, not encode: a path holding non-UTF-8 bytes reaches us as
    # surrogate escapes, which UTF-8 refuses to encode.
    link = os.path.join(directory, hashlib.sha256(os.fsencode(real)).hexdigest()[:16])
    try:
        os.symlink(real, link)
    except FileExistsError:
        # Left by another run of this target; reuse without taking ownership.
        # A still-live creator exiting first takes the alias with it.
        try:
            return link if os.readlink(link) == real else real
        except OSError:
            return real
    except OSError:
        return real
    atexit.register(_unlink_alias, link, os.getpid())
    return link


def set_test_tmpdir() -> None:
    """Point the temp dir env vars at Bazel's per-test TEST_TMPDIR.

    Call before anything resolves a temp dir: `tempfile.gettempdir()` caches
    process-wide.

    Temp files then land in the test's private, writable temp directory instead
    of the system one, which is non-hermetic (leaks across parallel tests and
    runs) and unwritable-for-exec on remote-execution workers that mount /tmp
    `noexec` — a test that writes an executable helper into pytest's `tmp_path`
    and runs it gets EACCES. TMP/TEMP are set too so `tempfile` resolves
    consistently on Windows.

    TEST_TMPDIR is itself too deep to hold an AF_UNIX socket, whose address is
    capped at 104 bytes of sun_path (issues/1387) — `multiprocessing`'s spawn
    Manager binds one and dies with "AF_UNIX path too long". bind() measures the
    string it is handed, not the resolved path, so TMPDIR gets a short symlink
    and the files still land in TEST_TMPDIR.
    """
    if "TEST_TMPDIR" not in os.environ:
        return

    tmpdir = _short_tmpdir(os.path.abspath(os.environ["TEST_TMPDIR"]))
    for var in ("TMPDIR", "TMP", "TEMP"):
        os.environ[var] = tmpdir


def shard_info() -> tuple[int, int] | None:
    """https://bazel.build/reference/test-encyclopedia#initial-conditions"""
    index = os.environ.get("TEST_SHARD_INDEX")
    total = os.environ.get("TEST_TOTAL_SHARDS")
    if not (index and total and int(total) > 1):
        return None
    return int(index), int(total)


def advertise_sharding() -> None:
    """Call before any early return, else Bazel masks the real error with 'the
    test runner did not advertise support for test sharding'."""
    status = os.environ.get("TEST_SHARD_STATUS_FILE")
    if status and shard_info():
        Path(status).touch()


def _max_env_string_size() -> int:
    """Size of the longest `NAME=value` string a process can be started with.

    Past it, starting any child fails while the variable is set: execve
    returns E2BIG on Linux, and Windows rejects the variable.
    """
    if sys.platform == "win32":
        return 32767
    try:
        page_size = os.sysconf("SC_PAGE_SIZE")
    except (AttributeError, OSError, ValueError):
        page_size = 4096
    # Linux's MAX_ARG_STRLEN, which counts the terminating NUL.
    return 32 * page_size


def start_coverage(runfiles_root: str = os.curdir) -> "Coverage | None":
    """Start a coverage session over the files Bazel asked to instrument.

    Bazel sets COVERAGE_MANIFEST for a target carrying InstrumentedFilesInfo
    (https://bazel.build/rules/lib/providers/InstrumentedFilesInfo); its lines
    are the files that matched --instrumentation_filter, relative to
    `runfiles_root`, as is a relative COVERAGE_RCFILE. Otherwise coverage
    config is discovered from the CWD. Returns None when coverage is not
    enabled, the manifest is empty, or the `coverage` package is not a
    dependency.
    """
    global _absfile_mapping

    if "COVERAGE_MANIFEST" not in os.environ:
        return None
    try:
        import coverage
        import coverage.exceptions
        import coverage.files
    except ModuleNotFoundError as e:
        print("WARNING: python coverage setup failed. Do you need to include the 'coverage' package as a dependency of the test target?", e)
        return None

    with open(os.environ["COVERAGE_MANIFEST"], "r") as mf:
        manifest_entries = [line for line in mf.read().splitlines() if line.strip()]
    # An empty manifest means Bazel asked us to instrument nothing. Do not
    # start coverage then: coverage.py treats an empty `include` as "no
    # filter" and traces every imported module, which can push a test with
    # a heavy import graph past its timeout for no coverage data at all.
    if not manifest_entries:
        return None
    _absfile_mapping = {
        coverage.files.abs_file(os.path.join(runfiles_root, mfe)): mfe
        for mfe in manifest_entries
    }

    # Include patterns must be absolute: coveragepy matches relative patterns
    # against the CWD, so a test with `chdir` set would match nothing.
    # Empty source options keep user config from overriding `include`.
    rcfile = os.environ.get("COVERAGE_RCFILE")
    # One data file per process, for write_lcov to combine.
    cov = coverage.Coverage(
        config_file=os.path.join(runfiles_root, rcfile) if rcfile else True,
        data_suffix=True,
        include=list(_absfile_mapping.keys()),
        source=[],
        source_pkgs=[],
    )
    try:
        cov.set_option("run:source_dirs", [])
    except coverage.exceptions.ConfigError:
        pass  # coverage < 7.8 has no source_dirs
    # The CWD is the runfiles tree, which unsandboxed shards and reruns share:
    # combining there would take in data files that are not this run's.
    if cov.get_option("run:data_file") == _DEFAULT_DATA_FILE and "TEST_TMPDIR" in os.environ:
        cov.set_option("run:data_file", os.path.join(os.path.abspath(os.environ["TEST_TMPDIR"]), _DEFAULT_DATA_FILE))
    cov.start()
    # The .pth file that coverage >= 7.13 installs starts coverage in every
    # Python subprocess that inherits this (xdist workers, subprocess.run).
    serialize = getattr(cov.config, "serialize", None)  # coverage >= 7.10.3
    if serialize is not None:
        process_config = serialize()
        # The config holds every `include` path, so it grows with the manifest.
        if len(_PROCESS_CONFIG_ENV) + len(process_config) + 2 <= _max_env_string_size():
            os.environ[_PROCESS_CONFIG_ENV] = process_config
        else:
            print(
                "WARNING: not measuring coverage of Python subprocesses: the coverage "
                "config for %d instrumented files is too large for an environment variable."
                % len(manifest_entries),
                file=sys.stderr,
            )
    return cov


def write_lcov(cov: "Coverage") -> None:
    """Stop `cov` and write Bazel's LCOV output file.

    https://bazel.build/configure/coverage
    """
    import coverage.exceptions
    import coverage.files

    cov.stop()
    cov.save()
    cov.combine()
    if os.getenv("LCOV_MERGER") and os.getenv("COVERAGE_DIR"):
        # Under `bazel coverage`, Bazel's LCOV merger combines the *.dat files
        # in COVERAGE_DIR into COVERAGE_OUTPUT_FILE after the test, so this
        # report is merged with, not replaced by, native code coverage.
        output_file = os.path.join(os.environ["COVERAGE_DIR"], "pylcov.dat")
    else:
        output_file = os.getenv("COVERAGE_OUTPUT_FILE")
    assert output_file is not None

    unfixed = output_file + ".tmp"
    try:
        cov.lcov_report(outfile=unfixed)
    except coverage.exceptions.NoDataError as e:
        # An empty report must not fail an otherwise passing test.
        print("WARNING: no python coverage data collected:", e, file=sys.stderr)
        open(output_file, "w").close()
        return

    with open(unfixed, "r") as src, open(output_file, "w") as dst:
        for line in src:
            # Relative SF: paths are relative to the directory coverage started
            # in, not the current one, which a test may have changed since.
            if line.startswith("SF:"):
                sourcefile = os.path.join(coverage.files.relative_directory(), line[3:].rstrip())
                mapped = _absfile_mapping.get(coverage.files.abs_file(sourcefile))
                if mapped is not None:
                    dst.write("SF:%s\n" % mapped)
                    continue
            # Drop the 'end line number' field Bazel rejects (bazel#25118).
            if line.startswith("FN:"):
                parts = line[3:].split(",")
                if len(parts) == 3:
                    dst.write("FN:%s,%s" % (parts[0], parts[2]))
                    continue
            dst.write(line)
    os.unlink(unfixed)
