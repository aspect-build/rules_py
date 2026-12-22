"""A config file in the runfiles keeps the rootdir pytest infers from it."""

from pathlib import Path

import pytest


def test_rootdir_is_the_config_dir(request: pytest.FixtureRequest) -> None:
    assert request.config.inipath is not None
    assert request.config.rootpath == request.config.inipath.parent
    assert request.config.rootpath == Path(__file__).parent


def test_deselected() -> None:
    raise AssertionError("--deselect relative to the rootdir did not apply")
