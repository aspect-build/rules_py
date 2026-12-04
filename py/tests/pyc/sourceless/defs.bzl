"""Reads the precompile mode a binary reports with code coverage collected."""

load("//py/private:pyc.bzl", "PycInfo")

def _coverage_transition_impl(_settings, _attr):
    return {"//command_line_option:collect_code_coverage": True}

_coverage_transition = transition(
    implementation = _coverage_transition_impl,
    inputs = [],
    outputs = ["//command_line_option:collect_code_coverage"],
)

def _precompile_under_coverage_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(out, ctx.attr.binary[0][PycInfo].precompile)
    return DefaultInfo(files = depset([out]))

precompile_under_coverage = rule(
    implementation = _precompile_under_coverage_impl,
    attrs = {"binary": attr.label(cfg = _coverage_transition, mandatory = True)},
)
