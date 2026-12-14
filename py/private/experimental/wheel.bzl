"""Re-export of `py_wheel_process` for `//py:experimental.bzl` compatibility."""

load("//py/private/wheel_process:wheel.bzl", _py_wheel_process = "py_wheel_process")

py_wheel_process = _py_wheel_process
