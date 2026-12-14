"""The `py_type_checker_toolchain` rule.

Wraps the ty binary that py_library, py_binary and py_test run when type
checking is on (see //py/private/type_check:type_check.bzl). rules_py
registers one per exec platform, downloaded by ty.bzl.
"""

PyTypeCheckerInfo = provider(
    doc = "The type checker. Carried as `ToolchainInfo.type_checker`.",
    fields = {
        "checker": "FilesToRunProvider: the ty executable (exec configuration).",
    },
)

def _no_type_check_impl(_settings, _attr):
    return {"@rules_py//py/private/type_check:type_check_flag": False}

_no_type_check = transition(
    implementation = _no_type_check_impl,
    inputs = [],
    outputs = ["@rules_py//py/private/type_check:type_check_flag"],
)

def _py_type_checker_toolchain_impl(ctx):
    return [platform_common.ToolchainInfo(
        type_checker = PyTypeCheckerInfo(
            checker = ctx.attr.checker[DefaultInfo].files_to_run,
        ),
    )]

py_type_checker_toolchain = rule(
    implementation = _py_type_checker_toolchain_impl,
    cfg = _no_type_check,
    doc = "Defines the type checker that rules_py's type checking runs. The checker is analyzed with type checking off.",
    attrs = {
        "checker": attr.label(
            doc = "The type checker executable.",
            mandatory = True,
            executable = True,
            allow_files = True,
            cfg = "exec",
        ),
    },
)
