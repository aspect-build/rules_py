"""Imports y only inside a function, so y is a lazy dependency."""


def value() -> str:
    from lzy import y

    return "x" + y.value()
