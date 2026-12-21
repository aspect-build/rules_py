"""Under a sourceless flag, tests ship pycache; binaries and explicit tests stay sourceless."""

import os
import unittest

EXPECTED = {
    "exposed_binary.venv": "sourceless",
    "exposed_flag_test.venv": "pycache",
    "exposed_pytest.venv": "pycache",
    "flag_binary": "sourceless",
    "flag_optimized_binary": "sourceless",
    "flag_pex": "analyzed",
    "flag_pytest": "pycache",
    "flag_test": "pycache",
    "flag_unisolated_binary": "sourceless",
    "flag_unittest": "pycache",
    "sourceless_test": "sourceless",
}


class TestModesTest(unittest.TestCase):
    def test_modes(self) -> None:
        with open(os.environ["MODES_FILE"], encoding="utf-8") as f:
            modes = dict(line.split() for line in f if line.strip())
        self.assertEqual(modes, EXPECTED)


if __name__ == "__main__":
    unittest.main()
