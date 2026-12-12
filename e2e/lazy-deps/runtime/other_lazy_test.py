"""A library of another module builds without its lazy_deps materialized."""

import importlib.util

import lib

assert callable(lib.value)
assert importlib.util.find_spec("helper") is None, "helper came from another repository's lazy_deps"
