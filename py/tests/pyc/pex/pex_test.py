"""A PEX never ships the bytecode a `precompile = "pycache"` binary carries."""

import glob
import os
import unittest
import zipfile

PKG = "py/tests/pyc/pex"


def _entries(mode: str) -> set[str]:
    """The PEX's entries, with its binary's name made mode-independent."""
    with zipfile.ZipFile(os.path.join(PKG, "pex_" + mode + ".pex")) as zf:
        return {name.replace("bin_" + mode, "bin_MODE") for name in zf.namelist()}


class PexBytecodeTest(unittest.TestCase):
    def test_the_binary_carries_bytecode(self) -> None:
        self.assertTrue(glob.glob(os.path.join(PKG, "__pycache__", "mod.*.pyc")))

    def test_the_pex_ships_none(self) -> None:
        shipped = sorted(e for e in _entries("pycache") if "__pycache__/" in e and e.endswith(".pyc"))
        self.assertEqual(shipped, [])

    def test_the_pex_matches_the_off_binary(self) -> None:
        self.assertEqual(_entries("pycache"), _entries("off"))


if __name__ == "__main__":
    unittest.main()
