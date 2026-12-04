"""Bytecode compilation of first-party sources.

Each `.py` source of a target's own package compiles, in its own action, to
the path CPython looks up on import (`__pycache__/<stem>.<cache tag>.pyc`
beside the source), so the bytecode lands next to its source in runfiles and
image layers without any remapping. Targets expose it as the `pyc` output
group, built only when a consumer requests that group, and as `PycInfo`, which
is what rules read from their deps.

For the `sourceless` mode a second action compiles each such source to the
legacy colocated `<stem>.pyc`, which CPython imports when the source is
absent; it runs only when a sourceless consumer ships it.
"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private:py_info_interop.bzl", "get_transitive_sources", "has_py_info")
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
        "precompile": "The precompile mode of an executable, `\"off\"`, `\"pycache\"` or `\"sourceless\"`; None for a library.",
        "runfiles_without_pyc": "depset[File] | None: an executable's runfiles files without the bytecode it ships in `pycache` mode, for consumers that package sources alone (`py_pex_binary`); None for a library or venv.",
        "sourceless": "depset[File]: what replaces the import sources of this target and its deps under `sourceless`: each compiled first-party source's colocated `.pyc`, every other source as it is.",
        "sourceless_own": "depset[File]: the part of `sourceless` this target's own sources contribute.",
        "colocated": "dict[str, File]: the colocated `.pyc` of this target's own sources and of its direct deps' own sources, by the runfiles path of the source each replaces; where a sourceless launcher finds its main.",
        "colocated_own": "dict[str, File]: the part of `colocated` this target's own sources contribute.",
    },
)

PYC_MODES = ["checked-hash", "unchecked-hash"]

PRECOMPILE_MODES = ["off", "pycache", "sourceless"]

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
instead of compiling. `"sourceless"` ships, in place of each such source, its
legacy colocated `<stem>.pyc`, so no first-party source is in the runfiles;
sources of other packages, which no target here compiles, ship as they are.
Its bytecode is unoptimized, so `-O` and `PYTHONOPTIMIZE` are refused, and
`bazel coverage` runs it as `"pycache"`, since coverage needs the sources.
`"off"` ships sources alone. Unset (`""`) defers to
`--@rules_py//py:precompile`, which defaults to `"off"`; a test turns a
`"sourceless"` flag into `"pycache"`, since test runners find tests by their
source file names and a sourceless test would pass having run none. The bytecode is
compiled by the libraries themselves, so the mode never changes their
configuration.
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
        `"off"`, `"pycache"` or `"sourceless"`: the `precompile` attribute,
        else the flag, which applies to target configurations only, so exec
        tools stay `"off"` unless their attribute says otherwise;
        `"pycache"` in place of `"sourceless"` under `bazel coverage`, which
        needs the sources, for a rule whose `sourceless_as_pycache` is set,
        and for a test whose `"sourceless"` comes from the flag rather than
        its own attribute.
    """
    mode = ctx.attr.precompile
    from_flag = not mode
    if from_flag:
        mode = "off" if ctx.configuration.is_tool_configuration() else ctx.attr._precompile_flag[BuildSettingInfo].value
    if mode != "sourceless":
        return mode
    if ctx.configuration.coverage_enabled or getattr(ctx.attr, "sourceless_as_pycache", False):
        return "pycache"
    if from_flag and getattr(ctx.attr, "_test_ships_sources", False):
        return "pycache"
    return mode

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

def pyc_output_group(ctx, srcs, deps):
    """Declares the bytecode of `srcs` and merges it with that of `deps`.

    Args:
        ctx: rule context of a rule carrying `PYC_ATTRS` and `PYC_TOOLCHAINS`.
        srcs: the target's source files.
        deps: targets whose `PycInfo` bytecode is carried transitively.

    Returns:
        depset of the bytecode files, without the target's own when no Python
        toolchain or exec-tools toolchain resolved or their versions differ.
    """
    return compile_pyc(ctx, srcs, deps).all

