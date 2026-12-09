"""Runs a test under `--@rules_py//py:experimental_indexed_imports`."""

load("@rules_py//py/tests:flag_transition_test.bzl", "make_flag_transition_test")

indexed_imports_test = make_flag_transition_test(
    "@rules_py//py:experimental_indexed_imports",
    True,
    doc = "Runs `binary` with indexed imports on.",
)
