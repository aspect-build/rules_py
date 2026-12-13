"""pytest must be rooted in the runfiles tree the launcher started in."""

import os
from pathlib import Path

import pytest


def test_rootdir_is_the_runfiles_root(request: pytest.FixtureRequest) -> None:
    assert Path(request.config.rootpath).resolve() == Path(os.getcwd()).resolve()
