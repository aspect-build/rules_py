"""A toolchain that replaces the compiler of the `pyc` output group."""

PYC_COMPILER_DOC = """Registers a custom compiler for the bytecode of the `pyc` output group.

Without a toolchain of `@rules_py//py:pyc_compiler_toolchain_type`, rules_py
compiles with the exec-tools interpreter and its own `pyc_compile.py`. A
registered one replaces both. Its `compiler` runs once per source with:

    --invalidation-mode MODE --expect-version VERSION SRC DFILE OUT...

`MODE` is `checked-hash` or `unchecked-hash` (PEP 552). `VERSION` is the
target runtime's `MAJOR.MINOR`, or its full version for a prerelease
(`3.14.0rc1`). `SRC` is the source to compile, `DFILE` the path recorded in
its code objects, and each `OUT` a file to write, all with the same PEP 552
hash-based bytecode the target runtime loads: a source's `__pycache__/` and
colocated bytecode come from one run. The compiler must fail rather than
write bytecode for another version.

The compiler cannot be a rules_py `py_binary` or anything else that compiles
bytecode itself: resolving its own `pyc_compiler_toolchain_type` would make a
dependency cycle. Use a native binary, a script, or a wrapper that runs an
interpreter.

`python_version` names the runtime the compiler targets, in the same form as
`VERSION`. A target whose runtime differs gets no bytecode and ships its
sources, as with the default compiler. Left empty, every target is compiled
and the compiler is trusted to refuse a version it cannot serve.

```starlark
load("@rules_py//py:defs.bzl", "py_pyc_compiler_toolchain")

config_setting(
    name = "python_3_12",
    flag_values = {"@rules_py//py:python_version": "3.12"},
)

py_pyc_compiler_toolchain(
    name = "compiler_3_12",
    compiler = ":my_compiler",
    python_version = "3.12",
)

toolchain(
    name = "compiler_3_12_toolchain",
    target_settings = [":python_3_12"],
    toolchain = ":compiler_3_12",
    toolchain_type = "@rules_py//py:pyc_compiler_toolchain_type",
)
```
"""

def _py_pyc_compiler_toolchain_impl(ctx):
    return [platform_common.ToolchainInfo(
        pyc_compiler = struct(
            executable = ctx.attr.compiler[DefaultInfo].files_to_run,
            python_version = ctx.attr.python_version or None,
        ),
    )]

py_pyc_compiler_toolchain = rule(
    doc = PYC_COMPILER_DOC,
    implementation = _py_pyc_compiler_toolchain_impl,
    attrs = {
        "compiler": attr.label(
            doc = "Executable that compiles one source per run to one or more outputs, following the contract above.",
            executable = True,
            cfg = "exec",
            mandatory = True,
        ),
        "python_version": attr.string(
            doc = "The target runtime the compiler writes bytecode for, as `MAJOR.MINOR` or a full prerelease version; empty compiles every target.",
        ),
    },
    provides = [platform_common.ToolchainInfo],
)
