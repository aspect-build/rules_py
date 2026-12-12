"""`precompile` on the target wins; unset, `--@rules_py//py:precompile` decides."""

import unittest

PREFIX = "py/tests/pyc/binary/"


def _manifest_lines(manifest: str) -> list[str]:
    with open(PREFIX + manifest + ".txt", encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip()]


def _ships_bytecode(manifest: str) -> bool:
    return any(line.startswith(PREFIX + "__pycache__/mod.") for line in _manifest_lines(manifest))


class PrecompilePrecedenceTest(unittest.TestCase):
    def test_unset_follows_the_flag(self) -> None:
        self.assertTrue(_ships_bytecode("bin__under_pycache"))
        self.assertFalse(_ships_bytecode("bin__under_off"))

    def test_the_attribute_wins_over_the_flag(self) -> None:
        self.assertFalse(_ships_bytecode("bin_off_under_pycache"))
        self.assertTrue(_ships_bytecode("bin_pycache_under_off"))

    def test_exec_tool_keeps_pycache_and_skips_sourceless(self) -> None:
        pycache_lines = _manifest_lines("exec_bin__under_pycache")
        self.assertIn(PREFIX + "mod.py", pycache_lines)
        self.assertTrue(any(line.startswith(PREFIX + "__pycache__/mod.") for line in pycache_lines))

        sourceless_lines = _manifest_lines("exec_bin__under_sourceless")
        self.assertIn(PREFIX + "mod.py", sourceless_lines)
        self.assertNotIn(PREFIX + "mod.pyc", sourceless_lines)
        self.assertFalse(any(line.startswith(PREFIX + "__pycache__/mod.") for line in sourceless_lines))


if __name__ == "__main__":
    unittest.main()
