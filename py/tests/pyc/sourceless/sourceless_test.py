"""A sourceless test imports bytecode alone; other packages and data keep their sources."""

import importlib.machinery
import os
import sys
import unittest

import libmod
import mod
import resolvedmod

PACKAGE = "py/tests/pyc/sourceless/"


class SourcelessTest(unittest.TestCase):
    def assert_sourceless(self, module: object, name: str) -> None:
        self.assertIsInstance(getattr(module, "__loader__"), importlib.machinery.SourcelessFileLoader)
        self.assertEqual(getattr(module, "VALUE"), name)
        self.assertTrue(os.path.isfile(PACKAGE + name + ".pyc"), name)
        self.assertFalse(os.path.exists(PACKAGE + name + ".py"), name)

    def test_main_runs_as_bytecode(self) -> None:
        self.assertTrue(sys.argv[0].endswith("sourceless_test.pyc"), sys.argv[0])
        self.assertFalse(os.path.exists(PACKAGE + "sourceless_test.py"))

    def test_own_module(self) -> None:
        self.assert_sourceless(mod, "mod")

    def test_dependency(self) -> None:
        self.assert_sourceless(libmod, "libmod")

    def test_resolved_virtual_dependency(self) -> None:
        self.assert_sourceless(resolvedmod, "resolvedmod")

    def test_source_of_another_package_ships(self) -> None:
        self.assertTrue(os.path.isfile("py/tests/pyc/other/other.py"))

    def test_data_binary_keeps_its_source(self) -> None:
        self.assertTrue(os.path.isfile(PACKAGE + "tool.py"))
        self.assertFalse(os.path.exists(PACKAGE + "tool.pyc"))
        self.assertTrue(os.path.isfile(PACKAGE + "__pycache__/tool." + sys.implementation.cache_tag + ".pyc"))

    def test_no_pycache_layout(self) -> None:
        self.assertFalse(os.path.exists(PACKAGE + "__pycache__/mod." + sys.implementation.cache_tag + ".pyc"))


if __name__ == "__main__":
    unittest.main()
