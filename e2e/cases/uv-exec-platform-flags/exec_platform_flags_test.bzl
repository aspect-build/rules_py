"""Downstream consumer tests for @rules_py//py:host_platform and target flag scoping."""

load("@bazel_features//:features.bzl", "bazel_features")
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")

_PLATFORM_LIBC_FLAG = "@rules_py//py:platform_libc"
_PLATFORM_VERSION_FLAG = "@rules_py//py:platform_version"
_HOST_PLATFORM = "@rules_py//py:host_platform"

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

def _assert_matches_host_defaults_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_ObservedExecFlagsInfo]
    asserts.equals(env, ctx.attr._host_libc[BuildSettingInfo].value, info.libc)
    asserts.equals(env, ctx.attr._host_version[BuildSettingInfo].value, info.version)
    return analysistest.end(env)

_HOST_DEFAULT_ATTRS = {
    "_host_libc": attr.label(default = Label(_PLATFORM_LIBC_FLAG)),
    "_host_version": attr.label(default = Label(_PLATFORM_VERSION_FLAG)),
}

_musl_with_host_platform_test = analysistest.make(
    _assert_matches_host_defaults_impl,
    attrs = _HOST_DEFAULT_ATTRS,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv-exec-platform-flags:musl_target_platform")),
        ],
        "//command_line_option:host_platform": str(Label(_HOST_PLATFORM)),
        "//command_line_option:extra_execution_platforms": [
            str(Label(_HOST_PLATFORM)),
        ],
    },
)

_glibc_with_host_platform_test = analysistest.make(
    _assert_matches_host_defaults_impl,
    attrs = _HOST_DEFAULT_ATTRS,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv-exec-platform-flags:glibc_target_platform")),
        ],
        "//command_line_option:host_platform": str(Label(_HOST_PLATFORM)),
        "//command_line_option:extra_execution_platforms": [
            str(Label(_HOST_PLATFORM)),
        ],
    },
)

_musl_target_scope_test = analysistest.make(
    _assert_matches_host_defaults_impl,
    attrs = _HOST_DEFAULT_ATTRS,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv-exec-platform-flags:musl_target_platform")),
        ],
    },
)

_glibc_target_scope_test = analysistest.make(
    _assert_matches_host_defaults_impl,
    attrs = _HOST_DEFAULT_ATTRS,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv-exec-platform-flags:glibc_target_platform")),
        ],
    },
)

def _assert_explicit_exec_platform_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[_ObservedExecFlagsInfo]
    asserts.equals(env, "glibc", info.libc)
    asserts.equals(env, "2.35", info.version)
    return analysistest.end(env)

_explicit_exec_platform_wins_test = analysistest.make(
    _assert_explicit_exec_platform_impl,
    config_settings = {
        "//command_line_option:platforms": [
            str(Label("//uv-exec-platform-flags:musl_target_platform")),
        ],
        "//command_line_option:extra_execution_platforms": [
            str(Label("//uv-exec-platform-flags:rbe_exec_platform")),
        ],
    },
)

def uv_exec_platform_flags_test_suite():
    """Declares downstream consumer tests for exec platform flag isolation."""
    libc_flag = str(Label(_PLATFORM_LIBC_FLAG))
    version_flag = str(Label(_PLATFORM_VERSION_FLAG))

    native.platform(
        name = "musl_target_platform",
        flags = [
            "--{}={}".format(libc_flag, "musl"),
            "--{}={}".format(version_flag, "1.0"),
        ],
        parents = ["@platforms//host"],
    )

    native.platform(
        name = "glibc_target_platform",
        flags = [
            "--{}={}".format(libc_flag, "glibc"),
            "--{}={}".format(version_flag, "2.99"),
        ],
        parents = ["@platforms//host"],
    )

    native.platform(
        name = "rbe_exec_platform",
        flags = [
            "--{}={}".format(libc_flag, "glibc"),
            "--{}={}".format(version_flag, "2.35"),
        ],
        parents = ["@platforms//host"],
    )

    exec_flag_tool(name = "exec_tool")

    exec_flag_consumer(
        name = "exec_consumer",
        tool = ":exec_tool",
    )

    _musl_with_host_platform_test(
        name = "musl_with_host_platform_test",
        target_under_test = ":exec_consumer",
    )

    _glibc_with_host_platform_test(
        name = "glibc_with_host_platform_test",
        target_under_test = ":exec_consumer",
    )

    _explicit_exec_platform_wins_test(
        name = "explicit_exec_platform_wins_test",
        target_under_test = ":exec_consumer",
    )

    if bazel_features.rules.merkle_cache_v2:
        _musl_target_scope_test(
            name = "musl_target_scope_test",
            target_under_test = ":exec_consumer",
        )
        _glibc_target_scope_test(
            name = "glibc_target_scope_test",
            target_under_test = ":exec_consumer",
        )
