"""A test module found only by its file name."""

import unittest


class DiscoveredTest(unittest.TestCase):
    def test_found(self) -> None:
        self.assertTrue(__file__.endswith("test_discovered.py"), __file__)


if __name__ == "__main__":
    unittest.main()
