"""A @rules_python-shaped library and probes of what rules_py makes of it."""

load("@bazel_skylib//lib:paths.bzl", "paths")
load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo")
load("//py/private:pyc.bzl", "PYC_TOOLCHAINS", "PycInfo")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN", "PY_TOOLCHAIN")

def _fake_rules_python_library_impl(ctx):
    pycs = []
    if ctx.attr.precompile:
        runtime = ctx.toolchains[PY_TOOLCHAIN].py3_runtime
        exec_runtime = ctx.toolchains[EXEC_TOOLS_TOOLCHAIN].exec_runtime
        version = "{}.{}".format(runtime.interpreter_version_info.major, runtime.interpreter_version_info.minor)
        for src in ctx.files.srcs:
            pyc = ctx.actions.declare_file(paths.join(
                "__pycache__",
                "{}.{}.pyc".format(paths.replace_extension(src.basename, ""), runtime.pyc_tag),
            ))
            ctx.actions.run(
                outputs = [pyc],
                inputs = depset([src, ctx.file._pyc_compile], transitive = [exec_runtime.files]),
                executable = exec_runtime.interpreter,
                arguments = [
                    "-S",
                    "-E",
                    "-s",
                    "-B",
                    ctx.file._pyc_compile.path,
                    "--invalidation-mode",
                    ctx.attr.precompile,
                    "--expect-version",
                    version,
                    src.path,
                    src.short_path,
                    pyc.path,
                ],
                mnemonic = "FakePrecompile",
                toolchain = EXEC_TOOLS_TOOLCHAIN,
            )
            pycs.append(pyc)
    sources = depset(ctx.files.srcs)
    return [
        DefaultInfo(
            files = sources,
            runfiles = ctx.runfiles(files = ctx.files.srcs + pycs),
        ),
        RulesPythonPyInfo(
            transitive_sources = sources,
            transitive_pyc_files = depset(pycs),
            imports = depset(),
        ),
    ]

fake_rules_python_library = rule(
    implementation = _fake_rules_python_library_impl,
    doc = "Carries @rules_python's PyInfo alone, and precompiles to `__pycache__/` when asked, as rules_python does.",
    attrs = {
        "srcs": attr.label_list(allow_files = [".py"]),
        "precompile": attr.string(values = ["", "checked-hash", "unchecked-hash"]),
        "precompile_optimize_level": attr.int(default = 0),
        "_pyc_compile": attr.label(default = "//py/private:pyc_compile.py", allow_single_file = True),
    },
    toolchains = PYC_TOOLCHAINS,
)

def _names(files):
    return sorted([f.short_path for f in files.to_list()])

def _reuse_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    group = target[OutputGroupInfo].pyc.to_list()
    produced = ctx.attr.fake[RulesPythonPyInfo].transitive_pyc_files.to_list()
    for pyc in produced:
        asserts.true(env, pyc in group, "the pyc group reuses " + pyc.short_path)
    return analysistest.end(env)

reuse_test = analysistest.make(
    _reuse_test_impl,
    attrs = {"fake": attr.label(mandatory = True)},
)

def _no_bytecode_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    group = _names(target[OutputGroupInfo].pyc)
    asserts.equals(env, [], [n for n in group if ctx.attr.stem in n], "bytecode of " + ctx.attr.stem)
    return analysistest.end(env)

no_bytecode_test = analysistest.make(
    _no_bytecode_test_impl,
    attrs = {"stem": attr.string(mandatory = True)},
)

def _checked_hash_transition_impl(_settings, _attr):
    return {"//py:pyc_invalidation_mode": "checked-hash"}

_checked_hash_transition = transition(
    implementation = _checked_hash_transition_impl,
    inputs = [],
    outputs = ["//py:pyc_invalidation_mode"],
)

def _validation_stamps_impl(ctx):
    stamps = depset(transitive = [
        getattr(dep[OutputGroupInfo], "_validation", depset())
        for dep in ctx.attr.deps
    ])
    return [DefaultInfo(files = stamps)]

validation_stamps = rule(
    implementation = _validation_stamps_impl,
    doc = "The `_validation` stamps of `deps` built under `--@rules_py//py:pyc_invalidation_mode=checked-hash`.",
    attrs = {"deps": attr.label_list(cfg = _checked_hash_transition)},
)

def _stamps_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    names = [f.basename for f in target[DefaultInfo].files.to_list() if f.basename.endswith(".pyc_check")]
    asserts.equals(env, ctx.attr.expected, sorted(names))
    return analysistest.end(env)

stamps_test = analysistest.make(
    _stamps_test_impl,
    attrs = {"expected": attr.string_list()},
)

def _fake_forwarder_impl(ctx):
    sources = depset(ctx.files.generated)
    return [
        DefaultInfo(files = sources, runfiles = ctx.runfiles(files = ctx.files.generated)),
        RulesPythonPyInfo(
            transitive_sources = sources,
            transitive_pyc_files = depset(),
            imports = depset(),
        ),
    ]

fake_forwarder = rule(
    implementation = _fake_forwarder_impl,
    doc = "A @rules_python forwarder without `srcs`, as py_proto_library is, whose PyInfo lists generated sources.",
    attrs = {"generated": attr.label_list(allow_files = [".py"])},
)

def _sourceless_keeps_test_impl(ctx):
    env = analysistest.begin(ctx)
    target = analysistest.target_under_test(env)
    sourceless = _names(target[PycInfo].sourceless)
    for path in ctx.attr.sources:
        asserts.true(env, path in sourceless, path + " ships under sourceless")
    return analysistest.end(env)

sourceless_keeps_test = analysistest.make(
    _sourceless_keeps_test_impl,
    attrs = {"sources": attr.string_list(mandatory = True)},
)
