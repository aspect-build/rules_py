"""Implementation for the `py_venv` rule + `py_venv_link` and `py_binary_with_venv` macros.

- `py_venv` — a rule that builds a Python virtualenv and produces an
  executable that activates it and exec's `bin/python`. Emits
  `VirtualenvInfo` consumed by `py_binary_with_venv` (the
  `expose_venv = True` codepath). `bazel run :name` on a py_venv drops
  into the hermetic interpreter with the venv activated — useful for
  interactive Python sessions.

- `py_binary_with_venv` — shared helper invoked by
  `py_binary(expose_venv = True, ...)` / `py_test(expose_venv = True, ...)`.
  Splits the call into a sibling `:<name>.venv` `py_venv` + a
  `py_binary` / `py_test` rule that consumes it via the internal
  `venv` attribute. `bazel run :<name>.venv` drops into the
  interpreter.

- `py_venv_link` — opt-in macro that emits a runnable target whose
  `bazel run` links the target's complete runfiles tree into the
  workspace and prints the nested `py_venv` path. Pair with
  `py_binary(expose_venv = True)` to give your IDE a stable interpreter
  path.

Shared venv-assembly logic lives in
`//py/private/py_venv:venv.bzl::assemble_venv`. See that file's header for the
layout details.
"""

load("@bazel_lib//lib:expand_make_vars.bzl", "expand_locations", "expand_variables")
load("@bazel_lib//lib:paths.bzl", "BASH_RLOCATION_FUNCTION", "to_rlocation_path")
load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo")
load("//py/private:lazy_graph.bzl", "HAS_DORMANT_DEPS", "LAZY_EXECUTABLE_ATTRS", "PyLazyClosureInfo", "check_lazy_closure", "declare_lazy_node", "lazy_closure_info", "lazy_deps_of", "lazy_executable_kwargs")
load("//py/private:py_info_interop.bzl", "get_transitive_sources", "has_py_info")
load("//py/private:py_library.bzl", _py_library = "py_library_utils")
load("//py/private:py_semantics.bzl", _py_semantics = "semantics")
load("//py/private:pyc.bzl", "PRECOMPILE_ATTRS", "PYC_ATTRS", "PYC_OUTPUT_GROUP", "PycInfo", "compile_pyc", "make_pyc_info", "precompile_mode")
load("//py/private:transitions.bzl", "python_transition")
load("//py/private/toolchain:types.bzl", "EXEC_TOOLS_TOOLCHAIN", "PYC_COMPILER_TOOLCHAIN", "PY_TOOLCHAIN")
load("//py/private/type_check:type_check.bzl", "TYPE_CHECK_EXEC_GROUPS", "type_check_action")
load(":py_venv_exec.bzl", _py_venv_exec = "py_venv_exec", _py_venv_exec_test = "py_venv_exec_test")
load(":types.bzl", "VirtualenvInfo", "venv_root")
load(":venv.bzl", "assemble_venv")

def _interpreter_flags(ctx):
    args = _py_semantics.interpreter_flags + ctx.attr.interpreter_options

    # py_venv strips `-I` so the interpreter picks up PYTHONPATH and
    # script dir — useful when users `bazel run` the venv for an
    # interactive python session and want their shell's env to apply.
    # The per-binary py_binary launcher keeps `-I` (see py_venv_exec.bzl).
    args = [it for it in args if it not in ["-I"]]

    return args

