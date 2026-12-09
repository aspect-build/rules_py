"""Verbosity flags drop `--verbose` while keeping `cacheprovider` disabled (#469)."""

import pytest


def test_quiet_keeps_cacheprovider_disabled(pytestconfig: pytest.Config) -> None:
    assert pytestconfig.getoption("verbose") == -1
    assert not pytestconfig.pluginmanager.has_plugin("cacheprovider")
