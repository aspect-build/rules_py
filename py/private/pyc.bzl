"""Bytecode compilation of first-party sources.

Each `.py` source of a target's own package compiles, in its own action, to
the path CPython looks up on import (`__pycache__/<stem>.<cache tag>.pyc`
beside the source), so the bytecode lands next to its source in runfiles and
image layers without any remapping. Targets expose it as the `pyc` output
group, built only when a consumer requests that group, and as `PycInfo`, which
is what rules read from their deps.
"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN", "PY_TOOLCHAIN")

PYC_OUTPUT_GROUP = "pyc"

PycInfo = provider(
    doc = """Bytecode of a target, for rules that consume it from their deps.

`transitive` is what the `pyc` output group holds, for users who request it
with `--output_groups` or `filegroup(output_group = "pyc")`. `own` is the part
the target's own sources compiled to, so a consumer walking the graph (the image
layer aspect) can put each `.pyc` wherever it puts the source beside it.""",
    fields = {
        "transitive": "depset[File]: bytecode of this target's sources and of its deps.",
        "own": "depset[File]: bytecode of this target's own first-party sources.",
        "precompile": "The precompile mode of an executable, `\"off\"` or `\"pycache\"`; None for a library.",
        "runfiles_without_pyc": "depset[File] | None: an executable's runfiles files without the bytecode it ships in `pycache` mode, for consumers that package sources alone (`py_pex_binary`); None for a library or venv.",
        "tag": "The cache tag (`cpython-313`) of the interpreter this target's bytecode is for; None without a Python toolchain.",
        "runfiles_bytecode": "depset[File] | None: the bytecode an executable ships in its runfiles, its `data`'s included; the image ships exactly this. None for a library or a venv that ships none.",
    },
)

PYC_MODES = ["checked-hash", "unchecked-hash"]

PRECOMPILE_MODES = ["off", "pycache"]

PYC_TOOLCHAINS = [
    config_common.toolchain_type(PY_TOOLCHAIN, mandatory = False),
    config_common.toolchain_type(EXEC_TOOLS_TOOLCHAIN, mandatory = False),
]

PYC_ATTRS = {
    "_pyc_compile": attr.label(
        default = "//py/private:pyc_compile.py",
        allow_single_file = True,
    ),
    "_pyc_invalidation_mode": attr.label(
        default = "//py:pyc_invalidation_mode",
        providers = [BuildSettingInfo],
    ),
}

PRECOMPILE_ATTRS = {
    "precompile": attr.string(
        default = "",
        values = [""] + PRECOMPILE_MODES,
        doc = """Whether the runfiles carry the bytecode of this target's sources and deps.

