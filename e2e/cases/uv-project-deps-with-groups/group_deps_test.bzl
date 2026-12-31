"""Tests for group_deps_for() with default, group-only and workspace projects."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load(
    "@pypi_uv_project_deps_group_only//:defs.bzl",
    group_only_deps_for = "group_deps_for",
)
load(
    "@pypi_uv_project_deps_with_groups//:defs.bzl",
    default_deps_for = "group_deps_for",
)
load(
    "@pypi_uv_workspace_members_with_groups//:defs.bzl",
    workspace_deps_for = "group_deps_for",
)

def _package_names(labels):
    return sorted([label.package for label in labels])

def _group_deps_membership_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(env, ["colorama", "iniconfig"], _package_names(default_deps_for("prod")))
    asserts.equals(env, ["colorama", "iniconfig", "pluggy"], _package_names(default_deps_for("dev")))

    asserts.equals(env, ["iniconfig"], _package_names(group_only_deps_for("prod")))
    asserts.equals(env, ["iniconfig", "pluggy"], _package_names(group_only_deps_for("dev")))

    asserts.equals(env, ["colorama", "iniconfig", "pluggy"], _package_names(workspace_deps_for("prod")))

    return unittest.end(env)

group_deps_membership_test = unittest.make(_group_deps_membership_test_impl)
