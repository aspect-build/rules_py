"""Verify project.dependencies compose with include-group requirements."""

import colorama
import iniconfig
import pluggy

assert colorama.__file__
assert iniconfig.__file__
assert pluggy.__file__
