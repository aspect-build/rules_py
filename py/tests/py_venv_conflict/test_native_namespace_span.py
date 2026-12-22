"""Regression test for a regular package spanning pure and native wheels under a namespace."""

from dsl_ns.unrelated import mod
from dsl_pkg import load_native
from dsl_pkg._backend import ir
from dsl_pkg.runtime import find_runtime_lib


assert ir.IR_VERSION == 1, ir.IR_VERSION
assert load_native() == 42, load_native()
assert mod.VALUE == "unrelated", mod.VALUE

runtime_lib = find_runtime_lib()
assert runtime_lib is not None and runtime_lib.name == "libnative_helper.so", runtime_lib
