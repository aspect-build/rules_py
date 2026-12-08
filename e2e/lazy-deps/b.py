"""Module b."""

from types import ModuleType


def use_a() -> ModuleType:
    import a

    return a


def use_c() -> ModuleType:
    import c

    return c
