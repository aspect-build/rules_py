"""`precompile` on the target wins; unset, `--@rules_py//py:precompile` decides."""

import unittest

PREFIX = "py/tests/pyc/binary/"


def _ships_bytecode(manifest: str) -> bool:
    with open(PREFIX + manifest + ".txt", encoding="utf-8") as f:
        return any(line.startswith(PREFIX + "__pycache__/mod.") for line in f)


class PrecompilePrecedenceTest(unittest.TestCase):
    def test_unset_follows_the_flag(self) -> None:
        self.assertTrue(_ships_bytecode("bin__under_pycache"))
        self.assertFalse(_ships_bytecode("bin__under_off"))

    def test_the_attribute_wins_over_the_flag(self) -> None:
        self.assertFalse(_ships_bytecode("bin_off_under_pycache"))
        self.assertTrue(_ships_bytecode("bin_pycache_under_off"))


if __name__ == "__main__":
    unittest.main()
