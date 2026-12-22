#!/usr/bin/env python3
"""The `with-old` group turns on the `six-old` extra of the project.

`uv lock` splits `html5lib`'s dependency on six into one fork per conflicting
extra. The group has to reach the fork of the extra it turns on, six 1.15.0,
not the default fork of the configuration.
"""

from importlib import metadata

assert metadata.version("six") == "1.15.0", metadata.version("six")
assert metadata.version("html5lib") == "1.1", metadata.version("html5lib")
