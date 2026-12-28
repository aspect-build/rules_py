import pytest

pytest.importorskip("module_that_does_not_exist")


def test_not_collected() -> None:
    raise AssertionError("the module is skipped")