def _assemble_venv_target(ctx, executable, console_scripts):
    """Assemble a venv and its provider-facing runtime metadata.

    Returns (VirtualenvInfo, ImportDirsInfo, venv_only): `venv_only` lists the
    `bin/` entries kept out of `runtime_runfiles` — present for `bazel run` on
    the venv itself, opt-in for consuming launchers.
    """
    check_lazy_closure(ctx, ctx.attr.deps + lazy_deps_of(ctx))
    py_toolchain = _py_semantics.resolve_toolchain(ctx)
    virtual_resolution = _py_library.resolve_virtuals(ctx)
    imports_depset = _py_library.make_imports_depset(
        ctx,
        extra_imports_depsets = virtual_resolution.imports,
    )
    srcs_depset = _py_library.make_srcs_depset(
        ctx,
        extra_depsets = virtual_resolution.srcs,
    )

    indexed_runfiles = None
    if (
        ctx.attr.indexed_imports and
        hasattr(ctx.attr, "_indexed_imports") and
        ctx.attr._indexed_imports[BuildSettingInfo].value
    ):
        indexed_runfiles = _py_library.make_merged_runfiles(
            ctx,
            # The terminal adds `data` targets' Python sources to runfiles
            # (see py_venv_exec), so their modules need index entries too.
            extra_depsets = [srcs_depset] + virtual_resolution.runfiles + [
                get_transitive_sources(target)
                for target in ctx.attr.data
                if has_py_info(target)
            ],
        )

    default_env = {
        "BAZEL_TARGET": str(ctx.label).lstrip("@"),
        "BAZEL_WORKSPACE": ctx.workspace_name,
        "BAZEL_TARGET_NAME": ctx.attr.name,
    }

    venv_stem = ctx.attr.name.replace("/", "_")
    wheels = _py_library.make_wheels_depset(ctx).to_list()
    assembled = assemble_venv(
        ctx,
        venv_stem = venv_stem,
        py_toolchain = py_toolchain,
        wheels = wheels,
        imports_depset = imports_depset,
        is_windows = ctx.target_platform_has_constraint(
            ctx.attr._windows_constraint[platform_common.ConstraintValueInfo],
        ),
        package_collisions = ctx.attr.package_collisions,
        include_system_site_packages = ctx.attr.include_system_site_packages,
        default_env = default_env,
        venv_activate_tmpl = ctx.file._venv_activate_tmpl if executable else None,
        site_merge_script_py = ctx.file._site_merge_script,
        console_script_tmpl = ctx.file._console_script_tmpl if console_scripts else None,
        windows_long_paths_py = ctx.file._windows_long_paths,
        venv_name = ".{}".format(venv_stem),
        indexed_runfiles = indexed_runfiles,
        sourceless = executable and precompile_mode(ctx) == "sourceless",
    )
    venv_only = assembled.console_scripts + ([assembled.activate] if assembled.activate != None else [])

    pyi_depset = _py_library.make_pyi_depset(
        ctx,
        extra_depsets = virtual_resolution.pyi_files,
    )
    module_files = {f: None for f in assembled.modules + assembled.sourceless_modules}
    runtime_files = depset(
        direct = [f for f in assembled.declared_outputs if f not in module_files],
        transitive = [
            ctx.attr._runfiles_lib[DefaultInfo].default_runfiles.files,
        ],
    )
    runfiles, sourceless_runfiles = [
        _py_library.make_merged_runfiles(
            ctx,
            extra_depsets = [py_toolchain.files] + virtual_resolution.runfiles,
            extra_runfiles = outputs,
            extra_runfiles_depsets = [
                ctx.attr._runfiles_lib[DefaultInfo].default_runfiles,
            ],
        )
        for outputs in [assembled.declared_outputs, assembled.sourceless_outputs]
    ]

    return VirtualenvInfo(
        bin_python = assembled.bin_python,
        imports = imports_depset,
        pyi_imports = _py_library.make_pyi_imports_depset(
            ctx,
            extra_depsets = virtual_resolution.pyi_imports,
        ),
        runtime_runfiles = runfiles,
        sourceless_runtime_runfiles = sourceless_runfiles,
        modules = depset(assembled.modules),
        sourceless_modules = depset(assembled.sourceless_modules),
        transitive_pyi_files = pyi_depset,
        transitive_sources = srcs_depset,
        runtime_files = runtime_files,
        console_scripts = depset(venv_only),
    ), ImportDirsInfo(
        import_dirs = _py_library.make_import_dirs_depset(
            ctx,
            extra_depsets = virtual_resolution.import_dirs,
        ),
        pyi_import_dirs = _py_library.make_pyi_import_dirs_depset(
            ctx,
            extra_depsets = virtual_resolution.pyi_import_dirs,
        ),
    ), venv_only

