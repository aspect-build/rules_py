"""A module reached only through lazy_deps ships its bytecode in pycache mode."""

import importlib.util
import os
import unittest


class LazyBytecodeTest(unittest.TestCase):
    def test_lazily_materialized_modules_ship_their_bytecode(self) -> None:
        for name in ("runtime.b", "runtime.c"):
            spec = importlib.util.find_spec(name)
            assert spec is not None and spec.cached is not None
            self.assertTrue(os.path.isfile(spec.cached), "missing " + spec.cached)


if __name__ == "__main__":
    unittest.main()
