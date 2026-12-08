"""Caller-supplied pytest flags replace the launcher's defaults (#469)."""

import pytest


def test_defaults_are_overridden(pytestconfig: pytest.Config) -> None:
    # `-q` is not stacked on top of the default `--verbose`.
    assert pytestconfig.getoption("verbose") == -1
    # `--lf`/`--ff` need the cacheprovider plugin, which is no longer disabled.
    assert pytestconfig.pluginmanager.has_plugin("cacheprovider")
