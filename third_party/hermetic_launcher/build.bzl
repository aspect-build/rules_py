"""Builds hermetic_launcher's binaries from its patched sources."""

_EXEC_TOOLS_TOOLCHAIN = "//py/private/toolchain:exec_tools_toolchain_type"

def _launcher_binaries_impl(ctx):
    python = ctx.toolchains[_EXEC_TOOLS_TOOLCHAIN].exec_runtime
    script = [f for f in ctx.files.srcs if f.basename == "build.py"][0]
    ctx.actions.run(
        executable = python.interpreter,
        arguments = [script.path, ctx.outputs.outs[0].dirname],
        env = {
            "HL_CLANG": ctx.file.clang.path,
            "HL_DLLTOOL": ctx.file.dlltool.path,
            "HL_LLD": ctx.file.lld.path,
            "HL_STRIP": ctx.file.strip.path,
        },
        inputs = depset(ctx.files.srcs, transitive = [python.files]),
        tools = [ctx.file.clang, ctx.file.dlltool, ctx.file.lld, ctx.file.strip],
        outputs = ctx.outputs.outs,
        mnemonic = "HermeticLauncherBuild",
        toolchain = _EXEC_TOOLS_TOOLCHAIN,
    )

launcher_binaries = rule(
    implementation = _launcher_binaries_impl,
    attrs = {
        "clang": attr.label(allow_single_file = True, cfg = "exec"),
        "dlltool": attr.label(allow_single_file = True, cfg = "exec"),
        "lld": attr.label(allow_single_file = True, cfg = "exec"),
        "outs": attr.output_list(),
        "srcs": attr.label_list(allow_files = True),
        "strip": attr.label(allow_single_file = True, cfg = "exec"),
    },
    toolchains = [_EXEC_TOOLS_TOOLCHAIN],
)
