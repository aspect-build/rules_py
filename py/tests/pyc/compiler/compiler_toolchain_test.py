"""A registered py_pyc_compiler_toolchain replaces the default compiler."""

import glob
import importlib.util
import unittest

PACKAGE = "py/tests/pyc/compiler"


def _bytecode(stem: str) -> list[str]:
    return glob.glob("{}/__pycache__/{}.*.pyc".format(PACKAGE, stem))


class CompilerToolchainTest(unittest.TestCase):
    def test_registered_compiler_writes_the_bytecode(self) -> None:
        [pyc] = _bytecode("custom")
        with open(pyc, encoding="utf-8") as f:
            lines = f.read().splitlines()
        self.assertEqual(lines[0], "rules_py stub compiler")
        self.assertIn("mode=unchecked-hash", lines)
        self.assertIn("dfile={}/custom.py".format(PACKAGE), lines)
        self.assertTrue(any(line.startswith("version=3.") for line in lines), lines)

    def test_one_run_writes_the_colocated_bytecode_too(self) -> None:
        [pyc] = _bytecode("custom")
        with open(pyc, "rb") as cached, open("{}/custom.pyc".format(PACKAGE), "rb") as colocated:
            self.assertEqual(colocated.read(), cached.read())

    def test_default_compiler_without_a_toolchain(self) -> None:
        [pyc] = _bytecode("default")
        with open(pyc, "rb") as f:
            self.assertEqual(f.read(4), importlib.util.MAGIC_NUMBER)

    def test_no_bytecode_for_another_runtime(self) -> None:
        self.assertEqual(_bytecode("mismatch"), [])


if __name__ == "__main__":
    unittest.main()
