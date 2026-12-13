"""Cache-dependent flags enable `cacheprovider` while keeping `--verbose` (#469)."""

import os
from pathlib import Path

import pytest


def test_cacheprovider_keeps_verbose_default(pytestconfig: pytest.Config) -> None:
    assert pytestconfig.getoption("verbose") == 1
    assert pytestconfig.pluginmanager.has_plugin("cacheprovider")
    assert pytestconfig.cache is not None
    cache_dir = pytestconfig.cache.mkdir("pytest_args_test")
    assert Path(os.environ["TEST_TMPDIR"]).resolve() in cache_dir.resolve().parents
