"""Reaches the test only through the lazy_deps of x."""

import iniconfig


def value() -> str:
    return "y" if iniconfig.IniConfig else ""
