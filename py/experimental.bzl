"""Experimental wheel processing APIs; these may change without notice."""

load("//py:wheel_process.bzl", _WHEEL_PROCESSOR_TOOLCHAIN_TYPE = "WHEEL_PROCESSOR_TOOLCHAIN_TYPE", _py_wheel_process = "py_wheel_process")
load("//py/private/experimental:manylinux.bzl", _py_auditwheel = "py_auditwheel")

py_wheel_process = _py_wheel_process
py_auditwheel = _py_auditwheel
WHEEL_PROCESSOR_TOOLCHAIN_TYPE = _WHEEL_PROCESSOR_TOOLCHAIN_TYPE
