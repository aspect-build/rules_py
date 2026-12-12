"""Test helper rules wrapping foreign PyInfo targets via `actual`."""

load("@rules_python//python:py_info.bzl", RulesPythonPyInfo = "PyInfo")

def _noop_transition_impl(_settings, _attr):
    return {}

_noop_transition = transition(
    implementation = _noop_transition_impl,
    inputs = [],
    outputs = [],
)

def _proxy_impl(ctx):
    actual = ctx.attr.actual
    target = actual[0] if type(actual) == "list" else actual
    return [
        DefaultInfo(
            files = target[DefaultInfo].files,
            runfiles = target[DefaultInfo].default_runfiles,
        ),
        target[RulesPythonPyInfo],
    ]

foreign_proxy = rule(
    implementation = _proxy_impl,
    attrs = {
        "actual": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_transition_proxy = rule(
    implementation = _proxy_impl,
    attrs = {
        "actual": attr.label(
            cfg = _noop_transition,
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)
