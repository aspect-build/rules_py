"""Asserts that a target built for Windows fails analysis with a given diagnostic."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _windows_analysis_failure_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, ctx.attr.expected_error)
    return analysistest.end(env)

windows_analysis_failure_test = analysistest.make(
    _windows_analysis_failure_test_impl,
    attrs = {"expected_error": attr.string(mandatory = True)},
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//windows-minimum-python:windows_x64")),
        ],
    },
    expect_failure = True,
)
