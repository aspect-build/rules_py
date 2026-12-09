"""An executable py_venv ships its bytecode by the same rule as a binary."""

import unittest

PREFIX = "py/tests/pyc/venv/"


def _ships_bytecode(manifest: str) -> bool:
    with open(PREFIX + manifest + ".txt", encoding="utf-8") as f:
        return any(line.startswith(PREFIX + "__pycache__/mod.") for line in f)


class VenvBytecodeTest(unittest.TestCase):
    def test_unset_follows_the_flag(self) -> None:
        self.assertTrue(_ships_bytecode("venv__under_pycache"))
        self.assertFalse(_ships_bytecode("venv__under_off"))

    def test_the_attribute_wins_over_the_flag(self) -> None:
        self.assertFalse(_ships_bytecode("venv_off_under_pycache"))
        self.assertTrue(_ships_bytecode("venv_pycache_under_off"))

    def test_a_binary_venv_follows_the_binary(self) -> None:
        self.assertFalse(_ships_bytecode("exposed_venv_under_pycache"))


if __name__ == "__main__":
    unittest.main()