def _venv_providers(ctx, venv, import_dirs_info, venv_only, executable = None, include_sources = False, precompile = None):
    """Providers emitted by both the executable and lib variants.

    `precompile` is the executable variant's mode; in `"pycache"` its own
    runfiles carry the `pyc` output group, and in `"sourceless"` they carry
    the sourceless set in place of the sources. The lib variant passes None:
    the launcher that consumes it decides.
    """
    runfiles = venv.runtime_runfiles.merge(ctx.runfiles(files = venv_only))
    pyc = compile_pyc(ctx, ctx.files.srcs, ctx.attr.deps + lazy_deps_of(ctx) + _py_library.resolve_virtuals(ctx).targets)
    if include_sources:
        sources = pyc.sourceless if precompile == "sourceless" else venv.transitive_sources
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = sources))
    if precompile == "pycache":
        runfiles = runfiles.merge(ctx.runfiles(transitive_files = pyc.all))
    validations = [
        type_check_action(
            ctx,
            srcs = ctx.files.srcs + getattr(ctx.files, "pyi_srcs", []),
            transitive_sources = venv.transitive_sources,
            transitive_pyi_files = venv.transitive_pyi_files,
            import_dirs = import_dirs_info.import_dirs,
            pyi_import_dirs = import_dirs_info.pyi_import_dirs,
            srcs_on_path = not ctx.attr.isolated,
        ),
    ]
    if precompile and precompile != "off":
        validations.append(pyc.validations)
    output_groups = {
        PYC_OUTPUT_GROUP: pyc.all,
        "_validation": depset(transitive = validations),
    }

    # A binary or test may be a dep of another target, whose closure check
    # must see what this venv carries: its deps and what it materialized.
    closure = [lazy_closure_info(ctx, [], ctx.attr.deps + lazy_deps_of(ctx))] if HAS_DORMANT_DEPS else []
    return closure + [
        DefaultInfo(
            files = depset([executable]) if executable != None else None,
            executable = executable,
            runfiles = runfiles,
        ),
        # Deliberately no PyInfo: a venv is a terminal artifact, not a source of imports.
        venv,
        import_dirs_info,
        OutputGroupInfo(**output_groups),
        make_pyc_info(
            pyc,
            precompile = precompile,
            runfiles_bytecode = pyc.all if precompile == "pycache" else None,
        ),
        # `bazel coverage` finds this by walking the consumer's `venv` attr.
        coverage_common.instrumented_files_info(
            ctx,
            source_attributes = ["srcs"],
            dependency_attributes = ["deps"] + (["_lazy"] if HAS_DORMANT_DEPS else []),
            extensions = ["py"],
        ),
    ]

def _py_venv_rule_impl(ctx):
    """A virtualenv target whose own executable activates the venv and
    exec's the interpreter — a `bazel run :name`-able venv."""

    venv, import_dirs_info, venv_only = _assemble_venv_target(ctx, executable = True, console_scripts = True)

    ctx.actions.expand_template(
        template = ctx.file._run_tmpl,
        output = ctx.outputs.executable,
        substitutions = {
            "{{BASH_RLOCATION_FN}}": BASH_RLOCATION_FUNCTION.strip(),
            "{{INTERPRETER_FLAGS}}": " ".join(_interpreter_flags(ctx)),
            "{{ARG_VENV_PYTHON}}": to_rlocation_path(ctx, venv.bin_python),
            "{{DEBUG}}": str(ctx.attr.debug).lower(),
        },
        is_executable = True,
    )

    if "VIRTUAL_ENV" in ctx.attr.env:
        fail("py_venv {}: `VIRTUAL_ENV` is set by the rule and cannot be overridden via `env`.".format(ctx.label))

    passed_env = dict(ctx.attr.env)
    for k, v in passed_env.items():
        passed_env[k] = expand_variables(
            ctx,
            expand_locations(ctx, v, ctx.attr.data),
            attribute_name = "env",
        )

    # `VIRTUAL_ENV` as the venv root's rootpath. `venv.tmpl.sh`
    # overrides with its own absolute value when invoked directly.
    passed_env["VIRTUAL_ENV"] = venv_root(venv.bin_python)

    return _venv_providers(
        ctx,
        venv,
        import_dirs_info,
        venv_only,
        executable = ctx.outputs.executable,
        include_sources = True,
        precompile = precompile_mode(ctx),
    ) + [
        # Read by the sibling `expose_venv = True` py_binary/py_test;
        # the binary's own `env` wins on key conflicts (py_venv_exec.bzl).
        RunEnvironmentInfo(
            environment = passed_env,
            inherited_environment = ctx.attr.env_inherit,
        ),
    ]

