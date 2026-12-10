"""At run time x imports, and y / y_stub, reached only through type_deps, are absent."""

import importlib.util
from typing import TYPE_CHECKING
import unittest

from typeonly.x import X

if TYPE_CHECKING:
    from typeonly.y import Y
    from y_stub import StubTag


def _pair_with_y(x: X, y: "Y | None") -> "tuple[X, Y | None]":
    return x.pair(y)


def _describe_tag(tag: "StubTag | None") -> str:
    return tag.label if tag is not None else "none"


class TypeOnlyTest(unittest.TestCase):
    def test_x_runs_without_y(self) -> None:
        self.assertEqual(_pair_with_y(X(), None)[1], None)
        self.assertEqual(_describe_tag(None), "none")

    def test_type_deps_are_not_shipped(self) -> None:
        self.assertIsNone(importlib.util.find_spec("typeonly.y"))
        self.assertIsNone(importlib.util.find_spec("y_stub"))


if __name__ == "__main__":
    unittest.main()
