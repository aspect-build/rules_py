"""A re-implementation of [py_library](https://bazel.build/reference/be/python#py_library).

Supports "virtual" dependencies with a `virtual_deps` attribute, which lists packages which are required
without binding them to a particular version of that package.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("@rules_cc//cc/common:cc_info.bzl", "CcInfo")
load("//py/private:import_dirs_info.bzl", "ImportDirsInfo", "get_import_dirs", "get_pyi_import_dirs")
load("//py/private:lazy_graph.bzl", "HAS_DORMANT_DEPS", "LAZY_LIBRARY_ATTRS", "PyLazyClosureInfo", "lazy_closure_info", "lazy_deps_of")
load("//py/private:providers.bzl", "PyWheelsInfo")
load("//py/private:pth.bzl", "dep_import_dirs", "make_import_dirs_depset", "make_imports_depset", "own_import_dirs", "own_import_paths")
load("//py/private:py_info.bzl", "PyInfo")
load("//py/private:py_info_interop.bzl", "RulesPythonPyInfo", "get_py_info", "get_pyi_imports", "get_transitive_pyi_files", "get_transitive_sources", "has_py_info")
load("//py/private:pyc.bzl", "PYC_ATTRS", "PYC_OUTPUT_GROUP", "PYC_TOOLCHAINS", "PycInfo", "compile_pyc")
load("//py/private:transitions.bzl", "reset_python_flags_transition")
load("//py/private/type_check:foreign_import_dirs.bzl", "foreign_import_dirs_aspect")
load("//py/private/type_check:type_check.bzl", "TYPE_CHECK_ATTRS", "TYPE_CHECK_EXEC_GROUPS", "type_check_action")

def _is_type_stub(file):
    return file.extension == "pyi"

def _type_stubs(files):
    return [file for file in files if _is_type_stub(file)]

def _runtime_sources(files):
    return [file for file in files if not _is_type_stub(file)]

def _runtime_deps(ctx):
    """`deps`, plus what an executable materialized from `lazy_deps`."""
    return getattr(ctx.attr, "deps", []) + lazy_deps_of(ctx)

def _make_instrumented_files_info(ctx):
    return coverage_common.instrumented_files_info(
        ctx,
        source_attributes = ["srcs"],
        dependency_attributes = ["data", "deps"],
        extensions = ["py"],
    )

def _make_srcs_depset(ctx, extra_depsets = []):
    # `deps` may carry rules_py's PyInfo or native @rules_python's; both expose
    # `transitive_sources`. See py_info_interop.bzl.
    return depset(
        order = "postorder",
        direct = _runtime_sources(ctx.files.srcs),
        transitive = [
            get_transitive_sources(target)
            for target in _runtime_deps(ctx)
            if has_py_info(target)
        ] + extra_depsets,
    )

def _direct_type_stubs(ctx):
    # Stubs may sit in `srcs` beside their modules or in `pyi_srcs`, which
    # mirrors rules_python's attribute. Rules that reuse these helpers without
    # declaring `pyi_srcs` simply contribute none.
    return _type_stubs(ctx.files.srcs) + getattr(ctx.files, "pyi_srcs", [])

def _make_pyi_depset(ctx, extra_depsets = []):
    # Stubs are partitioned out of `transitive_sources` to match rules_python's
    # PyInfo shape, where `.pyi` files never count as runtime sources.
    # `type_deps` contribute their whole closure here and nowhere else, so a
    # type checker sees them while runfiles, imports and wheels do not.
    type_deps = getattr(ctx.attr, "type_deps", [])
    return depset(
        order = "postorder",
        direct = _direct_type_stubs(ctx),
        transitive = [
            get_transitive_pyi_files(target)
            for target in _runtime_deps(ctx)
        ] + [
            depset(transitive = [get_transitive_sources(target), get_transitive_pyi_files(target)])
            for target in type_deps
        ] + extra_depsets,
    )

def _make_pyi_imports_depset(ctx, extra_depsets = []):
    """Import roots only type checkers need; never written to a `.pth`."""
    type_deps = getattr(ctx.attr, "type_deps", [])
    return depset(transitive = extra_depsets + [
        get_pyi_imports(target)
        for target in _runtime_deps(ctx)
    ] + [
        depset(transitive = [get_py_info(target).imports, get_pyi_imports(target)])
        for target in type_deps
    ])

def _make_import_dirs_depset(ctx, extra_depsets = []):
    imports = getattr(ctx.attr, "imports", [])
    deps = _runtime_deps(ctx)
    import_paths = own_import_paths(imports, ctx.workspace_name, ctx.label)
    own_files = ctx.files.srcs + getattr(ctx.files, "pyi_srcs", [])
    import_dirs = own_import_dirs(import_paths, own_files, ctx.workspace_name)
    import_dirs += dep_import_dirs(import_paths[:len(imports)], deps, ctx.workspace_name)
    return make_import_dirs_depset(
        deps = deps,
        import_dirs = import_dirs,
        extra_depsets = extra_depsets,
    )

def _make_pyi_import_dirs_depset(ctx, extra_depsets = []):
    """The `import_dirs` counterpart of `_make_pyi_imports_depset`."""
    return depset(transitive = extra_depsets + [
        get_pyi_import_dirs(target)
        for target in _runtime_deps(ctx)
    ] + [
        depset(transitive = [get_import_dirs(target), get_pyi_import_dirs(target)])
        for target in getattr(ctx.attr, "type_deps", [])
    ])

def _make_virtual_depset(ctx):
    return depset(
        order = "postorder",
        direct = getattr(ctx.attr, "virtual_deps", []),
        transitive = [
            target[PyInfo].virtual_dependencies
            for target in _runtime_deps(ctx)
            if PyInfo in target
        ],
    )

def _make_resolved_virtual_depset(target):
    # Default outputs stand in for sources only when the target has no PyInfo.
    if has_py_info(target):
        return get_transitive_sources(target)
    return target[DefaultInfo].files

def _make_virtual_resolutions_depset(ctx):
    return depset(
        order = "postorder",
        direct = [
            struct(virtual = k, target = v)
            for k, v in ctx.attr.resolutions.items()
        ],
        transitive = [
            target[PyInfo].virtual_resolutions
            for target in _runtime_deps(ctx)
            if PyInfo in target
        ],
    )

def _target_virtual_resolutions(target):
    if PyInfo in target:
        return target[PyInfo].virtual_resolutions
    return depset()

def _select_virtual_resolutions(declared_list, all_resolutions, get_resolutions = None, max_steps = None):
    if not declared_list:
        return [], []
    if get_resolutions == None:
        get_resolutions = _target_virtual_resolutions

    declared_order = list(declared_list)
    declared = {v: True for v in declared_order}
    candidates = list(all_resolutions)
    candidate_set = {r: True for r in candidates}
    expanded = {}
    limit = len(candidates) + 64 if max_steps == None else max_steps

    for _ in range(limit):
        frontier = [
            resolution
            for resolution in candidates
            if resolution.virtual in declared and resolution not in expanded
        ]
        if not frontier:
            break
        for resolution in frontier:
            expanded[resolution] = True
            target = resolution.target
            if PyInfo in target and target[PyInfo].virtual_dependencies:
                for v in target[PyInfo].virtual_dependencies.to_list():
                    if v not in declared:
                        declared[v] = True
                        declared_order.append(v)
            extra_resolutions = get_resolutions(target)
            if extra_resolutions:
                for r in extra_resolutions.to_list():
                    if r not in candidate_set:
                        candidate_set[r] = True
                        candidates.append(r)

    pending = [
        resolution
        for resolution in candidates
        if resolution.virtual in declared and resolution not in expanded
    ]
    if pending:
        fail("Virtual dependency resolution did not converge within {} iterations.".format(limit))

    selected = [
        resolution
        for resolution in candidates
        if resolution.virtual in declared
    ]
    return selected, declared_order

def _resolve_virtuals(ctx):
    resolutions, virtual = _select_virtual_resolutions(
        _make_virtual_depset(ctx).to_list(),
        _make_virtual_resolutions_depset(ctx).to_list(),
    )

    # Check for duplicate virtual dependency names. Those that map to the same resolution target would have been merged by the depset for us.
    seen = {}
    v_srcs = []
    v_pyi_files = []
    v_pyi_imports = []
    v_runfiles = []
    v_imports = []
    v_import_dirs = []
    v_pyi_import_dirs = []
    v_wheels = []

    for i, resolution in enumerate(resolutions):
        if resolution.virtual in seen:
            conflicts_with = resolutions[seen[resolution.virtual]].target
            fail("Conflict in virtual dependency resolutions while resolving '{}'. Dependency is resolved by {} and {}".format(resolution.virtual, str(resolution.target), str(conflicts_with)))

        seen[resolution.virtual] = i

        v_srcs.append(_make_resolved_virtual_depset(resolution.target))
        v_pyi_files.append(get_transitive_pyi_files(resolution.target))
        v_pyi_imports.append(get_pyi_imports(resolution.target))
        v_import_dirs.append(get_import_dirs(resolution.target))
        v_pyi_import_dirs.append(get_pyi_import_dirs(resolution.target))
        v_runfiles.append(resolution.target[DefaultInfo].default_runfiles.files)
        if PyWheelsInfo in resolution.target:
            v_wheels.append(resolution.target[PyWheelsInfo].wheels)

        info = get_py_info(resolution.target)
        if info:
            v_imports.append(info.imports)

    missing = [v for v in virtual if v not in seen]
    if len(missing) > 0:
        fail("The following dependencies were marked as virtual, but no concrete label providing them was given: {}".format(", ".join(missing)))

    return struct(
        targets = [resolution.target for resolution in resolutions],
        srcs = v_srcs,
        pyi_files = v_pyi_files,
        pyi_imports = v_pyi_imports,
        runfiles = v_runfiles,
        imports = v_imports,
        import_dirs = v_import_dirs,
        pyi_import_dirs = v_pyi_import_dirs,
        wheels = v_wheels,
    )

def _make_imports_depset(ctx, extra_imports_depsets = []):
    deps = _runtime_deps(ctx)
    return make_imports_depset(
        deps = deps,
        imports = getattr(ctx.attr, "imports", []),
        workspace_name = ctx.workspace_name,
        label = ctx.label,
        extra_imports_depsets = extra_imports_depsets,
        # A library with neither sources nor data puts nothing at its
        # repository's root, and Python 3.15 reports every `.pth` path that does
        # not exist. Data can hold an importable file, such as a prebuilt
        # extension module. A dep without rules_py's PyInfo (such as a
        # @rules_python target or a cc_library) does not add its repo root to
        # `imports`, so a wrapper over such a dep from the same repo must keep
        # the root. A dep from another repo needs that other repo's root, not
        # this one.
        include_repo_root = bool(
            getattr(ctx.attr, "srcs", []) or
            getattr(ctx.attr, "data", []) or
            any([PyInfo not in target and target.label.repo_name == ctx.label.repo_name for target in deps]),
        ),
    )

def _make_wheels_depset(ctx, extra_depsets = []):
    """Collect PyWheelsInfo.wheels across deps and optional resolved virtuals.

    Used by downstream rules that want a flat list of wheels (with their
    declared top-level names) in the transitive closure, for building a
    merged site-packages via symlinks. Postorder defines permissive collision
    precedence: left-to-right transitive children precede direct elements.
    Depsets remove duplicates, so a later edge cannot refresh an element's
    position.

    https://bazel.build/rules/lib/builtins/depset#order
    """
    transitive = [
        target[PyWheelsInfo].wheels
        for target in _runtime_deps(ctx)
        if PyWheelsInfo in target
    ] + extra_depsets
    return depset(order = "postorder", transitive = transitive)

def _make_merged_runfiles(ctx, extra_depsets = [], extra_runfiles = [], extra_runfiles_depsets = []):
    runfiles_targets = _runtime_deps(ctx) + getattr(ctx.attr, "data", [])
    runfiles = ctx.runfiles(
        files = getattr(ctx.files, "data", []) + extra_runfiles,
        transitive_files = depset(
            transitive = extra_depsets,
        ),
    )

    runfiles = runfiles.merge_all([
        target[DefaultInfo].default_runfiles
        for target in runfiles_targets
    ] + extra_runfiles_depsets)

    return runfiles

def _py_library_impl(ctx):
    transitive_srcs = _make_srcs_depset(ctx)
    transitive_pyi_files = _make_pyi_depset(ctx)
    imports = _make_imports_depset(ctx)
    pyi_imports = _make_pyi_imports_depset(ctx)
    import_dirs = _make_import_dirs_depset(ctx)
    pyi_import_dirs = _make_pyi_import_dirs_depset(ctx)
    virtuals = _make_virtual_depset(ctx)
    resolutions = _make_virtual_resolutions_depset(ctx)
    runfiles = _make_merged_runfiles(ctx)
    instrumented_files_info = _make_instrumented_files_info(ctx)
    wheels = _make_wheels_depset(ctx)

    pyc = compile_pyc(ctx, ctx.files.srcs, ctx.attr.deps)
    providers = [
        DefaultInfo(
            files = depset(direct = ctx.files.srcs + ctx.files.pyi_srcs),
            default_runfiles = runfiles,
        ),
        PyInfo(
            imports = imports,
            pyi_imports = pyi_imports,
            transitive_sources = transitive_srcs,
            transitive_pyi_files = transitive_pyi_files,
            virtual_dependencies = virtuals,
            virtual_resolutions = resolutions,
        ),
        ImportDirsInfo(
            import_dirs = import_dirs,
            pyi_import_dirs = pyi_import_dirs,
        ),
        PyWheelsInfo(
            wheels = wheels,
        ),
        OutputGroupInfo(**{
            PYC_OUTPUT_GROUP: pyc.all,
            "_validation": type_check_action(
                ctx,
                # A library's own virtual deps only resolve in the binaries
                # that pick an implementation, so its imports of them can't
                # be checked here.
                srcs = [] if getattr(ctx.attr, "virtual_deps", None) else ctx.files.srcs + getattr(ctx.files, "pyi_srcs", []),
                transitive_sources = transitive_srcs,
                transitive_pyi_files = transitive_pyi_files,
                import_dirs = import_dirs,
                pyi_import_dirs = pyi_import_dirs,
            ),
        }),
        PycInfo(transitive = pyc.all, own = pyc.own, precompile = None, runfiles_without_pyc = None, tag = pyc.tag, runfiles_bytecode = None),
        instrumented_files_info,
    ]

    if HAS_DORMANT_DEPS:
        providers.append(lazy_closure_info(ctx, ctx.attr.lazy_dep_labels, ctx.attr.deps))
    if getattr(ctx.attr, "_emit_rules_python_providers", None) and ctx.attr._emit_rules_python_providers[BuildSettingInfo].value:
        # Compatibility shim for trees mid-migration: keeps not-yet-converted
        # @rules_python py_* targets able to depend on this library.
        # Only the fields rules_py models are populated; virtual deps are
        # unrepresentable, so a @rules_python consumer never sees them.
        # `type_deps` import roots are merged in as rules_python does, so a
        # type-check aspect reading this provider resolves them.
        providers.append(RulesPythonPyInfo(
            imports = depset(transitive = [imports, pyi_imports]),
            transitive_sources = transitive_srcs,
            direct_pyi_files = depset(_direct_type_stubs(ctx)),
            transitive_pyi_files = transitive_pyi_files,
        ))

    return providers

_attrs = dict({
    "srcs": attr.label_list(
        doc = """Python source files.

        `.pyi` type stubs listed here are carried as `PyInfo.transitive_pyi_files`
        rather than as runtime sources.""",
        allow_files = True,
    ),
    "pyi_srcs": attr.label_list(
        doc = """Type definition files, typically `.pyi` stubs, for this target's modules.

        Like stubs listed in `srcs`, they are carried as `PyInfo.transitive_pyi_files`
        and never enter runfiles. Use this attribute when the runtime module comes from
        another rule, such as a native extension or generated code, or when a target
        ships only stubs. Matches rules_python's attribute of the same name.""",
        allow_files = True,
    ),
    "deps": attr.label_list(
        doc = "Targets that produce Python code, commonly `py_library` rules.",
        # This attribute — shared by py_library, py_binary and py_test — is the
        # public surface that supports rules_python interop: a dep may carry
        # rules_py's PyInfo, or native @rules_python's PyInfo (e.g. a
        # py_proto_library). Reads go through py_info_interop.bzl's accessors;
        # rules_py emits @rules_python providers only under the
        # migration-only //py:emit_rules_python_providers flag.
        providers = [[PyInfo], [RulesPythonPyInfo], [CcInfo]],
        aspects = [foreign_import_dirs_aspect],
    ),
    "type_deps": attr.label_list(
        doc = """Dependencies needed only for type checking.

        These satisfy imports guarded by `typing.TYPE_CHECKING`. Their sources,
        stubs and wheels are carried in `PyInfo.transitive_pyi_files` for type
        checkers, but never become part of a runnable program: they are left
        out of runfiles, `sys.path`, the venv's site-packages, image layers, and
        pex files.""",
        providers = [[PyInfo], [RulesPythonPyInfo]],
        aspects = [foreign_import_dirs_aspect],
    ),
    "data": attr.label_list(
        doc = """Runtime dependencies of the program.

        The transitive closure of the `data` dependencies will be available in the `.runfiles`
        folder for this binary/test. The program may optionally use the Runfiles lookup library to
        locate the data files, see https://pypi.org/project/bazel-runfiles/.
        Data is analyzed in the inherited caller configuration. Put artifacts
        that must match the terminal's Python environment in `deps`.
        """,
        allow_files = True,
        cfg = reset_python_flags_transition,
    ),
    "imports": attr.string_list(
        doc = "List of import directories to be added to the PYTHONPATH.",
        default = [],
    ),
    "resolutions": attr.string_keyed_label_dict(
        doc = """Satisfy a virtual_dep with a mapping from external package name to the label of an installed package that provides it.
        See virtual_deps.
        """,
        providers = [[PyInfo], [RulesPythonPyInfo]],
        aspects = [foreign_import_dirs_aspect],
    ),
}, **TYPE_CHECK_ATTRS)

