"""A config file or conftest.py above the runfiles tree must not reach pytest."""

import os
import subprocess
import sys
from pathlib import Path

import pytest


@pytest.mark.parametrize(
    ("name", "content"),
    [
        ("pyproject.toml", '[tool.pytest.ini_options]\naddopts = "--not-an-option"\n'),
        ("pyproject.toml", '[project]\nname = "above"\n'),
        # pytest reports an error for each of these.
        ("pyproject.toml", "[tool.pytest\n"),
        ("tox.ini", "[testenv]\ndeps = a\ndeps = b\n"),
        ("setup.cfg", "[pytest]\naddopts = -v\n"),
    ],
    ids=["options", "no_options", "malformed_toml", "duplicate_key", "pytest_section_in_setup_cfg"],
)
def test_files_above_the_runfiles_are_not_read(tmp_path: Path, name: str, content: str) -> None:
    (tmp_path / name).write_text(content)
    (tmp_path / "conftest.py").write_text('raise RuntimeError("read a conftest.py above the runfiles")\n')
    package = tmp_path / "target.runfiles" / "_main" / "pkg"
    package.mkdir(parents=True)
    (package / "inner_test.py").write_text("def test_inner() -> None:\n    pass\n")

    _run_pytest_main(package.parent)


def test_pyproject_in_the_runfiles_limits_conftest_files(tmp_path: Path) -> None:
    """Without a config file, pytest 8.1 and newer read no conftest.py above the nearest pyproject.toml."""
    package = tmp_path / "target.runfiles" / "_main" / "pkg"
    package.mkdir(parents=True)
    (package.parent / "conftest.py").write_text('raise RuntimeError("read a conftest.py above pyproject.toml")\n')
    (package / "pyproject.toml").write_text('[project]\nname = "pkg"\n')
    (package / "inner_test.py").write_text("def test_inner() -> None:\n    pass\n")
    (package / "inner.pytest_paths").write_text("pkg/inner_test.py\n")

    _run_pytest_main(package.parent, BAZEL_TARGET="//pkg:inner", BAZEL_TARGET_NAME="inner")


def _run_pytest_main(runfiles_root: Path, **env: str) -> None:
    main = sys.modules["__main__"].__file__
    assert main is not None
    result = subprocess.run(
        [sys.executable, main],
        cwd=runfiles_root,
        env={
            # Python doesn't start on Windows without SYSTEMROOT.
            **{name: os.environ[name] for name in ("PATH", "SYSTEMROOT") if name in os.environ},
            "PYTHONPATH": os.pathsep.join(sys.path),
            **env,
        },
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )

    assert result.returncode == 0, result.stdout