`"pycache"` adds the `pyc` output group: each first-party source's PEP 3147
`__pycache__/<stem>.<cache tag>.pyc`, beside the source, so imports load it
instead of compiling. `"off"` ships sources alone. Unset (`""`) defers to
`--@rules_py//py:precompile`, which defaults to `"off"`. The bytecode is
compiled by the libraries themselves, so the mode never changes their
configuration. The standard library's bytecode comes with the interpreter
only under `--@rules_py//py:precompile=pycache`; this attribute cannot
change the toolchain's configuration, so `"pycache"` here with the flag
`off` leaves the standard library uncompiled.
""",
    ),
    "_precompile_flag": attr.label(
        default = "//py:precompile",
        providers = [BuildSettingInfo],
    ),
}

def precompile_mode(ctx):
    """The precompile mode of a rule carrying `PRECOMPILE_ATTRS`.

    Args:
        ctx: rule context.

    Returns:
        `"off"` or `"pycache"`: the `precompile` attribute, else the flag.
    """
    return ctx.attr.precompile or ctx.attr._precompile_flag[BuildSettingInfo].value

def data_pyc_of(targets, tag):
    """The `PycInfo` bytecode of `data` targets compiled for the cache tag `tag`.

    `data` is analyzed in the caller's Python configuration; an executable that
    pins another version would ship bytecode its interpreter never reads.

    Args:
        targets: targets that may carry `PycInfo`.
        tag: the cache tag of the executable's interpreter.

    Returns:
        depset of bytecode files.
    """
    return depset(transitive = [
        target[PycInfo].transitive
        for target in targets
        if PycInfo in target and tag and target[PycInfo].tag == tag
    ])

def pyc_of(targets):
    """The `PycInfo` bytecode of `targets`, as one depset.

    Args:
        targets: targets that may carry `PycInfo`.

    Returns:
        depset of bytecode files.
    """
    return depset(transitive = _transitive_pyc(targets))

_PRERELEASE_ABBREVS = {"alpha": "a", "beta": "b", "candidate": "rc"}

def _expected_version(version_info):
    level = getattr(version_info, "releaselevel", None) or "final"
    if level == "final":
        return "{}.{}".format(version_info.major, version_info.minor)
    return "{}.{}.{}{}{}".format(
        version_info.major,
        version_info.minor,
        version_info.micro,
        _PRERELEASE_ABBREVS.get(level, level),
        getattr(version_info, "serial", None) or 0,
    )

def pyc_version(version_info):
    """The version `pyc_compile.py --expect-version` takes for a runtime.

    Args:
        version_info: `interpreter_version_info` of the runtime.

    Returns:
        `MAJOR.MINOR`, or the full version of a prerelease.
    """
    return _expected_version(version_info)

def pyc_compatible(target_version_info, exec_version_info):
    """Whether bytecode compiled by the exec interpreter loads on the target runtime.

    Bytecode is version specific, so a target whose runtime differs from the
    exec-tools interpreter (a `python_version` the exec toolchain does not
    follow, e.g. one set through rules_python) gets no bytecode, and its
    sources ship as they are.

    Args:
        target_version_info: `interpreter_version_info` of the target runtime.
        exec_version_info: `interpreter_version_info` of the exec runtime, or
            None when it does not report one.

    Returns:
        True unless both versions are known and differ.
    """
    if exec_version_info == None:
        return True
    return _expected_version(exec_version_info) == _expected_version(target_version_info)

def _package_relative_path(ctx, src):
    """Path of `src` below the target's package, or None if it lives elsewhere.

    Bazel only lets a target declare outputs below its own package, so sources
    from other packages or repositories are left for the runtime to compile.
    """
    if src.is_directory or src.extension != "py":
        return None
    if src.owner.workspace_name != ctx.label.workspace_name or src.owner.package != ctx.label.package:
        return None
    prefix = paths.join(src.root.path, src.owner.workspace_root, src.owner.package)
    return paths.relativize(src.path, prefix)

def _transitive_pyc(targets):
    return [target[PycInfo].transitive for target in targets if PycInfo in target]

def compile_pyc(ctx, srcs, deps):
    """Declares the bytecode of `srcs` and merges it with that of `deps`.

    Args:
        ctx: rule context of a rule carrying `PYC_ATTRS` and `PYC_TOOLCHAINS`.
        srcs: the target's source files.
        deps: targets whose `PycInfo` bytecode is carried transitively.

    Returns:
        struct with `own`, the depset of the bytecode `srcs` compiled to;
        `all`, that merged with the `PycInfo` bytecode of `deps`; and `tag`,
        the runtime's cache tag or None. `own` and `all` are
        empty of this target's files when no Python toolchain or exec-tools
        toolchain resolved or their versions differ.
    """
    transitive = _transitive_pyc(deps)
    py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
    exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
    runtime = getattr(py_toolchain, "py3_runtime", None) if py_toolchain else None
    exec_runtime = getattr(exec_toolchain, "exec_runtime", None) if exec_toolchain else None
    tag = getattr(runtime, "pyc_tag", None) if runtime else None
    if runtime == None or exec_runtime == None or not tag:
        return struct(own = depset(), all = depset(transitive = transitive), tag = tag)
    if not pyc_compatible(runtime.interpreter_version_info, getattr(exec_runtime, "interpreter_version_info", None)):
        return struct(own = depset(), all = depset(transitive = transitive), tag = tag)

    version = _expected_version(runtime.interpreter_version_info)
    mode = ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value
    direct = []
    for src in srcs:
        relative = _package_relative_path(ctx, src)
        if relative == None:
            continue
        pyc = ctx.actions.declare_file(paths.join(
            paths.dirname(relative),
            "__pycache__",
            "{}.{}.pyc".format(paths.replace_extension(paths.basename(relative), ""), runtime.pyc_tag),
        ))
        args = ctx.actions.args()
        args.add_all(["-S", "-E", "-s", "-B"])
        args.add(ctx.file._pyc_compile)
        args.add("--invalidation-mode", mode)
        args.add("--expect-version", version)
        args.add(src)
        args.add(src.short_path)
        args.add(pyc)
        ctx.actions.run(
            outputs = [pyc],
            inputs = depset([src, ctx.file._pyc_compile], transitive = [exec_runtime.files]),
            executable = exec_runtime.interpreter,
            arguments = [args],
            mnemonic = "PyCompile",
            progress_message = "Compiling {} to bytecode".format(src.short_path),
            execution_requirements = {"supports-path-mapping": "1"},
            toolchain = EXEC_TOOLS_TOOLCHAIN,
        )
        direct.append(pyc)
    return struct(own = depset(direct), all = depset(direct, transitive = transitive), tag = tag)
