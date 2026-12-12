"""The deferred imports of the cycle resolve under unittest."""

import unittest

from runtime import a, b


class LazyImportsTest(unittest.TestCase):
    def test_cycle(self) -> None:
        self.assertEqual(a.value(), "ab")
        self.assertEqual(b.value(), "bac")
