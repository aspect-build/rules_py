"""Experimental wheel processing APIs; these may change without notice."""

load("//py/private/experimental:manylinux.bzl", _py_auditwheel = "py_auditwheel")
load("//py/private/experimental:wheel.bzl", _py_wheel_process = "py_wheel_process")

py_wheel_process = _py_wheel_process
py_auditwheel = _py_auditwheel
WHEEL_PROCESSOR_TOOLCHAIN_TYPE = Label("//py/private/experimental:wheel_processor_toolchain_type")
