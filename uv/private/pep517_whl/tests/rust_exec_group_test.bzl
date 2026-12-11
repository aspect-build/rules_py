"""Analysis tests for make_rust_native_whl_rule's unified TARGET_EXEC_GROUP Rust selection."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//uv/private/pep517_whl:rust_native_whl.bzl", "make_rust_native_whl_rule")

_FAKE_RUST_TOOLCHAIN_TYPE = Label("//uv/private/pep517_whl/tests:fake_rust_toolchain_type")
_FAKE_CURRENT_RUST_TOOLCHAIN = Label("//uv/private/pep517_whl/tests:fake_current_rust_toolchain")

pep517_rust_native_whl_fixture = make_rust_native_whl_rule(
    _FAKE_RUST_TOOLCHAIN_TYPE,
    _FAKE_CURRENT_RUST_TOOLCHAIN,
)

def _fake_rust_toolchain_provider_impl(ctx):
    marker = ctx.actions.declare_file("{}_std.rlib".format(ctx.label.name))
    ctx.actions.write(marker, ctx.attr.sysroot_path)
    tvi = platform_common.TemplateVariableInfo({
        "CARGO": ctx.attr.cargo_path,
        "RUSTC": ctx.attr.rustc_path,
        "RUST_SYSROOT": ctx.attr.sysroot_path,
    })
    return [
        DefaultInfo(files = depset([marker])),
        platform_common.ToolchainInfo(
            sysroot = ctx.attr.sysroot_path,
            all_files = depset([marker]),
            make_variables = tvi,
        ),
        tvi,
    ]

fake_rust_toolchain_provider = rule(
    implementation = _fake_rust_toolchain_provider_impl,
    attrs = {
        "cargo_path": attr.string(mandatory = True),
        "rustc_path": attr.string(mandatory = True),
        "sysroot_path": attr.string(mandatory = True),
    },
)

def _fake_current_rust_toolchain_impl(ctx):
    tc = ctx.toolchains[_FAKE_RUST_TOOLCHAIN_TYPE]
    providers = [
        DefaultInfo(files = tc.all_files),
        tc,
    ]
    if getattr(tc, "make_variables", None) != None:
        providers.append(tc.make_variables)
    return providers

fake_current_rust_toolchain = rule(
    implementation = _fake_current_rust_toolchain_impl,
    toolchains = [_FAKE_RUST_TOOLCHAIN_TYPE],
)

_RUST_EXEC_GROUP_CONFIG = {
    "//command_line_option:platforms": [
        str(Label("//uv/private/pep517_whl/tests:cross_target_platform")),
    ],
    "//command_line_option:extra_execution_platforms": [
        str(Label("//uv/private/pep517_whl/tests:rust_default_exec_platform")),
        str(Label("//uv/private/pep517_whl/tests:rust_wheel_exec_platform")),
    ],
    "//command_line_option:extra_toolchains": [
        str(Label("//uv/private/pep517_whl/tests:rust_tc_default_host")),
        str(Label("//uv/private/pep517_whl/tests:rust_tc_wheel_host")),
        str(Label("//uv/private/pep517_whl/tests:rust_tc_wheel_to_target")),
        str(Label("//uv/private/pep517_whl/tests:env_cc_toolchain")),
    ],
}

def _rust_exec_group_selection_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    actions = [a for a in target.actions if a.mnemonic == "PySdistNativeBuild"]
    asserts.equals(env, 1, len(actions), "expected one PySdistNativeBuild action")
    if actions:
        action_env = actions[0].env
        asserts.equals(env, "/wheel_exec/cargo", action_env.get("CARGO"))
        asserts.equals(env, "/wheel_exec/rustc", action_env.get("RUSTC"))
        asserts.equals(env, "/wheel_exec/target_sysroot", action_env.get("RULES_PY_RUST_SYSROOT"))
        asserts.equals(
            env,
            "/wheel_exec/host_sysroot",
            action_env.get("RULES_PY_RUST_HOST_SYSROOT"),
            "host std must follow TARGET_EXEC_GROUP's execution platform, not the default exec platform",
        )
        asserts.equals(env, "-C opt-level=2", action_env.get("RUSTFLAGS"))
        input_names = [f.basename for f in actions[0].inputs.to_list()]
        asserts.true(
            env,
            "__rust_tc_wheel_to_target_impl_std.rlib" in input_names,
            "target std files must be action inputs; got: {}".format(input_names),
        )
        asserts.true(
            env,
            "__rust_tc_wheel_host_impl_std.rlib" in input_names,
            "host std files from TARGET_EXEC_GROUP exec platform must be action inputs; got: {}".format(input_names),
        )
        asserts.false(
            env,
            "__rust_tc_default_host_impl_std.rlib" in input_names,
            "default exec platform std files must not leak into wheel action inputs",
        )
    return analysistest.end(env)

rust_exec_group_selection_test = analysistest.make(
    _rust_exec_group_selection_test_impl,
    config_settings = _RUST_EXEC_GROUP_CONFIG,
)

def _rust_conflict_toolchain_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "exports Rust toolchain variable(s)")
    return analysistest.end(env)

rust_exec_group_conflict_toolchain_test = analysistest.make(
    _rust_conflict_toolchain_test_impl,
    expect_failure = True,
    config_settings = _RUST_EXEC_GROUP_CONFIG,
)

def _rust_conflict_env_test_impl(ctx):
    env = analysistest.begin(ctx)
    asserts.expect_failure(env, "sets Rust toolchain variable(s)")
    return analysistest.end(env)

rust_exec_group_conflict_env_test = analysistest.make(
    _rust_conflict_env_test_impl,
    expect_failure = True,
    config_settings = _RUST_EXEC_GROUP_CONFIG,
)
