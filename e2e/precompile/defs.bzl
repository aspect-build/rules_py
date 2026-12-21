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

def _indexed_imports_transition_impl(_settings, _attr):
    return {str(Label("@rules_py//py:experimental_indexed_imports")): True}

_indexed_imports_transition = transition(
    implementation = _indexed_imports_transition_impl,
    inputs = [],
    outputs = [str(Label("@rules_py//py:experimental_indexed_imports"))],
)

def _indexed_imports_test_impl(ctx):
    binary = ctx.attr.binary[0]
    executable = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(
        output = executable,
        target_file = binary[DefaultInfo].files_to_run.executable,
        is_executable = True,
    )
    providers = [DefaultInfo(executable = executable, runfiles = binary[DefaultInfo].default_runfiles)]
    if RunEnvironmentInfo in binary:
        providers.append(binary[RunEnvironmentInfo])
    return providers

indexed_imports_test = rule(
    implementation = _indexed_imports_test_impl,
    doc = "Runs `binary` with --@rules_py//py:experimental_indexed_imports=true.",
    test = True,
    attrs = {
        "binary": attr.label(cfg = _indexed_imports_transition, executable = True, mandatory = True),
        "_allowlist_function_transition": attr.label(
            default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
        ),
    },
)
