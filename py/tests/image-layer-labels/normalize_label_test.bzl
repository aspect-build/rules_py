"""Unit tests for `normalize_label` on whl_install repository labels."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//py/private:py_image_layer.bzl", "normalize_label")

def _whl_install_label_test_impl(ctx):
    env = unittest.begin(ctx)
    asserts.equals(
        env,
        "@pip//colorama:colorama",
        normalize_label("@@rules_py++uv+whl_install__images__colorama__0_4_6//:install"),
    )
    asserts.equals(
        env,
        "@pip//cowsay:cowsay",
        normalize_label("@@rules_py++uv+whl_install__runtime.uv_project_name_collision_1093_older__cowsay__5_0//:install"),
    )
    return unittest.end(env)

whl_install_label_test = unittest.make(_whl_install_label_test_impl)

def normalize_label_test_suite(name):
    unittest.suite(name, whl_install_label_test)
