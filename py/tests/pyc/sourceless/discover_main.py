"""Runs the tests unittest discovers by file name next to this file, and fails on none."""

import os
import sys
import unittest

suite = unittest.defaultTestLoader.discover(os.path.dirname(os.path.abspath(__file__)), pattern="test_*.py")
result = unittest.TextTestRunner(verbosity=2).run(suite)
if result.testsRun == 0:
    sys.exit("discovered no tests: the runfiles carry no test_*.py source")
sys.exit(0 if result.wasSuccessful() else 1)
