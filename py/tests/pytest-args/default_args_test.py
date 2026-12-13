"""With no pytest flags from the caller, the launcher's defaults apply (#469)."""

import pytest


def test_defaults(pytestconfig: pytest.Config) -> None:
    assert pytestconfig.getoption("verbose") == 1
    assert not pytestconfig.pluginmanager.has_plugin("cacheprovider")
