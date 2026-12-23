"""Implementation for the py_binary, py_test, py_venv_exec, and py_venv_exec_test rules.

All four are thin launchers that consume a sibling `py_venv` (passed via the
internal `venv` attr) and exec its `bin/python`. The public `py_binary`,
`py_test`, `py_pytest_test`, and `py_unittest_test` macros expand to the
`py_binary` / `py_test` rules so Bazel rule-kind queries and aspects such as
`aspect_rules_lint` see standard Python kinds and `deps` / `type_deps`. Direct
launchers such as `py_venv_link` continue to use `py_venv_exec`.
"""

load("@bazel_lib//lib:expand_make_vars.bzl", "expand_locations", "expand_variables")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@hermetic_launcher//launcher:lib.bzl", "launcher")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo")
load("//py/private:lazy_graph.bzl", "HAS_DORMANT_DEPS", "PyLazyClosureInfo")
load("//py/private:py_info.bzl", "PyInfo")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo", "get_transitive_sources", "has_py_info")
load("//py/private:py_semantics.bzl", _py_semantics = "semantics")
load("//py/private:pyc.bzl", "PRECOMPILE_ATTRS", "PYC_OUTPUT_GROUP", "PycInfo", "data_pyc_of", "precompile_mode", "pyc_of")
load("//py/private:transitions.bzl", "python_transition", "reset_python_flags_transition", "venv_python_transition")
load(":types.bzl", "VirtualenvInfo", "venv_root")

# Identifiers the launcher always sets to the analysing rule's contextual
# values. Excluded from `inherited_environment` so that a stray
# `env_inherit` entry can't let an outer shell shadow the contextual
# label at run time.
_CONTEXTUAL_ENV_KEYS = ("BAZEL_TARGET", "BAZEL_WORKSPACE", "BAZEL_TARGET_NAME")

def _single_venv(value):
    # A transitioned label attr may present as a single-element list.
    if type(value) == "list":
        if len(value) != 1:
            fail("venv must resolve to exactly one target, got {}".format(len(value)))
        return value[0]
    return value

def _colocated_entrypoint(main, venv_pyc):
    """Return `main`'s colocated `.pyc`, searching `sourceless` when `colocated` misses.

    `colocated` holds direct sources and direct deps' own sources; a `main`
    compiled by a transitive dep is still present in `venv_pyc.sourceless`
    at the same runfiles directory with `<stem>.pyc`. A `main` nothing
    compiled falls back to `main`.
    """
    found = venv_pyc.colocated.get(main.short_path)
    if found != None:
        return found
    expected = main.short_path[:-3] + ".pyc"
    for candidate in venv_pyc.sourceless.to_list():
        if candidate.short_path == expected:
            return candidate
    return main

