"""An image of a pycache binary ships the bytecode of its @rules_python deps beside their sources."""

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


class InteropLayersTest(unittest.TestCase):
    def test_bytecode_beside_rules_python_sources(self) -> None:
        members = _members()
        for name in ["legacy", "precompiled", "checked"]:
            self.assertIn(PREFIX + name + ".py", members)
            cached = [m for m in members if m.startswith(PREFIX + "__pycache__/" + name + ".cpython-")]
            self.assertEqual(len(cached), 1, name)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
