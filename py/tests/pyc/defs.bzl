"""Helpers for the bytecode tests."""

load("//py/private:py_info.bzl", "PyInfo")
load("//py/private:pyc.bzl", "PycInfo")

def _invalidation_mode_transition_impl(_settings, attr):
    return {"//py:pyc_invalidation_mode": attr.invalidation_mode}

_invalidation_mode_transition = transition(
    implementation = _invalidation_mode_transition_impl,
    inputs = [],
    outputs = ["//py:pyc_invalidation_mode"],
)

def _pyc_with_mode_impl(ctx):
    return DefaultInfo(files = depset(transitive = [
        dep[OutputGroupInfo].pyc
        for dep in ctx.attr.deps
    ]))

pyc_with_mode = rule(
    implementation = _pyc_with_mode_impl,
    doc = "Builds the `pyc` output group of `deps` under a given invalidation mode.",
    attrs = {
        "deps": attr.label_list(cfg = _invalidation_mode_transition),
        "invalidation_mode": attr.string(mandatory = True),
    },
)

def _without_output_group_impl(ctx):
    return [ctx.attr.dep[PyInfo], ctx.attr.dep[PycInfo]]

without_output_group = rule(
    implementation = _without_output_group_impl,
    doc = "Forwards the `PyInfo` and `PycInfo` of `dep` but not its `pyc` output group.",
    attrs = {"dep": attr.label(providers = [PyInfo, PycInfo])},
)