def compile_pyc(ctx, srcs, deps, extra_sources = []):
    """Declares the bytecode of `srcs` and merges it with that of `deps`.

    Args:
        ctx: rule context of a rule carrying `PYC_ATTRS` and `PYC_TOOLCHAINS`.
        srcs: the target's source files.
        deps: targets whose `pyc` output group is carried transitively.
        extra_sources: depsets of further import sources the target ships,
            such as a venv's virtual-resolution sources, kept as they are
            under `sourceless`.

    Returns:
        struct with `own`, the depset of the `__pycache__/` bytecode `srcs`
        compiled to; `all`, that merged with the `pyc` output groups of
        `deps`; and `sourceless`, `sourceless_own` and `colocated`, the
        `PycInfo` fields of the same names. With no Python toolchain or
        exec-tools toolchain, or when their versions differ, nothing
        compiles, and `sourceless` keeps the sources.
    """
    transitive = _transitive_pyc(deps)
    transitive_sourceless = [
        dep[PycInfo].sourceless if PycInfo in dep else get_transitive_sources(dep)
        for dep in deps
        if PycInfo in dep or has_py_info(dep)
    ] + extra_sources
    colocated = {}
    for dep in deps:
        if PycInfo in dep:
            colocated.update(dep[PycInfo].colocated_own)
    runtime_srcs = [src for src in srcs if src.extension != "pyi"]

    py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
    exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
    runtime = getattr(py_toolchain, "py3_runtime", None) if py_toolchain else None
    exec_runtime = getattr(exec_toolchain, "exec_runtime", None) if exec_toolchain else None
    compilable = (
        runtime != None and
        exec_runtime != None and
        getattr(runtime, "pyc_tag", None) and
        pyc_compatible(runtime.interpreter_version_info, getattr(exec_runtime, "interpreter_version_info", None))
    )
    if not compilable:
        sourceless_own = depset(runtime_srcs)
        return struct(
            own = depset(),
            all = depset(transitive = transitive),
            sourceless = depset(transitive = [sourceless_own] + transitive_sourceless),
            sourceless_own = sourceless_own,
            colocated = colocated,
            colocated_own = {},
        )

    version = _expected_version(runtime.interpreter_version_info)
    mode = ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value
    direct = []
    replacing = []
    colocated_own = {}
    for src in runtime_srcs:
        relative = _package_relative_path(ctx, src)
        if relative == None:
            replacing.append(src)
            continue
        stem = paths.replace_extension(paths.basename(relative), "")
        pyc = ctx.actions.declare_file(paths.join(
            paths.dirname(relative),
            "__pycache__",
            "{}.{}.pyc".format(stem, runtime.pyc_tag),
        ))
        _compile(ctx, exec_runtime, src, pyc, mode, version)
        direct.append(pyc)
        legacy = ctx.actions.declare_file(paths.join(paths.dirname(relative), stem + ".pyc"))
        _compile(ctx, exec_runtime, src, legacy, mode, version)
        replacing.append(legacy)
        colocated_own[src.short_path] = legacy
    colocated.update(colocated_own)
    sourceless_own = depset(replacing)
    return struct(
        own = depset(direct),
        all = depset(direct, transitive = transitive),
        sourceless = depset(transitive = [sourceless_own] + transitive_sourceless),
        sourceless_own = sourceless_own,
        colocated = colocated,
        colocated_own = colocated_own,
    )

def make_pyc_info(compiled, precompile = None, runfiles_without_pyc = None):
    """The `PycInfo` of a target whose sources `compile_pyc` compiled.

    Args:
        compiled: the struct `compile_pyc` returned.
        precompile: the target's mode, if it is an executable.
        runfiles_without_pyc: the executable's runfiles files without its
            bytecode, if it is one.

    Returns:
        PycInfo
    """
    return PycInfo(
        transitive = compiled.all,
        own = compiled.own,
        precompile = precompile,
        sourceless = compiled.sourceless,
        sourceless_own = compiled.sourceless_own,
        colocated = compiled.colocated,
        colocated_own = compiled.colocated_own,
        runfiles_without_pyc = runfiles_without_pyc,
    )

def _compile(ctx, exec_runtime, src, out, mode, version):
    args = ctx.actions.args()
    args.add_all(["-S", "-E", "-s", "-B"])
    args.add(ctx.file._pyc_compile)
    args.add("--invalidation-mode", mode)
    args.add("--expect-version", version)
    args.add(src)
    args.add(src.short_path)
    args.add(out)
    ctx.actions.run(
        outputs = [out],
        inputs = depset([src, ctx.file._pyc_compile], transitive = [exec_runtime.files]),
        executable = exec_runtime.interpreter,
        arguments = [args],
        mnemonic = "PyCompile",
        progress_message = "Compiling %{input} to bytecode",
        execution_requirements = {"supports-path-mapping": "1"},
        toolchain = EXEC_TOOLS_TOOLCHAIN,
    )