def _py_venv_exec_impl(ctx):
    # The launcher itself doesn't need a python toolchain — it just
    # exec's the sibling venv's `bin/python`, whose path was already
    # resolved when the venv was analysed. Default interpreter flags
    # come from a shared constant.
    #
    # The macro layer routes srcs / deps to the sibling py_venv (always
    # set as `venv`) and passes an explicit `main =` to the rule.
    # `main` is the only first-party file the rule contributes;
    # everything else flows through the sibling venv.
    if not ctx.attr.main:
        fail("py_binary {}: main is required.".format(ctx.label))
    main = ctx.file.main
    if not main.basename.endswith(".py"):
        fail("main must end in '.py', got: " + main.basename)

    venv = _single_venv(ctx.attr.venv)
    vinfo = venv[VirtualenvInfo]

    # Merge env vars: start from the venv's `env` (if any), then
    # overlay the binary's own — binary wins on key conflicts. Same
    # merge for inherited env-var names. Bazel-contextual identifiers
    # (BAZEL_TARGET, etc.) overlay last and are stripped from
    # `inherited_env` so a stray `env_inherit` entry can't let the
    # caller's shell shadow the contextual label — per
    # https://bazel.build/rules/lib/providers/RunEnvironmentInfo, an
    # inherited value wins over `environment` when both are present.
    passed_env = {}
    inherited_env = []
    if RunEnvironmentInfo in venv:
        venv_env = venv[RunEnvironmentInfo]
        passed_env = dict(venv_env.environment)
        inherited_env = list(venv_env.inherited_environment)

    # Owned by the rule. The lib venv variant carries no `env` to guard,
    # so guard here to match the executable variant's check.
    if "VIRTUAL_ENV" in ctx.attr.env:
        fail("py_binary/py_test {}: `VIRTUAL_ENV` is set by the rule and cannot be overridden via `env`.".format(ctx.label))

    # Set here so it's present even for the lib venv variant, which has
    # no RunEnvironmentInfo to carry it.
    passed_env["VIRTUAL_ENV"] = venv_root(vinfo.bin_python)
    for k, v in ctx.attr.env.items():
        passed_env[k] = expand_variables(
            ctx,
            expand_locations(ctx, v, ctx.attr.data),
            attribute_name = "env",
        )
    for name in ctx.attr.env_inherit:
        if name not in inherited_env:
            inherited_env.append(name)
    passed_env["BAZEL_TARGET"] = str(ctx.label).lstrip("@")
    passed_env["BAZEL_WORKSPACE"] = ctx.workspace_name
    passed_env["BAZEL_TARGET_NAME"] = ctx.attr.name
    inherited_env = [n for n in inherited_env if n not in _CONTEXTUAL_ENV_KEYS]

    # When `isolated = False`, drop Python's `-I` flag so PYTHONPATH is
    # honored and the script directory is auto-added to sys.path.
    flags = list(_py_semantics.interpreter_flags) + ctx.attr.interpreter_options
    if not ctx.attr.isolated:
        flags = [f for f in flags if f != "-I"]

    # Native launcher via hermetic_launcher. Embedded argv:
    #   [0]  venv's bin/python (runfiles-resolved)
    #   [1+] interpreter flags (literal, e.g. -I, -X importtime)
    #   [N]  main module path (runfiles-resolved)
    # The launcher runtime resolves transformed-arg positions through
    # the Bazel runfiles manifest, then `execve`s the venv python.
    # Windows finds and starts programs by their extension, so the
    # Windows stub needs `.exe`.
    executable_name = ctx.attr.name
    if ctx.target_platform_has_constraint(ctx.attr._windows_constraint[platform_common.ConstraintValueInfo]):
        executable_name += ".exe"
    executable_launcher = ctx.actions.declare_file(executable_name)
    embedded_args, transformed_args = launcher.args_from_entrypoint(vinfo.bin_python)
    for flag in flags:
        embedded_args, transformed_args = launcher.append_embedded_arg(
            arg = flag,
            embedded_args = embedded_args,
            transformed_args = transformed_args,
        )

    # Sourceless ships the main's colocated bytecode in its place; CPython
    # runs a `.pyc` path like a script.
    precompile = precompile_mode(ctx)
    import_sources = vinfo.transitive_sources
    venv_runfiles = vinfo.runtime_runfiles
    entrypoint = main
    if precompile == "sourceless":
        venv_pyc = venv[PycInfo]
        entrypoint = _colocated_entrypoint(main, venv_pyc)
        import_sources = venv_pyc.sourceless
        venv_runfiles = vinfo.sourceless_runtime_runfiles
    embedded_args, transformed_args = launcher.append_runfile(
        file = entrypoint,
        embedded_args = embedded_args,
        transformed_args = transformed_args,
    )
    launcher.compile_stub(
        ctx = ctx,
        embedded_args = embedded_args,
        transformed_args = transformed_args,
        output_file = executable_launcher,
    )

    # Merge runfiles, supporting `py_venv_exec(main)` not being in the `py_venv` runfiles.
    data_sources = [
        get_transitive_sources(target)
        for target in ctx.attr.data
        if has_py_info(target)
    ]

    # First-party import sources attach explicitly; everything else the venv
    # needs at runtime (venv files, wheels, data) comes from its
    # runtime_runfiles, so a terminal can substitute the source set without
    # re-deriving the rest.
    runfiles = ctx.runfiles(
        files = ctx.files.data + [entrypoint],
        transitive_files = depset(transitive = [import_sources] + data_sources),
    ).merge(venv_runfiles).merge_all(
        [target[DefaultInfo].default_runfiles for target in ctx.attr.data],
    )
    if ctx.attr.include_console_scripts:
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = vinfo.console_scripts))

    # The exported bytecode covers what PyInfo.transitive_sources does: the
    # venv's own sources and deps. Python `data` targets' bytecode goes in
    # this binary's runfiles only, beside the sources they carry there.
    # Sourceless replaces the venv's sources only: `data` targets keep
    # theirs, with their bytecode beside them.
    pyc = pyc_of([venv])
    tag = venv[PycInfo].tag
    data_pyc = data_pyc_of(ctx.attr.data, tag)
    runfiles_without_pyc = depset([executable_launcher], transitive = [runfiles.files])
    if precompile == "pycache":
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = depset(transitive = [pyc, data_pyc])))
    elif precompile == "sourceless":
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = data_pyc))

    instrumented_files_info = coverage_common.instrumented_files_info(
        ctx,
        source_attributes = ["main"],
        dependency_attributes = ["data", "venv"],
        extensions = ["py"],
    )

    providers = [
        DefaultInfo(
            files = depset([executable_launcher, entrypoint]),
            executable = executable_launcher,
            runfiles = runfiles,
        ),
        PyInfo(
            # Surface the venv's imports + transitive_sources through
            # PyInfo so downstream consumers (e.g. py_pex_binary's
            # `--sys-path=`) see the same sys.path / source closure the
            # launcher will run with. `srcs` / `deps` live on the
            # sibling venv, not on this rule.
            imports = vinfo.imports,
            pyi_imports = vinfo.pyi_imports,
            transitive_pyi_files = vinfo.transitive_pyi_files,
            transitive_sources = vinfo.transitive_sources,
            virtual_dependencies = depset(),
            virtual_resolutions = depset(),
        ),
        venv[ImportDirsInfo],
        instrumented_files_info,
        RunEnvironmentInfo(
            environment = passed_env,
            inherited_environment = inherited_env,
        ),
        OutputGroupInfo(**{PYC_OUTPUT_GROUP: pyc}),
        PycInfo(
            transitive = pyc,
            own = depset(),
            precompile = precompile,
            sourceless = venv[PycInfo].sourceless,
            sourceless_own = depset(),
            colocated = {},
            colocated_own = {},
            runfiles_without_pyc = runfiles_without_pyc,
            tag = tag,
            runfiles_bytecode = depset(transitive = [pyc, data_pyc]) if precompile == "pycache" else depset(),
        ),
    ]

    # A binary used as a dep hands its closure on to the consumer's check.
    if HAS_DORMANT_DEPS:
        providers.append(venv[PyLazyClosureInfo])

    if ctx.attr._emit_rules_python_providers[BuildSettingInfo].value:
        providers.append(RulesPythonPyInfo(
            imports = depset(transitive = [vinfo.imports, vinfo.pyi_imports]),
            transitive_pyi_files = vinfo.transitive_pyi_files,
            transitive_sources = vinfo.transitive_sources,
        ))

    return providers

