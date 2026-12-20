"""Bytecode compilation of first-party sources.

Each `.py` source of a target's own package compiles, in its own action, to
the path CPython looks up on import (`__pycache__/<stem>.<cache tag>.pyc`
beside the source), so the bytecode lands next to its source in runfiles and
image layers without any remapping. Targets expose it as the `pyc` output
group, built only when a consumer requests that group, and as `PycInfo`, which
is what rules read from their deps.

The same action also writes the legacy colocated `<stem>.pyc`, which CPython
imports when the source is absent and the `sourceless` mode ships: both files
hold the same bytecode, and the action runs only when a consumer requests
either.
"""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo", "get_py_info", "get_transitive_sources", "has_py_info")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN", "PYC_COMPILER_TOOLCHAIN", "PY_TOOLCHAIN")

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
        "validations": "depset[File]: stamps proving that bytecode reused from another ruleset in this target and its deps is checked-hash; a launcher that ships bytecode puts them in its `_validation` output group.",
        "tag": "The cache tag (`cpython-313`) of the interpreter this target's bytecode is for; None without a Python toolchain.",
        "runfiles_bytecode": "depset[File] | None: the bytecode an executable ships in its runfiles, its `data`'s included; the image ships exactly this. None for a library or a venv that ships none.",
    },
)

LegacyPycInfo = provider(
    doc = """The `PycInfo` `pyc_aspect` gives a @rules_python target.

A provider of its own, since the aspect also reaches rules_py targets, which
carry `PycInfo` already; read either through `pyc_info`.""",
    fields = {
        "info": "PycInfo | None: the target's bytecode; None on a rules_py target.",
    },
)

def pyc_info(target):
    """The `PycInfo` of `target`, its own or the one `pyc_aspect` gave it.

    Args:
        target: a dependency.

    Returns:
        PycInfo, or None.
    """
    if PycInfo in target:
        return target[PycInfo]
    if LegacyPycInfo in target:
        return target[LegacyPycInfo].info
    return None

PYC_MODES = ["checked-hash", "unchecked-hash"]

PRECOMPILE_MODES = ["off", "pycache", "sourceless"]

