"""Imports `b` only when called, as a lazy import does."""


def ping() -> str:
    import b

    return b.pong()
