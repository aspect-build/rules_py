"""Analysis test that a dep_group missing from the hub fails analysis."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

def _unknown_dep_group_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, 'dep_group "no_such_group" is not defined in the hub')
    return analysistest.end(env)

unknown_dep_group_test = analysistest.make(
    _unknown_dep_group_test_impl,
    config_settings = {
        str(Label("@rules_py//uv/private/constraints/dep_group:dep_group")): "no_such_group",
    },
    expect_failure = True,
)