_attrs = PRECOMPILE_ATTRS | dict({
    "env": attr.string_dict(
        doc = "Environment variables to set when running the binary.",
        default = {},
    ),
    "env_inherit": attr.string_list(
        doc = "Names of environment variables to pass through from the invoking environment.",
        default = [],
    ),
    "include_console_scripts": attr.bool(
        default = False,
        doc = """Add the venv's wheel-declared `bin/<name>` console-script wrappers, and its
`bin/activate`, to this binary's runfiles so subprocesses can invoke them by name via `PATH`.
Off by default: each wrapper is one action and one runfile per binary and most binaries never
spawn one.""",
    ),
    "main": attr.label(
        allow_single_file = True,
        doc = """
Script to execute with the Python interpreter.

Required. Must be a label pointing to a `.py` source file.
""",
    ),
    "venv": attr.label(
        providers = [[VirtualenvInfo]],
        mandatory = True,
        cfg = venv_python_transition,
        doc = """Internal: set by the `py_binary_with_venv` macro for
every public `py_binary` / `py_test` invocation (the macro splits the
call into a py_venv target + a rule call routed at it). Not a
user-facing attribute — direct settings on the rule are blocked at
the macro layer in `//py:defs.bzl`.

The binary's launcher exec's the referenced venv's `bin/python`; its
runfiles inherit the venv's runtime runfiles for wheels and runtime data,
and add first-party sources from `VirtualenvInfo.transitive_sources` at
their usual rlocation paths. The edge transition forwards this launcher's
`python_version` / `freethreaded` choices to the venv's configuration, so
several launchers can resolve one venv label under different interpreter
versions or GIL modes; unset, the inherited configuration passes through
untouched.
""",
    ),
    "python_version": attr.string(
        default = "",
        doc = "Python version for this launcher's transitioned venv and dependency edges.",
    ),
    "freethreaded": attr.string(
        default = "",
        values = ["", "false", "true"],
        doc = """Free-threaded interpreter mode for this launcher's transitioned venv
and dependency edges, in the tri-state string form of py_venv's attribute ("" inherits).""",
    ),
    "interpreter_options": attr.string_list(
        doc = "Additional options to pass to the Python interpreter in addition to -B and -I passed by rules_py",
        default = [],
    ),
    "isolated": attr.bool(
        default = True,
        doc = """When True (default), the launcher invokes Python with `-I`
(isolated mode: ignore PYTHON* env vars, skip user site-packages, don't
auto-add the script's dir to sys.path). Set to False to drop `-I` — the
launcher then respects `PYTHONPATH` and loads user site-packages. The
deprecated `py_venv_binary` / `py_venv_test` aliases default this to
False to match their historical permissive behaviour.""",
    ),
    # `data` is the only py_library attr the launcher reads (env-var
    # location expansion, runfiles merge, coverage walk). `imports`,
    # `resolutions`, and `virtual_deps` live only on the sibling py_venv;
    # `py_binary` / `py_test` also carry `deps` and `type_deps` solely so
    # aspects visiting the rule see them, without the launcher reading them.
    "data": attr.label_list(
        doc = """Runtime dependencies of the program.

The transitive closure of the `data` dependencies will be available in
the `.runfiles` folder for this binary/test. The program may optionally
use the Runfiles lookup library to locate the data files, see
https://pypi.org/project/bazel-runfiles/.
Data is analyzed in the inherited caller configuration. Put artifacts
that must match the terminal's Python environment in `deps`.
""",
        allow_files = True,
        cfg = reset_python_flags_transition,
    ),
    # Forwarded to the sibling py_venv (which is where srcs actually
    # feed sys.path). Carried on the launcher only so Bazel's `args`
    # location-expansion (`args = ["$(location :foo.py)"]`) can resolve
    # the label against the same files the user wrote on
    # `py_binary` / `py_test`.
    "srcs": attr.label_list(
        doc = "Python source files. Forwarded to the sibling py_venv.",
        allow_files = [".py"],
    ),
    "pyi_srcs": attr.label_list(
        doc = "Type definition files, typically `.pyi` stubs. Forwarded to the sibling py_venv.",
        allow_files = True,
    ),
    "_allowlist_function_transition": attr.label(
        default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
    ),
    "_emit_rules_python_providers": attr.label(
        default = "//py/private:emit_rules_python_providers",
    ),
    "_windows_constraint": attr.label(
        default = "@platforms//os:windows",
    ),
})

