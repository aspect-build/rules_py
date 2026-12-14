"""Analysis tests for //py:wheel_process.bzl and //py:experimental.bzl compatibility."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@rules_python//python:packaging.bzl", "PyWheelInfo")
load(
    "//py:experimental.bzl",
    _exp_toolchain_type = "WHEEL_PROCESSOR_TOOLCHAIN_TYPE",
    _exp_wheel_process = "py_wheel_process",
)
load(
    "//py:wheel_process.bzl",
    "WHEEL_PROCESSOR_TOOLCHAIN_TYPE",
    "WheelProcessorToolchainInfo",
    "py_wheel_process",
)

def _legacy_toolchain_impl(ctx):
    python = ctx.attr.python[DefaultInfo]
    processor = ctx.attr.processor[DefaultInfo]
    return [platform_common.ToolchainInfo(
        tools = {
            "python": python.files_to_run.executable,
            "wheel_processor": processor.files_to_run.executable,
        },
        files = depset(transitive = [python.files, processor.files]),
        runfiles = [python.files_to_run, processor.files_to_run],
    )]

legacy_untyped_toolchain = rule(
    implementation = _legacy_toolchain_impl,
    attrs = {
        "python": attr.label(executable = True, cfg = "exec", mandatory = True),
        "processor": attr.label(executable = True, cfg = "exec", mandatory = True),
    },
)

def _stub_exec_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.write(out, "#!/bin/sh\nexit 0\n", is_executable = True)
    return [DefaultInfo(executable = out)]

stub_executable = rule(
    implementation = _stub_exec_impl,
    executable = True,
)

def _stub_single_file_impl(ctx):
    out = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(out, "#!/bin/sh\nexit 0\n")
    return [DefaultInfo(files = depset([out]))]

stub_single_file = rule(
    implementation = _stub_single_file_impl,
)

def _stub_wheel_impl(ctx):
    whl = ctx.actions.declare_file(ctx.label.name + "-1.0.0-py3-none-any.whl")
    name_file = ctx.actions.declare_file(ctx.label.name + ".name")
    ctx.actions.write(whl, "")
    ctx.actions.write(name_file, whl.basename + "\n")
    return [
        DefaultInfo(files = depset([whl])),
        PyWheelInfo(wheel = whl, name_file = name_file),
    ]

stub_wheel = rule(
    implementation = _stub_wheel_impl,
    provides = [PyWheelInfo],
)

def _toolchain_info_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    tc = target[platform_common.ToolchainInfo]
    asserts.true(env, hasattr(tc, "wheel_processor"), "ToolchainInfo must carry wheel_processor")
    info = tc.wheel_processor
    asserts.equals(env, ["python", "wheel_processor"], sorted(info.tools.keys()))
    asserts.equals(env, "stub_python", info.tools["python"].basename)
    asserts.equals(env, "single_shim.sh", info.tools["wheel_processor"].basename)
    asserts.equals(env, 1, len(info.runfiles))
    asserts.equals(env, "stub_python", info.runfiles[0].executable.basename)
    file_names = [f.basename for f in info.files.to_list()]
    asserts.true(env, "stub_python" in file_names, "executable missing from files depset")
    asserts.true(env, "single_shim.sh" in file_names, "single-file shim missing from files depset")
    asserts.equals(env, py_wheel_process, _exp_wheel_process)
    asserts.equals(env, WHEEL_PROCESSOR_TOOLCHAIN_TYPE, _exp_toolchain_type)
    asserts.true(env, WheelProcessorToolchainInfo != None)
    return analysistest.end(env)

toolchain_info_test = analysistest.make(_toolchain_info_test_impl)

def _wheel_process_action_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    asserts.true(env, PyWheelInfo in target, "py_wheel_process must provide PyWheelInfo")
    actions = analysistest.target_actions(env)
    wheel_actions = [a for a in actions if a.mnemonic == "PyWheelProcess"]
    asserts.equals(env, 1, len(wheel_actions))
    asserts.equals(env, "315532800", wheel_actions[0].env.get("SOURCE_DATE_EPOCH"))
    return analysistest.end(env)

wheel_process_typed_test = analysistest.make(
    _wheel_process_action_test_impl,
    config_settings = {
        "//command_line_option:extra_toolchains": [
            "//py/tests/wheel-process:typed_toolchain",
        ],
    },
)

wheel_process_legacy_test = analysistest.make(
    _wheel_process_action_test_impl,
    config_settings = {
        "//command_line_option:extra_toolchains": [
            "//py/tests/wheel-process:legacy_toolchain",
        ],
    },
)

def _missing_role_failure_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, ctx.attr.expected_error)
    return analysistest.end(env)

missing_role_failure_test = analysistest.make(
    _missing_role_failure_test_impl,
    attrs = {"expected_error": attr.string(mandatory = True)},
    expect_failure = True,
    config_settings = {
        "//command_line_option:extra_toolchains": [
            "//py/tests/wheel-process:incomplete_toolchain",
        ],
    },
)