# Attrs read by both the executable and lib variants — venv assembly,
# package-collision detection, py_library inputs.
_lib_attrs = dict({
    "dep_group": attr.string(
        default = "",
        doc = """The name of a configured dependency group within which to resolve dependencies.

May be overridden with the --@pip//dep_group=<> CLI flag.
Only works with the Aspect rules_py uv machinery.
""",
    ),
    "python_version": attr.string(
        doc = """Whether to build this target and its transitive deps for a specific python version.""",
    ),
    "freethreaded": attr.string(
        default = "",
        values = ["", "false", "true"],
        doc = """Select the free-threaded interpreter and native-extension ABI.

"true" enables free threading, "false" disables it, and the default empty
string inherits the caller's mode. The py_binary/py_test/py_venv macros take
this as True/False/None instead; a configurable value must be a select() over
the string form. Runtime data edges restore the caller's mode.
""",
    ),
    "package_collisions": attr.string(
        doc = """What to do when metadata-resolved wheel contents collide.

See `py_binary`'s attribute of the same name for full semantics — the two rules
share the underlying collision detector. PEP 420 namespace top-levels merge.
Ordinary directory-valued top-levels and regular-package spans overlay in the
postorder wheel sequence; an overlay collides only on paths the wheels ship
differently. Other ordinary top-levels, exact namespace entries, and console
scripts select the last distinct claimant; incompatible namespace prefixes
retain the shallower entry. Wheels not represented in `PyWheelsInfo` remain on
the `.pth` fallback. A duplicate dependency edge does not reinsert a wheel.

* "error": Fail analysis or the physical merge action.
* "warning" (default): Print a warning and apply the permissive behavior above.
* "ignore": Apply the permissive behavior silently.
""",
        default = "warning",
        values = ["error", "warning", "ignore"],
    ),
    "include_system_site_packages": attr.bool(
        default = False,
        doc = """`pyvenv.cfg` feature flag for the `include-system-site-packages` key.""",
    ),
    "isolated": attr.bool(
        default = False,
        doc = """Whether the binary that runs this venv invokes Python with `-I`.

py_binary and py_test set it from their own `isolated`. Under `-I` the main's
directory is not on `sys.path`, so type checking leaves it off the search path
too.""",
    ),
    "_console_script_tmpl": attr.label(
        allow_single_file = True,
        default = "//py/private/py_venv:templates/console_script.tmpl.sh",
    ),
    "indexed_imports": attr.bool(
        default = True,
        doc = """Whether this target's private venv may use indexed imports.

Takes effect only with `--@rules_py//py:experimental_indexed_imports`,
and only for the private venv that `py_binary` and `py_test` generate. A
`py_venv` (including the `.venv` target from `expose_venv`) is always
physical, so IDEs can read it, and ignores this attribute.
""",
    ),
    # Required for py_version attribute
    "_allowlist_function_transition": attr.label(
        default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
    ),
    "_runfiles_lib": attr.label(
        default = "@bazel_tools//tools/bash/runfiles",
    ),
    # Read by py_semantics — freethreaded interpreters expect site-packages
    # at `lib/python<M>.<m>t/site-packages/`, not the default `.../python<M>.<m>/`.
    "_freethreaded_flag": attr.label(
        default = "//py/private/interpreter:freethreaded",
    ),
    "_windows_constraint": attr.label(
        default = "@platforms//os:windows",
    ),
    # Tool for physically merging a regular package that spans wheels or
    # collides as a top-level directory
    # (e.g. azure-core + azure-core-tracing-opentelemetry both
    # installing into `azure/core/tracing/`) — see assemble_venv.
    "_site_merge_script": attr.label(
        allow_single_file = True,
        default = "//py/tools/site_merge:site_merge.py",
    ),
    "_windows_long_paths": attr.label(
        allow_single_file = True,
        default = "//py/private/py_venv:templates/windows_long_paths.py",
    ),
})

_lib_attrs.update(**_py_library.attrs)
_lib_attrs.update(**LAZY_EXECUTABLE_ATTRS)
_lib_attrs.update(**PYC_ATTRS)

