"""Builds the `pyc` output group and the colocated bytecode of `deps` with an extra compiler toolchain registered."""

load("//py/private:pyc.bzl", "PycInfo")

def _extra_toolchain_transition_impl(settings, attr):
    extra = settings["//command_line_option:extra_toolchains"]
    if attr.toolchain:
        extra = [str(attr.toolchain)] + extra
    return {"//command_line_option:extra_toolchains": extra}

_extra_toolchain_transition = transition(
    implementation = _extra_toolchain_transition_impl,
    inputs = ["//command_line_option:extra_toolchains"],
    outputs = ["//command_line_option:extra_toolchains"],
)

def _pyc_with_toolchain_impl(ctx):
    return DefaultInfo(files = depset(transitive = [
        dep[OutputGroupInfo].pyc
        for dep in ctx.attr.deps
    ] + [
        dep[PycInfo].sourceless_own
        for dep in ctx.attr.deps
    ]))

pyc_with_toolchain = rule(
    implementation = _pyc_with_toolchain_impl,
    attrs = {
        "deps": attr.label_list(cfg = _extra_toolchain_transition),
        "toolchain": attr.label(),
    },
)
