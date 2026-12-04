"""Helpers for the precompile e2e."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

def _precompile_value_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".txt")
    ctx.actions.write(out, ctx.attr._flag[BuildSettingInfo].value)
    return DefaultInfo(files = depset([out]), runfiles = ctx.runfiles([out]))

precompile_value = rule(
    doc = "Writes the value of --@rules_py//py:precompile, for tests that check what that mode ships.",
    implementation = _precompile_value_impl,
    attrs = {"_flag": attr.label(default = "@rules_py//py:precompile")},
)

def _sourceless_failure_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, ctx.attr.expected_error)
    return analysistest.end(env)

sourceless_failure_test = analysistest.make(
    _sourceless_failure_test_impl,
    doc = "Asserts the target fails analysis with --@rules_py//py:precompile=sourceless.",
    attrs = {"expected_error": attr.string(mandatory = True)},
    config_settings = {str(Label("@rules_py//py:precompile")): "sourceless"},
    expect_failure = True,
)
