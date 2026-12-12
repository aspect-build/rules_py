"""Reached only through the lazy imports of b; brings a wheel with it."""

import coverage


def value() -> str:
    assert coverage.__version__
    return "c"
