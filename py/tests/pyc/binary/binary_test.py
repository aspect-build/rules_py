"""In `pycache` mode imports load the shipped bytecode; otherwise none ships."""

import importlib.util
import os
import sys
import unittest

PYCACHE = os.environ["EXPECT"] == "pycache"


def _refuse_source(*_args, **_kwargs):
    raise AssertionError("compiled from source instead of loading the shipped bytecode")


class BinaryBytecodeTest(unittest.TestCase):
    def assert_shipped(self, cached):
        if PYCACHE:
            self.assertTrue(os.path.isfile(cached), "missing " + cached)
        else:
            self.assertFalse(os.path.exists(cached), cached)

    def assert_module(self, name):
        spec = importlib.util.find_spec(name)
        self.assert_shipped(spec.cached)
        if PYCACHE:
            spec.loader.source_to_code = _refuse_source
            namespace = {}
            exec(spec.loader.get_code(name), namespace)
            self.assertEqual(namespace["VALUE"], name)

    def test_nothing_writes_bytecode(self):
        self.assertTrue(sys.flags.dont_write_bytecode)

    def test_own_source(self):
        self.assert_module("mod")

    def test_dependency(self):
        self.assert_module("libmod")

    def test_python_data_target(self):
        self.assert_shipped(importlib.util.cache_from_source("py/tests/pyc/binary/tool.py"))


if __name__ == "__main__":
    unittest.main()
