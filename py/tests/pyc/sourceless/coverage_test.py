"""Under `bazel coverage` a sourceless binary runs as `pycache`."""

import os
import unittest


class CoverageFallbackTest(unittest.TestCase):
    def test_mode_under_coverage(self) -> None:
        with open(os.environ["MODE_FILE"], encoding="utf-8") as f:
            self.assertEqual(f.read(), "pycache")


if __name__ == "__main__":
    unittest.main()
