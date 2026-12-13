"""a ships through a select(); what it lazily imports does not."""

import importlib.util

from runtime import a

assert a.__name__ == "runtime.a"
assert importlib.util.find_spec("runtime.b") is None, "b came through a select()"
