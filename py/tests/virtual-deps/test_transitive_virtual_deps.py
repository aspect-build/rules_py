import importlib
import unittest

import outer_mod


class TransitiveVirtualDepsTest(unittest.TestCase):
    def test_transitive_virtual_dep_is_resolved(self) -> None:
        self.assertEqual(outer_mod.outer_value(), "cowsay")

    def test_undeclared_wheel_remains_excluded(self) -> None:
        with self.assertRaises(ModuleNotFoundError):
            importlib.import_module("pytest")


if __name__ == "__main__":
    unittest.main()