# Attrs only the executable variant reads — launcher template, REPL
# flags, env vars forwarded via RunEnvironmentInfo.
_attrs = _lib_attrs | PRECOMPILE_ATTRS | dict({
    "sourceless_as_pycache": attr.bool(
        default = False,
        doc = "Internal: forwarded from `py_pytest_test`, so an exposed venv ships `pycache` where its launcher does.",
    ),
    "interpreter_options": attr.string_list(
        doc = "Additional options to pass to the Python interpreter.",
        default = [],
    ),
    "debug": attr.bool(
        default = False,
    ),
    "env": attr.string_dict(
        doc = """Environment variables to set when running the venv (and the
sibling py_binary/py_test consumer when `expose_venv = True` is used).
Binary-level `env` wins on key conflicts.""",
        default = {},
    ),
    "env_inherit": attr.string_list(
        doc = """Names of environment variables to pass through from the invoking
environment. Forwarded to the sibling py_binary/py_test consumer
(when `expose_venv = True` is used) alongside `env`.""",
        default = [],
    ),
    "_run_tmpl": attr.label(
        allow_single_file = True,
        default = "//py/private/py_venv:templates/venv.tmpl.sh",
    ),
    "_venv_activate_tmpl": attr.label(
        allow_single_file = True,
        default = "//py/private/py_venv:templates/venv_activate.tmpl.sh",
    ),
})

_venv_toolchains = [
    PY_TOOLCHAIN,
    # Optional: only consulted when a regular package needs a physical merge
    # and assemble_venv needs an exec-config interpreter to run the
    # site_merge action. Optional so venvs keep analyzing in setups
    # that never registered rules_py's exec-tools toolchain.
    config_common.toolchain_type(EXEC_TOOLS_TOOLCHAIN, mandatory = False),
    # Optional: a custom compiler for the venv's `pyc` output group.
    config_common.toolchain_type(PYC_COMPILER_TOOLCHAIN, mandatory = False),
]

_py_venv = rule(
    doc = """Build a Python virtual environment and execute its interpreter.""",
    implementation = _py_venv_rule_impl,
    attrs = _attrs,
    toolchains = _venv_toolchains,
    exec_groups = TYPE_CHECK_EXEC_GROUPS,
    executable = True,
    cfg = python_transition,
    provides = [DefaultInfo, ImportDirsInfo, VirtualenvInfo, PycInfo] + ([PyLazyClosureInfo] if HAS_DORMANT_DEPS else []),
)

def _py_venv_lib_rule_impl(ctx):
    """Non-executable variant of `_py_venv` — same providers but no
    launcher and no RunEnvironmentInfo (Bazel rejects it on
    non-executable targets; py_venv_exec.bzl gates its read on
    `if RunEnvironmentInfo in venv`)."""
    venv, import_dirs_info, venv_only = _assemble_venv_target(ctx, executable = False, console_scripts = ctx.attr.include_console_scripts)
    return _venv_providers(ctx, venv, import_dirs_info, venv_only)

# Internal-only non-executable variant. Uses `_lib_attrs` — the
# launcher-only attrs (`debug`, `interpreter_options`, `_run_tmpl`,
# `env`, `env_inherit`) aren't part of its rule contract.
_py_venv_lib = rule(
    implementation = _py_venv_lib_rule_impl,
    attrs = _lib_attrs | {
        "include_console_scripts": attr.bool(default = False),
        "_indexed_imports": attr.label(
            default = "//py:experimental_indexed_imports",
        ),
        "_import_index_shim": attr.label(
            allow_single_file = True,
            default = "//py/private/py_venv:templates/_aspect_rules_py_import_index.py",
        ),
        "_import_index_generator": attr.label(
            allow_single_file = True,
            default = "//py/private/py_venv:import_index.py",
        ),
    },
    toolchains = _venv_toolchains,
    exec_groups = TYPE_CHECK_EXEC_GROUPS,
    cfg = python_transition,
    provides = [DefaultInfo, ImportDirsInfo, VirtualenvInfo, PycInfo] + ([PyLazyClosureInfo] if HAS_DORMANT_DEPS else []),
)

def _wrap_with_debug(rule):
    # Macro callers pass freethreaded as None/True/False; the rule attr is a
    # string tri-state ("" inherits) whose values reject anything else.
    def helper(freethreaded = None, **kwargs):
        if type(freethreaded) == "bool":
            freethreaded = "true" if freethreaded else "false"
        if freethreaded != None:
            kwargs["freethreaded"] = freethreaded
        kwargs["debug"] = select({
            Label(":debug_venv_setting"): True,
            "//conditions:default": False,
        })
        if "lazy_graph" not in kwargs and "lazy_untraced" not in kwargs:
            kwargs.update(lazy_executable_kwargs(
                kwargs["name"],
                kwargs.get("deps"),
                visibility = kwargs.get("visibility"),
                testonly = kwargs.get("testonly"),
                declare_node = True,
            ))
        return rule(**kwargs)

    return helper

