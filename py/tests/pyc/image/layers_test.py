"""In `pycache` mode each `.pyc` ships in the layer of its source; otherwise none ships."""

import os
import sys
import tarfile
import unittest

PYCACHE = os.environ["EXPECT"] == "pycache"
PREFIX = "./app.runfiles/_main/py/tests/pyc/image/"


def _members(suffix: str) -> list[str]:
    layers = [path for path in sys.argv[1:] if path.endswith(suffix)]
    if len(layers) != 1:
        raise AssertionError("expected one layer ending in {}, got {}".format(suffix, sys.argv[1:]))
    with tarfile.open(layers[0], "r:gz") as tar:
        return tar.getnames()


def _bytecode(members: list[str]) -> list[str]:
    return sorted(name for name in members if name.startswith(PREFIX) and name.endswith(".pyc"))


class LayersTest(unittest.TestCase):
    def test_default_layer(self) -> None:
        members = _members("_default.tar.gz")
        self.assertIn(PREFIX + "main.py", members)
        self.assertIn(PREFIX + "plain/__init__.py", members)
        bytecode = _bytecode(members)
        if PYCACHE:
            self.assertEqual(
                [os.path.dirname(name) for name in bytecode],
                [PREFIX + "__pycache__", PREFIX + "plain/__pycache__"],
            )
            self.assertTrue(bytecode[0].startswith(PREFIX + "__pycache__/main.cpython-"), bytecode)
            self.assertTrue(bytecode[1].startswith(PREFIX + "plain/__pycache__/__init__.cpython-"), bytecode)
        else:
            self.assertEqual(bytecode, [])

    def test_first_party_group_layer(self) -> None:
        members = _members("_grouped.tar.gz")
        self.assertIn(PREFIX + "grouped/__init__.py", members)
        bytecode = _bytecode(members)
        if PYCACHE:
            self.assertEqual(len(bytecode), 1, bytecode)
            self.assertTrue(bytecode[0].startswith(PREFIX + "grouped/__pycache__/__init__.cpython-"), bytecode)
        else:
            self.assertEqual(bytecode, [])


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
