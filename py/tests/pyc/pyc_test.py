"""The `pyc` output group lands where CPython looks for bytecode on import."""

import importlib.util
import marshal
import os
import unittest

UNCHECKED_HASH = 0b01
CHECKED_HASH = 0b11


class PycOutputGroupTest(unittest.TestCase):
    def assert_bytecode(self, source: str, flags: int) -> object:
        pyc = importlib.util.cache_from_source(source)
        self.assertTrue(os.path.isfile(pyc), "missing " + pyc)
        with open(pyc, "rb") as f:
            data = f.read()
        with open(source, "rb") as f:
            source_bytes = f.read()
        self.assertEqual(data[:4], importlib.util.MAGIC_NUMBER)
        self.assertEqual(int.from_bytes(data[4:8], "little"), flags)
        self.assertEqual(data[8:16], importlib.util.source_hash(source_bytes))
        code = marshal.loads(data[16:])
        self.assertEqual(code.co_filename, source)
        namespace: dict[str, object] = {}
        exec(code, namespace)
        return namespace["VALUE"]

    def test_sources_of_the_package(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/a.py", UNCHECKED_HASH), "a")
        self.assertEqual(self.assert_bytecode("py/tests/pyc/sub/b.py", UNCHECKED_HASH), "b")

    def test_generated_source(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/gen.py", UNCHECKED_HASH), "gen")

    def test_transitive_dependency(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/dep.py", UNCHECKED_HASH), "dep")

    def test_dependency_read_through_pyc_info(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/info_only.py", UNCHECKED_HASH), "info_only")

    def test_source_shared_by_two_targets(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/shared.py", UNCHECKED_HASH), "shared")

    def test_source_of_another_package_is_not_compiled(self) -> None:
        pyc = importlib.util.cache_from_source("py/tests/pyc/other/other.py")
        self.assertFalse(os.path.exists(pyc), pyc)

    def test_checked_hash_mode(self) -> None:
        self.assertEqual(self.assert_bytecode("py/tests/pyc/checked/checked.py", CHECKED_HASH), "checked")


if __name__ == "__main__":
    unittest.main()
