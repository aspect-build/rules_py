"""Under indexed imports, first-party modules load from the precompiled bytecode.

`idxpkg` lives in an import root of its own, which the index claims instead
of keeping on sys.path, so the import goes through the index finder. MODE is
the binary's precompile mode.
"""

import importlib.machinery
import os
import sys
import unittest

# PEP 552: hash-based bytecode that Python never checks against its source.
_UNCHECKED_HASH = 0b01


def _index_finder() -> object:
    finders = [f for f in sys.meta_path if getattr(f, "_aspect_rules_py_import_index", None)]
    if len(finders) != 1:
        raise AssertionError("expected one import index finder, got {}".format(sys.meta_path))
    return finders[0]


class IndexedBytecodeTest(unittest.TestCase):
    def test_index_resolves_the_package(self) -> None:
        spec = _index_finder().find_spec("idxpkg")
        self.assertIsNotNone(spec)
        root = os.path.dirname(os.path.dirname(spec.origin))
        self.assertNotIn(root, [os.path.abspath(p) for p in sys.path])

    def test_index_module_matches_the_mode(self) -> None:
        # The venv's own module ships as bytecode under sourceless, like the
        # sources; otherwise it is the source.
        origin = sys.modules["_aspect_rules_py_import_index"].__spec__.origin
        suffix = ".pyc" if os.environ["MODE"] == "sourceless" else ".py"
        self.assertTrue(origin.endswith(suffix), origin)

    def test_module_loads_from_the_bytecode(self) -> None:
        from idxpkg import mod

        self.assertEqual(mod.VALUE, "indexed")
        mode = os.environ["MODE"]
        if mode == "sourceless":
            self.assertIsInstance(mod.__spec__.loader, importlib.machinery.SourcelessFileLoader)
            self.assertTrue(mod.__spec__.origin.endswith(".pyc"), mod.__spec__.origin)
            self.assertFalse(os.path.exists(mod.__spec__.origin[: -len("c")]), mod.__spec__.origin)
            bytecode = mod.__spec__.origin
        else:
            self.assertIsInstance(mod.__spec__.loader, importlib.machinery.SourceFileLoader)
            bytecode = mod.__spec__.cached
            self.assertTrue(os.path.isfile(bytecode), bytecode)
        # Bytecode Python writes itself is timestamp-based; this was compiled
        # by the build.
        with open(bytecode, "rb") as f:
            flags = int.from_bytes(f.read(8)[4:8], "little")
        self.assertEqual(flags, _UNCHECKED_HASH, bytecode)


if __name__ == "__main__":
    unittest.main()
