"""Defers its import of helper into a function."""


def value() -> str:
    import helper

    return helper.VALUE