PYC_TOOLCHAINS = [
    config_common.toolchain_type(PY_TOOLCHAIN, mandatory = False),
    config_common.toolchain_type(EXEC_TOOLS_TOOLCHAIN, mandatory = False),
    config_common.toolchain_type(PYC_COMPILER_TOOLCHAIN, mandatory = False),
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
Its bytecode is compiled unoptimized (`optimize=0`), so `-O` and
`PYTHONOPTIMIZE` do not take effect on sourceless modules (Python still loads
the colocated `.pyc`), and `bazel coverage` runs it as `"pycache"`, since
coverage needs the sources.
Deps that carry only @rules_python's `PyInfo` (a @rules_python `py_library`,
a `py_proto_library`) compile too, reusing bytecode they already declare at
the same paths; they keep their sources, so `"sourceless"` ships their
bytecode beside them. Under
`--@rules_py//py:pyc_invalidation_mode=checked-hash` such reused bytecode
must be checked-hash, which a validation action checks.
`"off"` ships sources alone. Unset (`""`) defers to
`--@rules_py//py:precompile`, which defaults to `"off"`; tests and
`py_pex_binary` targets turn a `"sourceless"` flag into `"pycache"`, since
test runners find tests by source file names and a PEX packages sources, while
explicit `precompile = "sourceless"` on a `py_pex_binary`'s binary fails
analysis. The bytecode is
compiled by the libraries themselves, so the mode never changes their
configuration. The standard library's bytecode comes with the interpreter
only under `--@rules_py//py:precompile=pycache` or `sourceless`; this attribute
cannot change the toolchain's configuration, so setting it here with the flag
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
        `"off"`, `"pycache"` or `"sourceless"`: the `precompile` attribute,
        else the flag, with `"sourceless"` applying to target configurations
        only so exec tools stay `"off"` under `"sourceless"` (while `"pycache"`
        reaches exec tools too); `"pycache"` in place of `"sourceless"` under
        `bazel coverage`, which needs the sources, for a rule whose
        `sourceless_as_pycache` is set, and for a test whose `"sourceless"`
        comes from the flag rather than its own attribute.
    """
    mode = ctx.attr.precompile
    from_flag = not mode
    if from_flag:
        mode = ctx.attr._precompile_flag[BuildSettingInfo].value
        if mode == "sourceless" and ctx.configuration.is_tool_configuration():
            mode = "off"
    if mode != "sourceless":
        return mode
    if ctx.configuration.coverage_enabled or getattr(ctx.attr, "sourceless_as_pycache", False):
        return "pycache"
    if from_flag and getattr(ctx.attr, "_test_ships_sources", False):
        return "pycache"
    return mode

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
    infos = [pyc_info(target) for target in targets]
    return depset(transitive = [info.transitive for info in infos if info and tag and info.tag == tag])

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

def pyc_compatible(target_version_info, compiler_version):
    """Whether bytecode from a compiler targeting `compiler_version` loads on the target runtime.

    Bytecode is version specific, so a target whose runtime differs from the
    one the compiler serves (the exec-tools interpreter's, for the default
    compiler: a `python_version` the exec toolchain does not follow, e.g. one
    set through rules_python) gets no bytecode, and its sources ship as they
    are.

    Args:
        target_version_info: `interpreter_version_info` of the target runtime.
        compiler_version: the runtime the compiler targets, as `MAJOR.MINOR`
            or a full prerelease version, or None when unknown.

    Returns:
        True unless the compiler's version is known and differs.
    """
    return compiler_version == None or compiler_version == _expected_version(target_version_info)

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
    infos = [pyc_info(target) for target in targets]
    return [info.transitive for info in infos if info]

def compile_pyc(ctx, srcs, deps, existing = {}, retain_sources = False, compilable = None):
    """Declares the bytecode of `srcs` and merges it with that of `deps`.

    The compiler is a registered `py_pyc_compiler_toolchain` if there is one,
    else the exec-tools interpreter running `pyc_compile.py`.

    Args:
        ctx: rule context of a rule carrying `PYC_ATTRS` and `PYC_TOOLCHAINS`.
        srcs: the target's source files.
        deps: targets whose `PycInfo` bytecode is carried transitively.
        existing: bytecode the target already declares, by short path; a
            path found here is reused instead of compiled again, which would
            declare a second action for the same output.
        retain_sources: whether the target ships its sources whatever the
            mode (a @rules_python target keeps them in its own runfiles):
            `sourceless` then carries each source with its `__pycache__/`
            bytecode beside it, and no colocated `.pyc` is declared.
        compilable: predicate over a source; a source it rejects is neither
            compiled nor reused and ships as it is, staying in `sourceless`.

    Returns:
        struct with `own`, the depset of the `__pycache__/` bytecode `srcs`
        compiled to; `all`, that merged with the `PycInfo` bytecode of
        `deps`; `sourceless`, `sourceless_own`, `colocated` and
        `validations`, the `PycInfo` fields of the same names (without this
        target's own stamp); `reused`, the files taken from `existing`; and
        `tag`, the runtime's cache tag or None.
        With no Python toolchain or exec-tools toolchain nothing compiles,
        and `sourceless` keeps the sources; when their versions differ only
        `existing` bytecode is reused and the other sources stay as they are.
    """
    transitive = _transitive_pyc(deps)
    dep_infos = [(dep, pyc_info(dep)) for dep in deps]
    transitive_sourceless = [
        info.sourceless if info else get_transitive_sources(dep)
        for dep, info in dep_infos
        if info or has_py_info(dep)
    ]
    colocated = {}
    for _, info in dep_infos:
        if info:
            colocated.update(info.colocated_own)
    validations = depset(transitive = [info.validations for _, info in dep_infos if info])
    runtime_srcs = [src for src in srcs if src.extension != "pyi"]

    py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
    runtime = getattr(py_toolchain, "py3_runtime", None) if py_toolchain else None
    compiler = _compiler(ctx)
    tag = getattr(runtime, "pyc_tag", None) if runtime else None
    if runtime == None or compiler == None or not tag:
        sourceless_own = depset(runtime_srcs)
        return struct(
            own = depset(),
            all = depset(transitive = transitive),
            sourceless = depset(transitive = [sourceless_own] + transitive_sourceless),
            sourceless_own = sourceless_own,
            colocated = colocated,
            colocated_own = {},
            validations = validations,
            reused = [],
            tag = tag,
        )

    version = _expected_version(runtime.interpreter_version_info)
    compiles = pyc_compatible(runtime.interpreter_version_info, compiler.python_version)
    mode = ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value
    direct = []
    replacing = []
    reused = []
    colocated_own = {}
    for src in runtime_srcs:
        relative = _package_relative_path(ctx, src)
        if relative == None or (compilable != None and not compilable(src)):
            replacing.append(src)
            continue
        stem = paths.replace_extension(paths.basename(relative), "")
        pycache = paths.join(paths.dirname(relative), "__pycache__", "{}.{}.pyc".format(stem, runtime.pyc_tag))
        pyc = existing.get(paths.join(paths.dirname(src.short_path), "__pycache__", paths.basename(pycache)))
        if pyc == None and not compiles:
            replacing.append(src)
            continue
        legacy = existing.get(paths.join(paths.dirname(src.short_path), stem + ".pyc"))
        outs = []
        if pyc != None:
            reused.append(pyc)
        else:
            pyc = ctx.actions.declare_file(pycache)
            outs.append(pyc)

        if legacy == None and compiles and (outs or not retain_sources):
            legacy = ctx.actions.declare_file(paths.join(paths.dirname(relative), stem + ".pyc"))
            outs.append(legacy)
        if outs:
            _compile(ctx, compiler, src, outs, mode, version)
        direct.append(pyc)
        if retain_sources or legacy == None:
            replacing.extend([src, pyc])
            continue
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
        validations = validations,
        reused = reused,
        tag = tag,
    )

def compile_sourceless_module(ctx, src, out_path):
    """Compiles a module a rule generated to colocated bytecode at `out_path`.

    For the Python modules a `sourceless` venv generates for itself, which
    ship as bytecode like every compiled source.

    Args:
        ctx: rule context of a rule carrying `PYC_ATTRS` and `PYC_TOOLCHAINS`.
        src: the generated `.py`.
        out_path: the `.pyc` to declare, relative to the package.

    Returns:
        The declared `.pyc`, or None, declaring nothing, when nothing can
        compile for the target runtime; the caller then ships `src` as it is,
        as `compile_pyc` does.
    """
    py_toolchain = ctx.toolchains[PY_TOOLCHAIN]
    runtime = getattr(py_toolchain, "py3_runtime", None) if py_toolchain else None
    compiler = _compiler(ctx)
    if (
        runtime == None or
        compiler == None or
        not getattr(runtime, "pyc_tag", None) or
        not pyc_compatible(runtime.interpreter_version_info, compiler.python_version)
    ):
        return None
    out = ctx.actions.declare_file(out_path)
    _compile(
        ctx,
        compiler,
        src,
        [out],
        ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value,
        _expected_version(runtime.interpreter_version_info),
    )
    return out

def make_pyc_info(compiled, precompile = None, runfiles_without_pyc = None, validations = [], runfiles_bytecode = None):
    """The `PycInfo` of a target whose sources `compile_pyc` compiled.

    Args:
        compiled: the struct `compile_pyc` returned.
        precompile: the target's mode, if it is an executable.
        runfiles_without_pyc: the executable's runfiles files without its
            bytecode, if it is one.
        validations: this target's own stamps, added to its deps'.
        runfiles_bytecode: the bytecode the executable ships in its
            runfiles, if it ships any.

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
        validations = depset(validations, transitive = [compiled.validations]),
        tag = compiled.tag,
        runfiles_bytecode = runfiles_bytecode,
    )

