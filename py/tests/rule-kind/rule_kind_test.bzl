"""Analysis tests verifying rule kinds and aspect-visible deps on Python executables."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private:py_info.bzl", "PyInfo")

_ConfigProbeInfo = provider(
    doc = "Resolved interpreter and dep_group build settings seen by a dependency target.",
    fields = ["dep_group", "freethreaded", "python_version"],
)

_RuleInspectionInfo = provider(
    doc = "Rule kind and aspect-visible dependency attributes reported by an aspect.",
    fields = ["data_configs", "dep_configs", "dep_labels", "kind", "type_dep_configs", "type_dep_labels"],
)

def _config_probe_library_impl(ctx):
    return [
        PyInfo(
            imports = depset(),
            pyi_imports = depset(),
            transitive_pyi_files = depset(),
            transitive_sources = depset(),
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        _ConfigProbeInfo(
            python_version = ctx.attr._python_version[BuildSettingInfo].value,
            freethreaded = ctx.attr._freethreaded[BuildSettingInfo].value,
            dep_group = ctx.attr._dep_group[BuildSettingInfo].value,
        ),
    ]

config_probe_library = rule(
    doc = "Minimal PyInfo provider recording the Python configuration flags it was analyzed under.",
    implementation = _config_probe_library_impl,
    attrs = {
        "_dep_group": attr.label(default = "//uv/private/constraints/dep_group:dep_group"),
        "_freethreaded": attr.label(default = "//py/private/interpreter:freethreaded"),
        "_python_version": attr.label(default = "//py/private/interpreter:python_version"),
    },
    provides = [PyInfo, _ConfigProbeInfo],
)

def _format_config(dep):
    if _ConfigProbeInfo not in dep:
        return ""
    cfg = dep[_ConfigProbeInfo]
    return "{}:{}:{}".format(cfg.python_version, cfg.freethreaded, cfg.dep_group)

def _inspect_aspect_impl(_target, ctx):
    data = getattr(ctx.rule.attr, "data", [])
    deps = getattr(ctx.rule.attr, "deps", [])
    type_deps = getattr(ctx.rule.attr, "type_deps", [])
    return [
        _RuleInspectionInfo(
            kind = ctx.rule.kind,
            dep_labels = [dep.label.name for dep in deps],
            type_dep_labels = [dep.label.name for dep in type_deps],
            data_configs = [_format_config(dep) for dep in data if _ConfigProbeInfo in dep],
            dep_configs = [_format_config(dep) for dep in deps if _ConfigProbeInfo in dep],
            type_dep_configs = [_format_config(dep) for dep in type_deps if _ConfigProbeInfo in dep],
        ),
    ]

_inspect_aspect = aspect(
    doc = "Captures ctx.rule.kind and aspect-visible deps/type_deps.",
    implementation = _inspect_aspect_impl,
)

def _rule_kind_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    info = target[_RuleInspectionInfo]
    asserts.equals(env, ctx.attr.expected_kind, info.kind)
    for dep_name in ctx.attr.expected_deps:
        asserts.true(
            env,
            dep_name in info.dep_labels,
            "expected {} in ctx.rule.attr.deps, got {}".format(dep_name, info.dep_labels),
        )
    for dep_name in ctx.attr.expected_type_deps:
        asserts.true(
            env,
            dep_name in info.type_dep_labels,
            "expected {} in ctx.rule.attr.type_deps, got {}".format(dep_name, info.type_dep_labels),
        )
    if ctx.attr.expected_dep_config:
        asserts.equals(env, [ctx.attr.expected_dep_config], info.dep_configs)
    if ctx.attr.expected_type_dep_config:
        asserts.equals(env, [ctx.attr.expected_type_dep_config], info.type_dep_configs)
    if ctx.attr.expect_data_matches_caller:
        caller_config = "{}:{}:{}".format(
            ctx.attr._python_version[BuildSettingInfo].value,
            ctx.attr._freethreaded[BuildSettingInfo].value,
            ctx.attr._dep_group[BuildSettingInfo].value,
        )
        asserts.equals(env, [caller_config], info.data_configs)
    return analysistest.end(env)

rule_kind_test = analysistest.make(
    _rule_kind_test_impl,
    attrs = {
        "expect_data_matches_caller": attr.bool(default = False),
        "expected_dep_config": attr.string(default = ""),
        "expected_deps": attr.string_list(default = []),
        "expected_kind": attr.string(mandatory = True),
        "expected_type_dep_config": attr.string(default = ""),
        "expected_type_deps": attr.string_list(default = []),
        "_dep_group": attr.label(default = "//uv/private/constraints/dep_group:dep_group"),
        "_freethreaded": attr.label(default = "//py/private/interpreter:freethreaded"),
        "_python_version": attr.label(default = "//py/private/interpreter:python_version"),
    },
    extra_target_under_test_aspects = [_inspect_aspect],
)
