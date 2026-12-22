"""Regression test for a native regular-package span without a .pth file."""

from dsl_ns.dsl_packages.dsl_pkg import load_native
from dsl_ns.dsl_packages.dsl_pkg._backend import ir
from dsl_ns.dsl_packages.dsl_pkg.runtime import find_runtime_lib
from dsl_ns.unrelated import mod


assert ir.IR_VERSION == 1, ir.IR_VERSION
assert load_native() == 42, load_native()
assert mod.VALUE == "unrelated", mod.VALUE

runtime_lib = find_runtime_lib()
assert runtime_lib is not None and runtime_lib.name == "libnative_helper.so", runtime_lib
