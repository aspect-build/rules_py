"""Bytecode of @rules_python deps ships beside their sources and is what imports load."""

import importlib.util
import os
import unittest
from typing import NoReturn

MODE = os.environ["EXPECT"]


def _refuse_source(*_args: object, **_kwargs: object) -> NoReturn:
    raise AssertionError("compiled from source instead of loading the shipped bytecode")


class InteropBytecodeTest(unittest.TestCase):
    def assert_loads_bytecode(self, name: str) -> None:
        spec = importlib.util.find_spec(name)
        assert spec is not None and spec.origin is not None and spec.cached is not None
        self.assertTrue(os.path.isfile(spec.origin), "the @rules_python source stays: " + spec.origin)
        self.assertTrue(os.path.isfile(spec.cached), "missing " + spec.cached)
        loader = spec.loader
        assert isinstance(loader, importlib.machinery.SourceFileLoader)
        loader.source_to_code = _refuse_source  # type: ignore[method-assign]
        namespace: dict[str, object] = {}
        exec(loader.get_code(name), namespace)
        self.assertEqual(namespace["VALUE"], name)

    def test_compiled_by_rules_py(self) -> None:
        self.assert_loads_bytecode("legacy")

    def test_resolved_virtual_dependency(self) -> None:
        self.assert_loads_bytecode("resolved_legacy")

    def test_reused_from_rules_python(self) -> None:
        self.assert_loads_bytecode("precompiled")
        self.assert_loads_bytecode("checked")


if __name__ == "__main__":
    unittest.main()
