"""Imports b only inside a function, which closes the cycle a <-> b."""


def leaf() -> str:
    return "a"


def value() -> str:
    from runtime import b

    return "a" + b.leaf()
