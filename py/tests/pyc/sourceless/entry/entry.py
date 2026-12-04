"""A main of another package: nothing compiles it, so it ships as its source."""

import mod

assert mod.VALUE == "mod", mod.VALUE
assert __file__.endswith("entry.py"), __file__
assert mod.__spec__.origin.endswith("mod.pyc"), mod.__spec__.origin
