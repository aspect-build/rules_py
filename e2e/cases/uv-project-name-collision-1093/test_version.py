"""Each hub resolves cowsay from its own lockfile (#1093)."""

from importlib.metadata import version
import sys

assert version("cowsay") == sys.argv[1], (version("cowsay"), sys.argv[1])
