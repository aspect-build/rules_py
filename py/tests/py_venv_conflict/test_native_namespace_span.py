"""Regression test for a regular package spanning pure and native wheels under a namespace."""

from pathlib import Path
import sysconfig

from dsl_ns.unrelated import mod
from dsl_pkg import load_native
from dsl_pkg._backend import ir
from dsl_pkg.runtime import find_runtime_lib


assert ir.IR_VERSION == 1, ir.IR_VERSION
assert load_native() == 42, load_native()
assert mod.VALUE == "unrelated", mod.VALUE

runtime_lib = find_runtime_lib()
assert runtime_lib is not None and runtime_lib.name == "libnative_helper.so", runtime_lib

site_packages = Path(sysconfig.get_paths()["purelib"])
ext_path = (
    site_packages
    / "dsl_ns"
    / "dsl_packages"
    / "dsl_pkg"
    / "_backend"
    / "_backend_libs"
    / "_ext.rt13.so"
)
helper_path = site_packages / "dsl_ns" / "rt13" / "lib" / "libnative_helper.so"
unrelated_path = site_packages / "dsl_ns" / "unrelated" / "mod.py"

assert "_dsl_native_wheel.install" in ext_path.resolve().parts, ext_path.resolve()
assert "_dsl_native_wheel.install" in helper_path.resolve().parts, helper_path.resolve()
assert "_dsl_unrelated_wheel.install" in unrelated_path.resolve().parts, unrelated_path.resolve()
