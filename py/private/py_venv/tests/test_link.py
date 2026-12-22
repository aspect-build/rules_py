#!/usr/bin/env python3

import os
import subprocess
import sys
import tempfile
from pathlib import Path

import link
from link import munge_venv_name

assert munge_venv_name("", ".foo_venv") == ".foo_venv"
assert munge_venv_name("bar", ".foo_venv") == ".bar+foo_venv"
assert munge_venv_name("bar/baz", ".foo_venv") == ".bar+baz+foo_venv"


def _check_link_output(virtual_env: str, runfiles_dir: Path, work_dir: Path, name: str) -> None:
    env = dict(os.environ)
    env.update(
        {
            "RUNFILES_DIR": str(runfiles_dir),
            "BAZEL_WORKSPACE": "_main",
            "BAZEL_TARGET": "//pkg:app.venv_link",
            "BUILD_WORKING_DIRECTORY": str(work_dir),
            "VIRTUAL_ENV": virtual_env,
        }
    )
    result = subprocess.run(
        [sys.executable, "-S", link.__file__, f"--name={name}"],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    expected_venv = work_dir / name / "_main" / "pkg" / ".app.venv"
    assert f"Virtualenv: {expected_venv}" in result.stdout, result.stdout
    assert (work_dir / name).is_symlink()


with tempfile.TemporaryDirectory() as tmpdir:
    tmp = Path(tmpdir)
    runfiles = tmp / "app.venv_link.runfiles"
    venv = runfiles / "_main" / "pkg" / ".app.venv"
    venv.mkdir(parents=True)
    work = tmp / "work"
    work.mkdir()

    _check_link_output("pkg/.app.venv", runfiles, work, "rel.venv")
    _check_link_output(str(venv), runfiles, work, "abs.venv")

    runfiles_alias = tmp / "alias.runfiles"
    runfiles_alias.symlink_to(runfiles, target_is_directory=True)
    _check_link_output(str(venv.resolve()), runfiles_alias, work, "alias.venv")