def _compiler(ctx):
    """The compiler of the `pyc` output group, or None when none resolved.

    A registered `py_pyc_compiler_toolchain` wins; otherwise the exec-tools
    interpreter runs `pyc_compile.py`. `python_version` is the runtime its
    bytecode targets, None when unknown.
    """
    custom = ctx.toolchains[PYC_COMPILER_TOOLCHAIN]
    if custom:
        return struct(
            executable = custom.pyc_compiler.executable,
            prefix = [],
            inputs = depset(),
            python_version = custom.pyc_compiler.python_version,
            toolchain = PYC_COMPILER_TOOLCHAIN,
        )
    exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
    exec_runtime = getattr(exec_toolchain, "exec_runtime", None) if exec_toolchain else None
    if exec_runtime == None:
        return None
    exec_version_info = getattr(exec_runtime, "interpreter_version_info", None)
    return struct(
        executable = exec_runtime.interpreter,
        prefix = ["-S", "-E", "-s", "-B", ctx.file._pyc_compile],
        inputs = depset([ctx.file._pyc_compile], transitive = [exec_runtime.files]),
        python_version = _expected_version(exec_version_info) if exec_version_info != None else None,
        toolchain = EXEC_TOOLS_TOOLCHAIN,
    )

def _compile(ctx, compiler, src, outs, mode, version):
    """Compiles `src` once and writes the same bytecode to each of `outs`.

    The `__pycache__/` and colocated bytecode of a source are identical; one
    action declaring both keeps the action graph the size of a single mode's.
    """
    args = ctx.actions.args()
    args.add_all(compiler.prefix)
    args.add("--invalidation-mode", mode)
    args.add("--expect-version", version)
    args.add(src)
    args.add(src.short_path)
    args.add_all(outs)
    ctx.actions.run(
        outputs = outs,
        inputs = depset([src], transitive = [compiler.inputs]),
        executable = compiler.executable,
        arguments = [args],
        mnemonic = "PyCompile",
        progress_message = "Compiling {} to bytecode".format(src.short_path),
        execution_requirements = {"supports-path-mapping": "1"},
        toolchain = compiler.toolchain,
    )

