"""At run time x imports, and y, reached only through type_deps, is absent."""

import importlib.util
import unittest

from typeonly.x import X


class TypeOnlyTest(unittest.TestCase):
    def test_x_runs_without_y(self) -> None:
        self.assertEqual(X().pair(None)[1], None)

    def test_y_is_not_shipped(self) -> None:
        self.assertIsNone(importlib.util.find_spec("typeonly.y"))


if __name__ == "__main__":
    unittest.main()