# The exposed venv of a test: `--@rules_py//py:precompile=sourceless` gives
# tests `pycache`, and the venv beside one must decide the same way.
_py_venv_test_sibling = rule(
    doc = """Build a Python virtual environment and execute its interpreter.""",
    implementation = _py_venv_rule_impl,
    attrs = _attrs | {"_test_ships_sources": attr.bool(default = True)},
    toolchains = _venv_toolchains,
    exec_groups = TYPE_CHECK_EXEC_GROUPS,
    executable = True,
    cfg = python_transition,
    provides = [DefaultInfo, ImportDirsInfo, VirtualenvInfo, PycInfo],
)

py_venv = _wrap_with_debug(_py_venv)

_py_venv_for_test = _wrap_with_debug(_py_venv_test_sibling)

# Attrs that the macro routes to the generated `py_venv`. Two flavors:
# venv-only (popped from kwargs, the launcher never sees them) and
# shared (copied into venv kwargs but kept in kwargs so they also reach
# the launcher rule).
_VENV_ONLY_ATTRS = [
    "type_deps",
    "type_check",
    "resolutions",
    "virtual_deps",
    "package_collisions",
    "include_system_site_packages",
    "indexed_imports",
    "python_version",
    "dep_group",
]

# Shared attrs are only forwarded when the venv is the executable
# variant (`expose_venv = True`). The lib variant doesn't read them, so
# leave them on the launcher kwargs only.
_SHARED_ATTRS = [
    # Launcher constructs `python <flags> main.py`; venv forwards them
    # to its REPL so `bazel run :name.venv` matches the binary's flags.
    "interpreter_options",
    # Forwarded so `bazel run :name.venv` sees the same env as `bazel
    # run :name`. The launcher reads venv's RunEnvironmentInfo too, so
    # the duplicate set is harmless (same keys, same values).
    "env",
    "env_inherit",
    # Forwarded so `bazel run :name.venv` ships the bytecode exactly when
    # `bazel run :name` does; unset, both follow --@rules_py//py:precompile.
    "precompile",
    "sourceless_as_pycache",
]

def _split_kwargs_for_venv(kwargs, expose_venv):
    """Build the kwargs dict to pass to the venv rule. `kwargs` is
    mutated: venv-only attrs are popped; shared attrs are copied (left
    in `kwargs` so they also reach the launcher) — but only for the
    executable variant.
    """
    venv_kwargs = {}
    for name in _VENV_ONLY_ATTRS:
        if name in kwargs:
            venv_kwargs[name] = kwargs.pop(name)
    if expose_venv:
        for name in _SHARED_ATTRS:
            if name in kwargs:
                venv_kwargs[name] = kwargs[name]
    return venv_kwargs

