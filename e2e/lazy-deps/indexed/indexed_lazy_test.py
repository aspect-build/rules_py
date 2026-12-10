"""Lazily materialized modules resolve through the import index.

`lzy.y` and its wheel reach this test only through the lazy_deps of `lzy.x`.
Their import root is indexed, so it is not on sys.path and only the index
finder can resolve `lzy`. The wheel, iniconfig, ships no `.pth`, so the index
claims it too instead of leaving it on sys.path.
"""

import os
import sys
from typing import Any
import unittest


def _index_finder() -> Any:
    finders = [f for f in sys.meta_path if getattr(f, "_aspect_rules_py_import_index", None)]
    if len(finders) != 1:
        raise AssertionError("expected one import index finder, got {}".format(sys.meta_path))
    return finders[0]


class IndexedLazyTest(unittest.TestCase):
    def test_lazy_module_imports(self) -> None:
        from lzy import x

        self.assertEqual(x.value(), "xy")

    def test_lazy_module_resolves_through_the_index(self) -> None:
        finder = _index_finder()
        self.assertIn("lzy", finder._index.first_party)
        spec = finder.find_spec("lzy")
        assert spec is not None and spec.origin is not None
        root = os.path.dirname(os.path.dirname(spec.origin))
        self.assertNotIn(root, [os.path.abspath(p) for p in sys.path])
        from lzy import y

        assert y.__file__ is not None
        self.assertEqual(os.path.dirname(y.__file__), os.path.dirname(spec.origin))

    def test_lazy_wheel_resolves_through_the_index(self) -> None:
        finder = _index_finder()
        self.assertIn("iniconfig", finder._index.wheel_roots)
        import iniconfig

        assert iniconfig.__file__ is not None
        root = os.path.dirname(os.path.dirname(iniconfig.__file__))
        self.assertNotIn(root, [os.path.abspath(p) for p in sys.path])


if __name__ == "__main__":
    unittest.main()
