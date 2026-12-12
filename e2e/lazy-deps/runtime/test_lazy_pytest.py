"""The deferred imports of the cycle resolve under pytest."""

from runtime import a, b


def test_cycle() -> None:
    assert a.value() == "ab"
    assert b.value() == "bac"