def py_binary_with_venv(py_rule, name, main, srcs = [], pyi_srcs = [], deps = [], data = [], imports = [], tags = None, testonly = None, visibility = None, isolated = True, expose_venv = None, expose_venv_link = False, freethreaded = None, **kwargs):
    """Split `py_rule(name, ...)` into a sibling py_venv target + a
    `py_rule` call routed at it via the internal `venv` rule
    attribute. Called for every `py_binary` / `py_test` macro invocation.

    `expose_venv = True` emits a public `:{name}.venv` py_venv:
    runnable (`bazel run :{name}.venv` drops into the hermetic
    interpreter) and pairable with `py_venv_link` for IDE integration.
    The venv inherits the binary's visibility. Default `None` (unset);
    treated as `False` unless `expose_venv_link = True` promotes it.

    `expose_venv_link = True` additionally emits a public
    `:{name}.venv_link` py_venv_link. `bazel run :{name}.venv_link`
    materialises a workspace-local symlink to the target's runfiles tree and
    prints the venv path below that link, suitable for pointing an IDE at.
    Implies `expose_venv = True` — the link target needs a public venv to
    point at. Passing `expose_venv = False, expose_venv_link = True`
    explicitly is contradictory and fails.

    All venv-shaping attrs (`deps`, `imports`, `package_collisions`,
    `include_*_site_packages`, `interpreter_options`) land on the
    sibling venv.
    """
    if expose_venv_link:
        if expose_venv == False:
            fail("py_binary/py_test {!r}: expose_venv_link = True requires a public venv to link, but expose_venv = False was passed explicitly. Drop expose_venv = False, or set expose_venv_link = False.".format(name))
        expose_venv = True
    else:
        expose_venv = bool(expose_venv)

    venv_kwargs = _split_kwargs_for_venv(kwargs, expose_venv)
    if not expose_venv:
        venv_kwargs["include_console_scripts"] = kwargs.get("include_console_scripts", False)
    if type(freethreaded) == "bool":
        freethreaded = "true" if freethreaded else "false"
    if freethreaded != None:
        venv_kwargs["freethreaded"] = freethreaded
    venv_kwargs["srcs"] = srcs
    venv_kwargs["pyi_srcs"] = pyi_srcs
    venv_kwargs["deps"] = deps
    venv_kwargs.update(lazy_executable_kwargs(name, deps, testonly = testonly))
    venv_kwargs["imports"] = imports
    venv_kwargs["data"] = data
    venv_kwargs["isolated"] = isolated

    # Target names can contain `/` (Bazel allows it), but venv labels
    # and the on-disk venv basename must be slash-free.
    safe_name = name.replace("/", "_")
    if expose_venv:
        venv_label = "{}.venv".format(name)
        venv_visibility = visibility
        venv_tags = None
        venv_rule = _py_venv_for_test if py_rule == _py_venv_exec_test else py_venv
    else:
        venv_label = "_{}.venv".format(safe_name)
        venv_visibility = ["//visibility:private"]
        venv_tags = ["manual"]
        venv_rule = _py_venv_lib

    venv_rule(
        name = venv_label,
        testonly = testonly,
        visibility = venv_visibility,
        tags = venv_tags,
        **venv_kwargs
    )

    if expose_venv_link:
        py_venv_link(
            name = "{}.venv_link".format(name),
            venv = ":" + venv_label,
            tags = tags,
            testonly = testonly,
            visibility = visibility,
        )

    # `deps` may name a binary or test, so it summarizes the lazy graph of
    # its own deps the way a library does.
    declare_lazy_node(name, deps, visibility = visibility, testonly = testonly)

    py_rule(
        name = name,
        main = main,
        srcs = srcs,
        # `data` lands on both targets: the venv merges it into the
        # runfiles every consumer inherits, while the launcher needs it
        # directly so `args` / `env` `$(location :data_file)` expansion
        # and the coverage walk can resolve the label (srcs are kept on
        # the launcher for the same reason).
        data = data,
        # Kept on the launcher, like `srcs`, so aspects visiting it see the stubs.
        pyi_srcs = pyi_srcs,
        tags = tags,
        testonly = testonly,
        visibility = visibility,
        venv = ":" + venv_label,
        isolated = isolated,
        **kwargs
    )

def py_venv_link(name, venv, link_name = None, **kwargs):
    """Emit a runnable target that materialises `venv` into the workspace.

    `bazel run :<name>` creates a symlink in `$BUILD_WORKING_DIRECTORY`
    (typically the workspace root) that points at the target's complete
    runfiles tree. The command prints `venv`'s nested path below that link;
    preserving the runfiles directory layout keeps the venv's relative paths
    valid for Python and IDEs. This requires directory-based runfiles; a
    manifest alone cannot expose a runfiles tree.

    The linked tree is a developer environment, so `include_console_scripts`
    defaults to `True` here, unlike on binaries: the link carries the venv's
    console-script wrappers and its `bin/activate`. Pass
    `include_console_scripts = False` to link the interpreter alone.

    Args:
        name: Runnable target name. `bazel run :<name>` materialises
            the runfiles symlink.
        venv: Label of a `py_venv` target to link. Typically the
            `:<binary_name>.venv` target auto-emitted by
            `py_binary(expose_venv = True, ...)`, or a standalone
            `py_venv` shared across many binaries.
        link_name: Workspace-relative basename for the created
            runfiles symlink. Defaults to a safely-escaped version of the
            target's package + venv name.
        **kwargs: Forwarded to the underlying `py_binary`.
    """
    link_script = str(Label("//py/private/py_venv:templates/link.py"))
    kwargs.setdefault("include_console_scripts", True)
    kwargs.setdefault("precompile", "off")
    _py_venv_exec(
        name = name,
        main = link_script,
        srcs = [link_script],
        args = [] + (["--name=" + link_name] if link_name else []),
        venv = venv,
        isolated = False,
        **kwargs
    )