_test_attrs = dict({
    # A sourceless test passes having run nothing when its runner finds tests
    # by their source file names, so a sourceless flag ships pycache here.
    "_test_ships_sources": attr.bool(default = True),
    "sourceless_as_pycache": attr.bool(
        default = False,
        doc = """Internal: set by `py_pytest_test`. pytest collects and rewrites `.py` files,
so `precompile = "sourceless"` ships `pycache` bytecode beside the sources
instead.""",
    ),
    # Magic attribute to make coverage --combined_report flag work.
    # There's no docs about this.
    # See https://github.com/bazelbuild/bazel/blob/fde4b67009d377a3543a3dc8481147307bd37d36/tools/test/collect_coverage.sh#L186-L194
    # NB: rules_python ALSO includes this attribute on the py_binary rule, but we think that's a mistake.
    # see https://github.com/aspect-build/rules_py/pull/520#pullrequestreview-2579076197
    "_lcov_merger": attr.label(
        default = configuration_field(fragment = "coverage", name = "output_generator"),
        executable = True,
        cfg = "exec",
    ),
    # Magic attribute that makes Bazel run its C/C++ coverage collector after
    # the test, so profiles written by instrumented native code the test loads
    # (e.g. extension modules) end up in coverage.dat, as for cc_test.
    # See TestActionBuilder.java; rules_python's py_test sets the same.
    "_collect_cc_coverage": attr.label(
        default = "@bazel_tools//tools/test:collect_cc_coverage",
        executable = True,
        cfg = "exec",
    ),
})

