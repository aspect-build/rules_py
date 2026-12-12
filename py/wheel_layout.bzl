"""Public entry point for pure-Starlark wheel layout derivation.

Kept separate from `//py:defs.bzl` with no rule or external-ruleset loads so
repository rules can derive `PyWheelsInfo` layout fields at repo time.
"""

load("//py/private:wheel_layout.bzl", _derive_wheel_layout = "derive_wheel_layout")

derive_wheel_layout = _derive_wheel_layout
