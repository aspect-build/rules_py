"""Imports a and c only inside a function."""


def leaf() -> str:
    return "b"


def value() -> str:
    from runtime import a, c

    return "b" + a.leaf() + c.value()