_binary_attrs = _attrs | dict({
    "dep_group": attr.string(
        default = "",
        doc = "Dependency group applied by the rule's incoming Python transition.",
    ),
    "deps": attr.label_list(
        doc = "Python dependencies exposed on the rule for aspects such as `aspect_rules_lint`; runtime closure comes from `venv`.",
        providers = [[PyInfo], [RulesPythonPyInfo], [CcInfo]],
    ),
    "type_deps": attr.label_list(
        doc = "Type-checking-only dependencies exposed on the rule for aspects such as `aspect_rules_lint`; runtime closure comes from `venv`.",
        providers = [[PyInfo], [RulesPythonPyInfo]],
    ),
    "venv": attr.label(
        providers = [[VirtualenvInfo]],
        mandatory = True,
        doc = """Internal: set by the `py_binary_with_venv` macro for
every public `py_binary` / `py_test` invocation. Inherits the rule's
incoming `python_transition` configuration directly.""",
    ),
})

_common_toolchains = [launcher.finalizer_toolchain_type, launcher.template_toolchain_type]
_common_provides = [DefaultInfo, ImportDirsInfo, PyInfo, PycInfo] + ([PyLazyClosureInfo] if HAS_DORMANT_DEPS else [])

py_binary = rule(
    doc = "Underlying executable rule for the [py_binary macro](#py_binary).",
    implementation = _py_venv_exec_impl,
    attrs = _binary_attrs,
    cfg = python_transition,
    executable = True,
    toolchains = _common_toolchains,
    provides = _common_provides,
)

py_test = rule(
    doc = "Underlying test rule for the [py_test](#py_test), [py_pytest_test](#py_pytest_test), and [py_unittest_test](#py_unittest_test) macros.",
    implementation = _py_venv_exec_impl,
    attrs = _binary_attrs | _test_attrs,
    cfg = python_transition,
    test = True,
    toolchains = _common_toolchains,
    provides = _common_provides,
)

py_venv_exec = rule(
    doc = "Launcher rule that exec's the interpreter from a sibling `py_venv` (set via `venv`). Most users should use the [py_binary macro](#py_binary) instead of loading this directly.",
    implementation = _py_venv_exec_impl,
    attrs = _attrs,
    executable = True,
    toolchains = _common_toolchains,
    provides = _common_provides,
)

py_venv_exec_test = rule(
    doc = "Test variant of `py_venv_exec`. Most users should use the [py_test macro](#py_test) instead of loading this directly.",
    implementation = _py_venv_exec_impl,
    attrs = _attrs | _test_attrs,
    test = True,
    toolchains = _common_toolchains,
    provides = _common_provides,
)