_providers = [
    DefaultInfo,
    ImportDirsInfo,
    PyInfo,
    PycInfo,
]

py_library_utils = struct(
    # keep-sorted
    attrs = _attrs,
    implementation = _py_library_impl,
    make_import_dirs_depset = _make_import_dirs_depset,
    make_imports_depset = _make_imports_depset,
    make_merged_runfiles = _make_merged_runfiles,
    make_pyi_depset = _make_pyi_depset,
    make_pyi_import_dirs_depset = _make_pyi_import_dirs_depset,
    make_pyi_imports_depset = _make_pyi_imports_depset,
    make_srcs_depset = _make_srcs_depset,
    make_wheels_depset = _make_wheels_depset,
    py_library_providers = _providers,
    resolve_virtuals = _resolve_virtuals,
    select_virtual_resolutions = _select_virtual_resolutions,
)

py_library = rule(
    implementation = py_library_utils.implementation,
    attrs = dict({
        "virtual_deps": attr.string_list(allow_empty = True, default = []),
        "_emit_rules_python_providers": attr.label(default = "//py/private:emit_rules_python_providers"),
    }, **dict(py_library_utils.attrs, **dict(PYC_ATTRS, **LAZY_LIBRARY_ATTRS))),
    provides = py_library_utils.py_library_providers + ([PyLazyClosureInfo] if HAS_DORMANT_DEPS else []),
    toolchains = PYC_TOOLCHAINS,
    exec_groups = TYPE_CHECK_EXEC_GROUPS,
)
