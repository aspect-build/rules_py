"""pyc_check.py accepts checked-hash bytecode only."""

import os
import subprocess
import sys
import tempfile
import unittest

CHECKER = "py/private/pyc_check.py"


def _pyc(directory: str, name: str, flags: int) -> str:
    path = os.path.join(directory, name)
    with open(path, "wb") as f:
        f.write(b"\0" * 4 + flags.to_bytes(4, "little") + b"\0" * 8)
    return path


def _check(directory: str, pycs: list[str]) -> tuple[subprocess.CompletedProcess[str], bool]:
    stamp = os.path.join(directory, "stamp")
    argfile = os.path.join(directory, "args")
    with open(argfile, "w", encoding="utf-8") as f:
        f.write("\n".join([stamp] + pycs) + "\n")
    result = subprocess.run([sys.executable, CHECKER, "@" + argfile], capture_output=True, text=True)
    return result, os.path.exists(stamp)


class PycCheckTest(unittest.TestCase):
    def test_checked_hash_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result, stamped = _check(tmp, [_pyc(tmp, "a.pyc", 0b11)])
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(stamped)

    def test_unchecked_and_timestamp_bytecode_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            good = _pyc(tmp, "good.pyc", 0b11)
            unchecked = _pyc(tmp, "unchecked.pyc", 0b01)
            timestamp = _pyc(tmp, "timestamp.pyc", 0)
            result, stamped = _check(tmp, [good, unchecked, timestamp])
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unchecked.pyc", result.stderr)
            self.assertIn("timestamp.pyc", result.stderr)
            self.assertNotIn("good.pyc", result.stderr)
            self.assertIn('precompile_invalidation_mode = "checked_hash"', result.stderr)
            self.assertFalse(stamped)


if __name__ == "__main__":
    unittest.main()
