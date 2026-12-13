"""Imports its wheel only when called."""


def version() -> str:
    import coverage

    return coverage.__version__
