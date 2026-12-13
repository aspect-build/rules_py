"""Runs a test binary under the freethreaded flag via a plain flag transition.

Not a platform with `flags`: Bazel 9 reapplies platform-based flags after
every transition, which would reassert freethreaded=true over the venv's
own override and defeat the scenario under test.
"""

load("//py/tests:flag_transition_test.bzl", "make_flag_transition_test")

freethreaded_flag_test = make_flag_transition_test(
    str(Label("//py/private/interpreter:freethreaded")),
    True,
    doc = "Runs `binary` with the freethreaded flag set.",
)
