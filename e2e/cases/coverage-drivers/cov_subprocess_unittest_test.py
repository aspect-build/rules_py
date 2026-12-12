import os
import subprocess
import sys
import unittest

from foo import add


class SubprocessTest(unittest.TestCase):
    def test_add(self) -> None:
        self.assertEqual(add(1, 2), 3)

    def test_absolute_in_subprocess(self) -> None:
        subprocess.run(
            [sys.executable, "-c", "from foo import absolute; assert absolute(-2) == 2"],
            env={**os.environ, "PYTHONPATH": os.pathsep.join(sys.path)},
            check=True,
        )


if __name__ == "__main__":
    unittest.main()
