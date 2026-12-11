"""A sourceless image ships the sources of @rules_python deps nothing compiled."""

import sys
import tarfile
import unittest

PREFIX = "./app.runfiles/_main/py/tests/pyc/interop/"


def _members() -> list[str]:
    names: list[str] = []
    for layer in sys.argv[1:]:
        if layer.endswith(".tar.gz"):
            with tarfile.open(layer, "r:gz") as tar:
                names.extend(tar.getnames())
    return names


class SourcelessInteropLayersTest(unittest.TestCase):
    def test_optimized_dep_ships_its_source(self) -> None:
        self.assertIn(PREFIX + "optimized.py", _members())

    def test_compiled_dep_ships_its_source_and_bytecode(self) -> None:
        members = _members()
        self.assertIn(PREFIX + "legacy.py", members)
        cached = [m for m in members if m.startswith(PREFIX + "__pycache__/legacy.cpython-")]
        self.assertEqual(len(cached), 1)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
