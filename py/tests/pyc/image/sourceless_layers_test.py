"""In `sourceless` mode each compiled source's colocated `.pyc` replaces it in its layer."""

import sys
import tarfile
import unittest

PREFIX = "./app.runfiles/_main/py/tests/pyc/image/"


def _members(suffix: str) -> list[str]:
    layers = [path for path in sys.argv[1:] if path.endswith(suffix)]
    if len(layers) != 1:
        raise AssertionError("expected one layer ending in {}, got {}".format(suffix, sys.argv[1:]))
    with tarfile.open(layers[0], "r:gz") as tar:
        return tar.getnames()


def _first_party(members: list[str]) -> list[str]:
    return sorted(
        name
        for name in members
        if name.startswith(PREFIX) and (name.endswith(".py") or name.endswith(".pyc"))
    )


class SourcelessLayersTest(unittest.TestCase):
    def test_default_layer(self) -> None:
        self.assertEqual(
            _first_party(_members("_default.tar.gz")),
            [PREFIX + "main.pyc", PREFIX + "plain/__init__.pyc"],
        )

    def test_first_party_group_layer(self) -> None:
        self.assertEqual(
            _first_party(_members("_grouped.tar.gz")),
            [PREFIX + "grouped/__init__.pyc"],
        )


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
