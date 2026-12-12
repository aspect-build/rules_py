"""An exec-tools toolchain no target runtime's bytecode can come from, and a test rule that runs under it with the import index on."""

load("//py/private/toolchain:types.bzl", "PY_TOOLCHAIN")

def _skewed_exec_tools_impl(ctx):
    runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
    return [platform_common.ToolchainInfo(exec_runtime = struct(
        interpreter = runtime.interpreter,
        files = runtime.files,
        interpreter_version_info = struct(major = 3, minor = 0, micro = 0, releaselevel = "final", serial = 0),
    ))]

skewed_exec_tools = rule(
    implementation = _skewed_exec_tools_impl,
    doc = "The target interpreter, reporting a Python version no target runtime matches, so `pyc_compatible` refuses it.",
    toolchains = [PY_TOOLCHAIN],
)

def _uncompilable_without_stdlib_pyc_transition_impl(settings, attr):
    return {
        "//command_line_option:extra_toolchains": [str(attr.exec_tools)] + settings["//command_line_option:extra_toolchains"],
        str(Label("//py:experimental_indexed_imports")): True,
        str(Label("//py:precompile")): "off",
    }

_uncompilable_without_stdlib_pyc_transition = transition(
    implementation = _uncompilable_without_stdlib_pyc_transition_impl,
    inputs = ["//command_line_option:extra_toolchains"],
    outputs = [
        "//command_line_option:extra_toolchains",
        str(Label("//py:experimental_indexed_imports")),
        str(Label("//py:precompile")),
    ],
)

def _uncompilable_test_impl(ctx):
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

uncompilable_indexed_test = rule(
    implementation = _uncompilable_test_impl,
    doc = "Runs `binary` with the import index on and `exec_tools` as the exec-tools toolchain.",
    test = True,
    attrs = {
        "binary": attr.label(cfg = _uncompilable_without_stdlib_pyc_transition, executable = True, mandatory = True),
        "exec_tools": attr.label(mandatory = True),
        "_allowlist_function_transition": attr.label(
            default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
        ),
    },
)
