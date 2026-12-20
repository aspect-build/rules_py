"""Analysis tests for the default arm of a hub's compatible_with()."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")

_DEP_GROUP = str(Label("@rules_py//uv/private/constraints/dep_group:dep_group"))

def _unknown_dep_group_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, 'dep_group "no_such_group" is not defined by any hub; @pypi_arch_alias_marker defines: arch_alias_marker; all hubs define: ')
    asserts.expect_failure(env, "single_project_hub")
    asserts.expect_failure(env, "or a --@<hub>//dep_group flag, including one in .bazelrc.")
    return analysistest.end(env)

unknown_dep_group_test = analysistest.make(
    _unknown_dep_group_test_impl,
    config_settings = {_DEP_GROUP: "no_such_group"},
    expect_failure = True,
)

def _foreign_dep_group_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.equals(
        env,
        ctx.attr._incompatible[platform_common.ConstraintValueInfo],
        analysistest.target_under_test(env)[platform_common.ConstraintValueInfo],
    )
    return analysistest.end(env)

foreign_dep_group_test = analysistest.make(
    _foreign_dep_group_test_impl,
    attrs = {"_incompatible": attr.label(default = "@platforms//:incompatible")},
    config_settings = {_DEP_GROUP: "single_project_hub"},
)
