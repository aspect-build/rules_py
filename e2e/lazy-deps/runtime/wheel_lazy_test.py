"""A wheel listed in lazy_deps reaches the test and imports."""

import unittest

from runtime import wheel_lazy


class WheelLazyTest(unittest.TestCase):
    def test_the_wheel_imports(self) -> None:
        self.assertTrue(wheel_lazy.version())


if __name__ == "__main__":
    unittest.main()
