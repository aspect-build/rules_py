"""Test helper rules wrapping foreign PyInfo targets."""

load("@rules_python//python:py_info.bzl", RulesPythonPyInfo = "PyInfo")

def _opt_compilation_mode_transition_impl(_settings, _attr):
    return {"//command_line_option:compilation_mode": "opt"}

_opt_compilation_mode_transition = transition(
    implementation = _opt_compilation_mode_transition_impl,
    inputs = [],
    outputs = ["//command_line_option:compilation_mode"],
)

def _split_compilation_mode_transition_impl(_settings, _attr):
    return {
        "opt": {"//command_line_option:compilation_mode": "opt"},
        "dbg": {"//command_line_option:compilation_mode": "dbg"},
    }

_split_compilation_mode_transition = transition(
    implementation = _split_compilation_mode_transition_impl,
    inputs = [],
    outputs = ["//command_line_option:compilation_mode"],
)

def _forward_providers(target):
    return [
        DefaultInfo(
            files = target[DefaultInfo].files,
            runfiles = target[DefaultInfo].default_runfiles,
        ),
        target[RulesPythonPyInfo],
    ]

def _proxy_impl(ctx):
    actual = ctx.attr.actual
    target = actual[0] if type(actual) == "list" else actual
    return _forward_providers(target)

def _split_proxy_forwarding_opt_only_impl(ctx):
    return _forward_providers(ctx.split_attr.actual["opt"])

def _non_label_dep_attr_impl(ctx):
    return _forward_providers(ctx.attr.source)

foreign_proxy = rule(
    implementation = _proxy_impl,
    attrs = {
        "actual": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_transition_proxy = rule(
    implementation = _proxy_impl,
    attrs = {
        "actual": attr.label(
            cfg = _opt_compilation_mode_transition,
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_split_transition_proxy = rule(
    implementation = _split_proxy_forwarding_opt_only_impl,
    attrs = {
        "actual": attr.label(
            cfg = _split_compilation_mode_transition,
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_string_actual_library = rule(
    implementation = _non_label_dep_attr_impl,
    attrs = {
        "actual": attr.string(mandatory = True),
        "source": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_string_list_actual_library = rule(
    implementation = _non_label_dep_attr_impl,
    attrs = {
        "actual": attr.string_list(mandatory = True),
        "source": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_string_list_deps_library = rule(
    implementation = _non_label_dep_attr_impl,
    attrs = {
        "deps": attr.string_list(mandatory = True),
        "source": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_string_pyi_deps_library = rule(
    implementation = _non_label_dep_attr_impl,
    attrs = {
        "pyi_deps": attr.string(mandatory = True),
        "source": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
    },
    provides = [RulesPythonPyInfo],
)

foreign_string_type_deps_library = rule(
    implementation = _non_label_dep_attr_impl,
    attrs = {
        "source": attr.label(
            mandatory = True,
            providers = [RulesPythonPyInfo],
        ),
        "type_deps": attr.string(mandatory = True),
    },
    provides = [RulesPythonPyInfo],
)
