"""Analysis tests for the public flag aliases under //py."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

_FlagValuesInfo = provider(
    doc = "Underlying private build setting values and select results observed by a target.",
    fields = {
        "freethreaded": "bool value of //py/private/interpreter:freethreaded",
        "platform_libc": "string value of //uv/private/constraints/platform:platform_libc",
        "platform_version": "string value of //uv/private/constraints/platform:platform_version",
        "selected": "string selected via config_setting on the private build settings",
    },
)

def _flag_observer_impl(ctx):
    return [
        _FlagValuesInfo(
            freethreaded = ctx.attr._freethreaded[BuildSettingInfo].value,
            platform_libc = ctx.attr._platform_libc[BuildSettingInfo].value,
            platform_version = ctx.attr._platform_version[BuildSettingInfo].value,
            selected = ctx.attr.selected,
        ),
    ]

flag_observer = rule(
    implementation = _flag_observer_impl,
    attrs = {
        "selected": attr.string(mandatory = True),
        "_freethreaded": attr.label(default = "//py/private/interpreter:freethreaded"),
        "_platform_libc": attr.label(default = "//uv/private/constraints/platform:platform_libc"),
        "_platform_version": attr.label(default = "//uv/private/constraints/platform:platform_version"),
    },
    provides = [_FlagValuesInfo],
)

def _public_flag_aliases_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_FlagValuesInfo]
    asserts.equals(env, True, info.freethreaded)
    asserts.equals(env, "musl", info.platform_libc)
    asserts.equals(env, "1.2", info.platform_version)
    asserts.equals(env, "matched", info.selected)
    return analysistest.end(env)

public_flag_aliases_test = analysistest.make(
    _public_flag_aliases_test_impl,
    config_settings = {
        str(Label("//py:freethreaded")): True,
        str(Label("//py:platform_libc")): "musl",
        str(Label("//py:platform_version")): "1.2",
    },
)
