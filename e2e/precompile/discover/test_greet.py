"""Found by unittest discovery through its file name, as Django's `manage.py test` finds tests."""

import unittest

import greet


class GreetTest(unittest.TestCase):
    def test_shout(self) -> None:
        self.assertEqual(greet.shout("hi"), "HI!")
