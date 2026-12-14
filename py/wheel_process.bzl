"""Toolchain-agnostic wheel processing APIs."""

load(
    "//py/private/wheel_process:wheel.bzl",
    _WheelProcessorToolchainInfo = "WheelProcessorToolchainInfo",
    _py_wheel_process = "py_wheel_process",
    _wheel_processor_toolchain = "wheel_processor_toolchain",
)

WHEEL_PROCESSOR_TOOLCHAIN_TYPE = Label("//py:wheel_processor_toolchain_type")
WheelProcessorToolchainInfo = _WheelProcessorToolchainInfo
py_wheel_process = _py_wheel_process
wheel_processor_toolchain = _wheel_processor_toolchain
