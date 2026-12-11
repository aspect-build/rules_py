"""Builds `pep517_native_whl` variants whose Rust toolchain joins the exec group.

Bazel resolves each execution group independently. The plain `pep517_native_whl`
receives its Rust toolchain through a target-configured `toolchains` label (and a
`cfg = "exec"` sysroot proxy), so under multiple registered execution platforms
that selection can disagree with the platform `TARGET_EXEC_GROUP` picks for the
wheel action. Instances returned by `make_rust_native_whl_rule()` resolve the
Rust toolchain type *inside* `TARGET_EXEC_GROUP`, forcing one platform choice
for the action, its cargo/rustc binaries, and the host std.

The toolchain type label is injected by the caller (sdist_build generates a
three-line .bzl in each sdist's repository): rules_py itself must stay free of
any static `@rules_rust` reference, which would break analysis of every native
sdist build for consumers that declare no rules_rust.
"""

load("//py/private/toolchain:types.bzl", "PY_TOOLCHAIN")
load(
    ":common.bzl",
    "TARGET_EXEC_GROUP",
)
load(
    ":pep517_native_whl.bzl",
    "PEP517_NATIVE_WHL_ATTRS",
    "TARGET_EXEC_GROUP_TYPES",
    "pep517_native_whl_impl",
)

def make_rust_native_whl_rule(rust_toolchain_type, rust_toolchain):
    """Return a `pep517_native_whl` rule resolving Rust tools and sysroots in TARGET_EXEC_GROUP.

    Args:
        rust_toolchain_type: the toolchain type Label (e.g. rules_rust's
            `//rust:toolchain_type`, spelled canonically) resolved inside the
            wheel action's execution group for cargo, rustc, and the target std.
        rust_toolchain: the project's `current_rust_toolchain`-style Label,
            configured with `config.exec(exec_group = TARGET_EXEC_GROUP)` so
            the host std resolves for the exact execution platform running the
            wheel action.

    Returns:
        A rule with `pep517_native_whl`'s attributes whose action sources
        CARGO, RUSTC, RUST_SYSROOT, and RUST_HOST_SYSROOT from the wheel
        execution group as one unified selection.
    """

    def _impl(ctx):
        eg_toolchains = ctx.exec_groups[TARGET_EXEC_GROUP].toolchains
        rust_tc = eg_toolchains[rust_toolchain_type]
        if rust_tc == None:
            fail("{}: no Rust toolchain resolved in {} for toolchain type {}".format(
                ctx.label,
                TARGET_EXEC_GROUP,
                rust_toolchain_type,
            ))
        host_tc = ctx.attr._rust_host_toolchain
        if type(host_tc) == "list":
            host_tc = host_tc[0]
        return pep517_native_whl_impl(
            ctx,
            exec_group_rust_toolchain = rust_tc,
            exec_group_rust_host_toolchain = host_tc,
        )

    return rule(
        implementation = _impl,
        doc = """PEP 517 sdist to platform-specific whl build rule, with the Rust toolchain tied to the wheel action's execution platform.

Identical to `pep517_native_whl`, plus the Rust toolchain type resolves inside
the same execution group the build action runs in, and the host std resolves
for that execution group's platform via `config.exec(exec_group = ...)`, so
cargo, rustc, target std, and host std always come from one consistent selection.

""",
        attrs = PEP517_NATIVE_WHL_ATTRS | {
            "_rust_host_toolchain": attr.label(
                default = rust_toolchain,
                cfg = config.exec(exec_group = TARGET_EXEC_GROUP),
                providers = [platform_common.ToolchainInfo],
            ),
        },
        fragments = ["cpp"],
        toolchains = [
            config_common.toolchain_type(PY_TOOLCHAIN, mandatory = False),
        ],
        exec_groups = {
            TARGET_EXEC_GROUP: exec_group(
                toolchains = TARGET_EXEC_GROUP_TYPES + [
                    config_common.toolchain_type(rust_toolchain_type, mandatory = True),
                ],
            ),
        },
    )
