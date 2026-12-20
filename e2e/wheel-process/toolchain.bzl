"""Toy toolchain using declared executables and their runfiles."""

def _impl(ctx):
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

toy_toolchain = rule(
    implementation = _impl,
    attrs = {
        "python": attr.label(executable = True, cfg = "exec", mandatory = True),
        "processor": attr.label(executable = True, cfg = "exec", mandatory = True),
    },
)
