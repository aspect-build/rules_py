"""A C++ toolchain whose actions carry the env and execution requirements apple_support's Xcode toolchain sets."""

load("@rules_cc//cc:action_names.bzl", "ACTION_NAMES")
load(
    "@rules_cc//cc:cc_toolchain_config_lib.bzl",
    "action_config",
    "env_entry",
    "env_set",
    "feature",
    "tool",
)  # buildifier: disable=deprecated-function
load("@rules_cc//cc/common:cc_common.bzl", "cc_common")
load("@rules_cc//cc/toolchains:cc_toolchain_config_info.bzl", "CcToolchainConfigInfo")

ENV_CC_TOOLCHAIN_ENV = {
    "APPLE_SDK_VERSION_OVERRIDE": "26.1",
    "XCODE_VERSION_OVERRIDE": "26.1.1.17B100",
    "ZERO_AR_DATE": "1",
}

ENV_CC_TOOLCHAIN_EXECUTION_REQUIREMENTS = ["requires-darwin", "supports-xcode-requirements-set"]

_ACTIONS = [
    ACTION_NAMES.c_compile,
    ACTION_NAMES.cpp_compile,
    ACTION_NAMES.cpp_link_executable,
    ACTION_NAMES.cpp_link_dynamic_library,
    ACTION_NAMES.cpp_link_static_library,
]

def _env_cc_toolchain_config_impl(ctx):
    return cc_common.create_cc_toolchain_config_info(
        ctx = ctx,
        toolchain_identifier = "env-cc",
        host_system_name = "local",
        target_system_name = "local",
        target_cpu = "aarch64",
        target_libc = "macosx",
        compiler = "clang",
        abi_version = "unknown",
        abi_libc_version = "unknown",
        action_configs = [
            action_config(
                action_name = action_name,
                enabled = True,
                tools = [tool(
                    path = "/stub/wrapped_clang",
                    execution_requirements = ENV_CC_TOOLCHAIN_EXECUTION_REQUIREMENTS,
                )],
            )
            for action_name in _ACTIONS
        ],
        features = [
            feature(name = "no_legacy_features", enabled = True),
            feature(
                name = "apple_env",
                enabled = True,
                env_sets = [env_set(
                    actions = _ACTIONS,
                    env_entries = [env_entry(key, value) for key, value in ENV_CC_TOOLCHAIN_ENV.items()],
                )],
            ),
        ],
    )

env_cc_toolchain_config = rule(
    implementation = _env_cc_toolchain_config_impl,
    provides = [CcToolchainConfigInfo],
)
