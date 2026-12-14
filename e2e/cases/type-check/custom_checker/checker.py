"""A type checker that accepts everything, built with rules_py's own py_binary."""

import sys

print("custom checker:", *sys.argv[1:])
