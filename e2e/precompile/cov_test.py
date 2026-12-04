"""Exercises greet, so `bazel coverage` reports lines of its source."""

import unittest

import greet


class CoverageTest(unittest.TestCase):
    def test_shout(self) -> None:
        self.assertEqual(greet.shout("hi"), "HI!")
