"""Analysis tests verifying exec-configured tools do not inherit target platform flags."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@rules_py_uv_host//:defs.bzl", "CURRENT_PLATFORM_LIBC", "CURRENT_PLATFORM_VERSION")

FOREIGN_LIBC = "musl" if CURRENT_PLATFORM_LIBC != "musl" else "glibc"
FOREIGN_VERSION = "1.0" if CURRENT_PLATFORM_VERSION != "1.0" else "2.99"

CUSTOM_EXEC_LIBC = "glibc" if FOREIGN_LIBC != "glibc" and CURRENT_PLATFORM_LIBC != "glibc" else (
    "libsystem" if FOREIGN_LIBC != "libsystem" and CURRENT_PLATFORM_LIBC != "libsystem" else "msvc"
)
CUSTOM_EXEC_VERSION = "9.9"

_PLATFORM_LIBC_FLAG = "//uv/private/constraints/platform:platform_libc"
_PLATFORM_VERSION_FLAG = "//uv/private/constraints/platform:platform_version"

_ObservedExecFlagsInfo = provider(
    doc = "Platform flag values observed by an exec-configured tool.",
    fields = {
        "libc": "platform_libc observed by the exec tool",
        "version": "platform_version observed by the exec tool",
    },
)

def _exec_flag_tool_impl(ctx):
    libc = ctx.attr._platform_libc[BuildSettingInfo].value
    version = ctx.attr._platform_version[BuildSettingInfo].value
    exe = ctx.actions.declare_file("{}__{}__{}.sh".format(ctx.label.name, libc, version))
    ctx.actions.write(exe, "#!/bin/sh\nexit 0\n", is_executable = True)
    return [
        DefaultInfo(executable = exe, files = depset([exe])),
    ]

exec_flag_tool = rule(
    implementation = _exec_flag_tool_impl,
    doc = "Executable whose filename encodes the platform_libc and platform_version values it sees.",
    executable = True,
    attrs = {
        "_platform_libc": attr.label(default = Label(_PLATFORM_LIBC_FLAG)),
        "_platform_version": attr.label(default = Label(_PLATFORM_VERSION_FLAG)),
    },
)

def _exec_flag_consumer_impl(ctx):
    basename = ctx.executable.tool.basename.removesuffix(".sh")
    parts = basename.split("__")
    return [
        _ObservedExecFlagsInfo(
            libc = parts[1],
            version = parts[2],
        ),
    ]

exec_flag_consumer = rule(
    implementation = _exec_flag_consumer_impl,
    doc = "Consumes an exec-configured tool and exposes the platform flags it observed.",
    attrs = {
        "tool": attr.label(
            cfg = "exec",
            executable = True,
            mandatory = True,
        ),
    },
    provides = [_ObservedExecFlagsInfo],
)

def _assert_host_flags_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_ObservedExecFlagsInfo]
    asserts.equals(env, CURRENT_PLATFORM_LIBC, info.libc)
    asserts.equals(env, CURRENT_PLATFORM_VERSION, info.version)
    return analysistest.end(env)

exec_tool_with_host_platform_test = analysistest.make(
    _assert_host_flags_test_impl,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv/private/constraints/platform/tests:foreign_target_platform")),
        ],
        "//command_line_option:host_platform": str(Label("//py:host_platform")),
        "//command_line_option:extra_execution_platforms": [
            str(Label("//py:host_platform")),
        ],
    },
)

def _assert_custom_exec_flags_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_ObservedExecFlagsInfo]
    asserts.equals(env, CUSTOM_EXEC_LIBC, info.libc)
    asserts.equals(env, CUSTOM_EXEC_VERSION, info.version)
    return analysistest.end(env)

exec_tool_explicit_exec_platform_wins_test = analysistest.make(
    _assert_custom_exec_flags_test_impl,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv/private/constraints/platform/tests:foreign_target_platform")),
        ],
        "//command_line_option:extra_execution_platforms": [
            str(Label("//uv/private/constraints/platform/tests:custom_exec_platform")),
        ],
    },
)

def exec_platform_flags_test_suite(name = "exec_platform_flags"):
    """Declares fixtures and analysis tests for exec platform flag isolation."""
    libc_flag = str(Label(_PLATFORM_LIBC_FLAG))
    version_flag = str(Label(_PLATFORM_VERSION_FLAG))

    native.platform(
        name = "foreign_target_platform",
        flags = [
            "--{}={}".format(libc_flag, FOREIGN_LIBC),
            "--{}={}".format(version_flag, FOREIGN_VERSION),
        ],
        parents = ["@platforms//host"],
    )

    native.platform(
        name = "custom_exec_platform",
        flags = [
            "--{}={}".format(libc_flag, CUSTOM_EXEC_LIBC),
            "--{}={}".format(version_flag, CUSTOM_EXEC_VERSION),
        ],
        parents = ["@platforms//host"],
    )

    exec_flag_tool(name = "exec_tool")

    exec_flag_consumer(
        name = "exec_consumer",
        tool = ":exec_tool",
    )

    exec_tool_with_host_platform_test(
        name = name + "_with_host_platform_test",
        target_under_test = ":exec_consumer",
    )

    exec_tool_explicit_exec_platform_wins_test(
        name = name + "_explicit_exec_platform_wins_test",
        target_under_test = ":exec_consumer",
    )
