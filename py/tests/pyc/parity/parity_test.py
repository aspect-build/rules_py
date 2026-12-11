"""An image ships exactly the bytecode its binary's runfiles do, and a binary
that pins its Python version ships bytecode for that version only."""

import os
import sys
import tarfile
import unittest

PACKAGE = "py/tests/pyc/parity/"
IMAGE_ROOT = "./app.runfiles/_main/"


def _runfiles_bytecode(manifest: str, suffixes: tuple[str, ...] = (".pyc",)) -> set[str]:
    with open(manifest) as f:
        return {line.strip() for line in f if line.strip().startswith(PACKAGE) and line.strip().endswith(suffixes)}


def _image_bytecode(layers: list[str], suffixes: tuple[str, ...] = (".pyc",)) -> set[str]:
    found: set[str] = set()
    for layer in layers:
        with tarfile.open(layer, "r:*") as tar:
            for name in tar.getnames():
                if name.startswith(IMAGE_ROOT + PACKAGE) and name.endswith(suffixes):
                    found.add(name[len(IMAGE_ROOT) :])
    return found


class SourcelessParityTest(unittest.TestCase):
    def test_a_sourceless_image_ships_the_python_files_of_its_runfiles(self) -> None:
        python = (".py", ".pyc")
        runfiles = _runfiles_bytecode(sys.argv[2], python)
        image = _image_bytecode(sys.argv[3:], python)
        self.assertIn(PACKAGE + "libdata.py", runfiles)
        self.assertIn(PACKAGE + "helperdep.py", runfiles)
        self.assertEqual(image, runfiles)


class VenvParityTest(unittest.TestCase):
    def test_a_venv_image_ships_the_bytecode_of_its_runfiles(self) -> None:
        runfiles = _runfiles_bytecode(sys.argv[2])
        self.assertTrue(runfiles)
        self.assertEqual(_image_bytecode(sys.argv[3:]), runfiles)


class ParityTest(unittest.TestCase):
    def setUp(self) -> None:
        self.runfiles = _runfiles_bytecode(sys.argv[1])
        self.runfiles_312 = _runfiles_bytecode(sys.argv[2])
        self.image = _image_bytecode(sys.argv[3:])

    def test_image_and_runfiles_ship_the_same_bytecode(self) -> None:
        self.assertTrue(self.runfiles)
        self.assertEqual(self.image, self.runfiles)

    def test_every_edge_but_a_library_data_ships_bytecode(self) -> None:
        stems = {path.rsplit("/", 1)[-1].split(".")[0] for path in self.runfiles}
        self.assertEqual(stems, {"main", "lib", "aliased", "resolvedp", "bindata"})

    def test_a_pinned_python_version_ships_its_own_bytecode_only(self) -> None:
        self.assertTrue(self.runfiles_312)
        for path in self.runfiles_312:
            self.assertIn(".cpython-312.pyc", path)


if __name__ == "__main__":
    # PARITY_ARGS too, since a flag-transition wrapper forwards env but not args.
    if len(sys.argv) == 1:
        sys.argv += os.environ.get("PARITY_ARGS", "").split()
    case = {"--venv": VenvParityTest, "--sourceless": SourcelessParityTest}.get(sys.argv[1], ParityTest)
    unittest.main(argv=sys.argv[:1], defaultTest=case.__name__)
