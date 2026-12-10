"""With no exec-tools interpreter that can compile for the target, a sourceless binary ships its sources, the venv's own modules included, and still runs."""

import sys
import unittest


class UncompilableTest(unittest.TestCase):
    def test_index_module_ships_as_source(self) -> None:
        origin = sys.modules["_aspect_rules_py_import_index"].__spec__.origin
        self.assertTrue(origin.endswith(".py"), origin)

    def test_package_imports_from_source(self) -> None:
        from idxpkg import mod

        self.assertEqual(mod.VALUE, "indexed")
        self.assertTrue(mod.__spec__.origin.endswith(".py"), mod.__spec__.origin)


if __name__ == "__main__":
    unittest.main()
