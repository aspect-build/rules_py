"""Module a."""

from types import ModuleType


def use_b() -> ModuleType:
    import b

    return b


def use_c() -> ModuleType:
    import c

    return c