def _check_reused(ctx, reused):
    """A stamp proving that bytecode another ruleset produced is checked-hash.

    Returns None when no exec-tools interpreter resolved to run the check.
    """
    exec_toolchain = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN]
    exec_runtime = getattr(exec_toolchain, "exec_runtime", None) if exec_toolchain else None
    if exec_runtime == None:
        return None
    stamp = ctx.actions.declare_file(ctx.label.name + ".pyc_check")
    interpreter_args = ctx.actions.args()
    interpreter_args.add_all(["-S", "-E", "-s", "-B"])
    interpreter_args.add(ctx.file._pyc_check)
    check_args = ctx.actions.args()
    check_args.set_param_file_format("multiline")
    check_args.use_param_file("@%s", use_always = True)
    check_args.add(stamp)
    check_args.add_all(reused)
    ctx.actions.run(
        outputs = [stamp],
        inputs = depset(reused + [ctx.file._pyc_check], transitive = [exec_runtime.files]),
        executable = exec_runtime.interpreter,
        arguments = [interpreter_args, check_args],
        mnemonic = "PyCheckBytecode",
        progress_message = "Checking the bytecode %{label} reuses",
        toolchain = EXEC_TOOLS_TOOLCHAIN,
    )
    return stamp

def _same_package(f, label):
    return f.owner.workspace_name == label.workspace_name and f.owner.package == label.package

def _pyc_aspect_impl(target, ctx):
    # A rules_py target compiles its own sources, and only @rules_python's
    # PyInfo marks code this aspect compiles. `required_providers` would test
    # what a rule advertises in `provides`, which not every rule declares.
    if PycInfo in target or RulesPythonPyInfo not in target:
        return [LegacyPycInfo(info = None)]
    info = get_py_info(target)
    existing = {}
    for action in target.actions:
        for out in action.outputs.to_list():
            if out.extension == "pyc":
                existing[out.short_path] = out
    deps = getattr(ctx.rule.attr, "deps", [])
    deps = [dep for dep in deps if type(dep) == "Target"] if type(deps) == "list" else []
    if hasattr(ctx.rule.files, "srcs"):
        srcs = ctx.rule.files.srcs
    else:
        # A forwarder without `srcs`, such as py_proto_library, lists its
        # generated sources only in PyInfo; protobuf leaves
        # `direct_original_sources` empty, so its own are the closure minus
        # what its Python deps already carry. Those of other packages (the
        # code of protos it imports) are not compiled but ship as they are.
        carried = {
            f: None
            for f in depset(transitive = [get_transitive_sources(dep) for dep in deps if has_py_info(dep)]).to_list()
        }
        srcs = [src for src in get_transitive_sources(target).to_list() if src not in carried]
        for f in depset(transitive = [
            getattr(info, "transitive_pyc_files", depset()),
            getattr(info, "transitive_implicit_pyc_files", depset()),
        ]).to_list():
            if _same_package(f, ctx.label):
                existing[f.short_path] = f

    # rules_python writes optimized bytecode at the paths of the level-0
    # one; reusing it would ship code built for -O, so such a target keeps
    # its sources and its own bytecode. pip hub wheels are third-party and
    # run from source. Neither is compiled, and both still ship.
    optimized = existing and getattr(ctx.rule.attr, "precompile_optimize_level", 0)
    compiled = compile_pyc(
        ctx,
        srcs,
        deps,
        existing = existing,
        retain_sources = True,
        compilable = lambda src: not optimized and "/site-packages/" not in src.short_path,
    )
    stamps = []
    if compiled.reused and ctx.attr._pyc_invalidation_mode[BuildSettingInfo].value == "checked-hash":
        stamp = _check_reused(ctx, compiled.reused)
        if stamp != None:
            stamps.append(stamp)
    return [LegacyPycInfo(info = make_pyc_info(compiled, validations = stamps))]

pyc_aspect = aspect(
    doc = """Compiles the bytecode of @rules_python targets reached through `deps`.

Such a target (a @rules_python `py_library`, a `py_proto_library`) carries no
rules_py bytecode of its own. Its first-party sources compile to the same
paths a rules_py library uses, reusing any bytecode the target already
declares there; under `--@rules_py//py:pyc_invalidation_mode=checked-hash`
reused bytecode must be checked-hash, which a stamp in `PycInfo.validations`
verifies. Its sources stay in its runfiles, so `sourceless` ships each with
its `__pycache__/` bytecode beside it.""",
    implementation = _pyc_aspect_impl,
    attr_aspects = ["deps"],
    attrs = PYC_ATTRS | {
        "_pyc_check": attr.label(
            default = "//py/private:pyc_check.py",
            allow_single_file = True,
        ),
    },
    toolchains = PYC_TOOLCHAINS,
    provides = [LegacyPycInfo],
)
