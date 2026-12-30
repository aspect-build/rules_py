"""A main of another package: nothing compiles it, so it ships as its source."""

import mod

assert mod.VALUE == "mod", mod.VALUE
assert __file__.endswith("entry.py"), __file__
spec = mod.__spec__
assert spec is not None and spec.origin is not None
assert spec.origin.endswith("mod.pyc"), spec.origin
