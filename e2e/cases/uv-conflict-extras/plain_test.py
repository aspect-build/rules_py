#!/usr/bin/env python3
"""The `plain` group turns on no extra, so it gets the default fork of six."""

from importlib import metadata

assert metadata.version("six") == "1.16.0", metadata.version("six")
assert metadata.version("html5lib") == "1.1", metadata.version("html5lib")
