"""Bytecode of a provisioned interpreter's standard library, compiled in a build action.

The interpreter repository only lists the standard library's sources; this
rule compiles them with the exec-tools interpreter of the same version, the
way `compile_pyc` compiles first-party sources. The repository then holds the
same files whichever host fetched it, and the bytecode is an ordinary action
output that remote caches share across hosts.

Each `.py` compiles to the path CPython looks up on import,
`__pycache__/<stem>.<cache tag>.pyc` beside it, so the bytecode lands next to
its source in runfiles and image layers.
"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private:pyc.bzl", "pyc_compatible", "pyc_version")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN")

def _py_stdlib_pyc_impl(ctx):
    version_info = ctx.attr.interpreter_version_info
    exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
    exec_runtime = getattr(exec_toolchain, "exec_runtime", None) if exec_toolchain else None
    exec_version_info = getattr(exec_runtime, "interpreter_version_info", None)
    if exec_runtime == None or not pyc_compatible(
        struct(**version_info),
        pyc_version(exec_version_info) if exec_version_info != None else None,
    ):
        return [DefaultInfo()]

    tag = "cpython-{}{}".format(int(version_info["major"]), int(version_info["minor"]))
    manifest = ctx.actions.args()
    manifest.set_param_file_format("multiline")
    outputs = []
    for src in ctx.files.srcs:
        relative = paths.relativize(src.path, paths.join(src.root.path, src.owner.workspace_root, src.owner.package))
        pyc = ctx.actions.declare_file(paths.join(
            paths.dirname(relative),
            "__pycache__",
            "{}.{}.pyc".format(paths.replace_extension(paths.basename(relative), ""), tag),
        ))
        manifest.add_all([src, src.short_path, pyc])
        outputs.append(pyc)

    manifest_file = ctx.actions.declare_file(ctx.label.name + ".pyc_manifest")
    ctx.actions.write(manifest_file, manifest)

    args = ctx.actions.args()
    args.add_all(["-S", "-E", "-s", "-B"])
    args.add(ctx.file._pyc_compile)
    args.add("--invalidation-mode", ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value)
    args.add("--expect-version", pyc_version(struct(**version_info)))
    args.add("--manifest", manifest_file)
    ctx.actions.run(
        outputs = outputs,
        inputs = depset(ctx.files.srcs + [ctx.file._pyc_compile, manifest_file], transitive = [exec_runtime.files]),
        executable = exec_runtime.interpreter,
        arguments = [args],
        mnemonic = "PyCompileStdlib",
        progress_message = "Compiling the standard library of %{label} to bytecode",
        toolchain = EXEC_TOOLS_TOOLCHAIN,
    )
    return [DefaultInfo(files = depset(outputs))]

py_stdlib_pyc = rule(
    implementation = _py_stdlib_pyc_impl,
    doc = """The `__pycache__` bytecode of a provisioned interpreter's standard library.

Declared by the interpreter repository and reached by its runtime only with
`--@rules_py//py:precompile=pycache` or `sourceless`, so a build without it
never analyzes the rule.""",
    attrs = {
        "srcs": attr.label_list(
            doc = "The standard library's `.py` sources, in this package.",
            allow_files = [".py"],
        ),
        "interpreter_version_info": attr.string_dict(
            doc = "The interpreter's version, as `py_runtime_toolchain` takes it.",
            mandatory = True,
        ),
        "_pyc_compile": attr.label(
            default = "//py/private:pyc_compile.py",
            allow_single_file = True,
        ),
        "_pyc_invalidation_mode": attr.label(
            default = "//py:pyc_invalidation_mode",
            providers = [BuildSettingInfo],
        ),
    },
    toolchains = [config_common.toolchain_type(EXEC_TOOLS_TOOLCHAIN, mandatory = False)],
)
