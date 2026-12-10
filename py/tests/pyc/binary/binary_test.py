"""In `pycache` mode imports load the shipped bytecode; otherwise none ships."""

import importlib.machinery
import importlib.util
import os
import sys
import unittest
from typing import NoReturn

PYCACHE = os.environ["EXPECT"] == "pycache"


def _refuse_source(*_args: object, **_kwargs: object) -> NoReturn:
    raise AssertionError("compiled from source instead of loading the shipped bytecode")


class BinaryBytecodeTest(unittest.TestCase):
    def assert_shipped(self, cached: str) -> None:
        if PYCACHE:
            self.assertTrue(os.path.isfile(cached), "missing " + cached)
        else:
            self.assertFalse(os.path.exists(cached), cached)

    def assert_module(self, name: str) -> None:
        spec = importlib.util.find_spec(name)
        assert spec is not None and spec.cached is not None
        self.assert_shipped(spec.cached)
        if PYCACHE:
            assert isinstance(spec.loader, importlib.machinery.SourceFileLoader)
            setattr(spec.loader, "source_to_code", _refuse_source)
            code = spec.loader.get_code(name)
            assert code is not None
            namespace: dict[str, object] = {}
            exec(code, namespace)
            self.assertEqual(namespace["VALUE"], name)

    def test_nothing_writes_bytecode(self) -> None:
        self.assertTrue(sys.flags.dont_write_bytecode)

    def test_own_source(self) -> None:
        self.assert_module("mod")

    def test_dependency(self) -> None:
        self.assert_module("libmod")

    def test_resolved_virtual_dependency(self) -> None:
        self.assert_module("resolved")

    def test_python_data_target(self) -> None:
        self.assert_shipped(importlib.util.cache_from_source("py/tests/pyc/binary/tool.py"))


if __name__ == "__main__":
    unittest.main()
