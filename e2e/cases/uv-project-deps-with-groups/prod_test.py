"""Verify project.dependencies stay available in explicit dep groups by default."""

import colorama
import iniconfig

assert colorama.__file__
assert iniconfig.__file__
