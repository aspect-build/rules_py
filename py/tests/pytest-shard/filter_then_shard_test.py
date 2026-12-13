import pytest


@pytest.mark.parametrize(
    "name",
    ["keep0", "keep1", "keep2", "drop0", "drop3", "drop11"],
)
def test_case(name: str) -> None:
    assert name.startswith("keep")
