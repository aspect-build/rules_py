"""Caller-supplied pytest flags replace the launcher's defaults (#469)."""

import os
from pathlib import Path

import pytest


def test_defaults_are_overridden(pytestconfig: pytest.Config) -> None:
    # `-q` is not stacked on top of the default `--verbose`.
    assert pytestconfig.getoption("verbose") == -1
    # `--lf`/`--ff` need the cacheprovider plugin, which is no longer disabled.
    assert pytestconfig.pluginmanager.has_plugin("cacheprovider")
    # The BUILD file points the cache at the test's own tmpdir, so nothing is
    # left behind in the runfiles tree.
    assert pytestconfig.cache is not None
    cache_dir = pytestconfig.cache.mkdir("pytest_args_test")
    assert Path(os.environ["TEST_TMPDIR"]).resolve() in cache_dir.resolve().parents
