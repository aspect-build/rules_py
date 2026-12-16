"""The lazy-import graph of `py_library`, on Bazel's dormant dependencies.

A `py_library` may name imports that must not become edges of the build
graph: imports deferred into function bodies (`lazy_deps`) and imports under
`if TYPE_CHECKING:` (`type_deps`). Python tolerates the cycles they form; Bazel
does not. With `--experimental_dormant_deps`, each library declares a sibling
`<name>.lazy` node that records them as dormant dependencies, which create no
edge, and summarizes those reachable through the library's eager `deps`.
Executables turn the summary into real dependencies, only with
`--@rules_py//py:enable_lazy_deps`: without it no executable reads a node, and
`lazy_deps` join `deps`.

Two constraints of dormant dependencies, verified with Bazel 8.8.2 and 9.3,
shape the node:

- An attribute available to materializers (`for_dependency_resolution`)
  accepts only targets of a `dependency_resolution_rule`, or aliases to them:
  a `py_library`, a wheel or a `rules_python` target is refused with
  `prerequisite ... isn't`. A node therefore points at the nodes of its eager
  deps, never at the deps themselves.
- A materializer cannot read what another one materialized: an attribute with
  both `materializer` and `for_dependency_resolution = True` crashes analysis
  in Bazel 8.8.2 and 9.3 (https://github.com/bazelbuild/bazel/issues/33229) and
  is rejected at attribute definition time on Bazel master. Materialization
  therefore follows one lazy edge, `lazy_deps` must list the transitive closure
  of deferred imports, and `check_lazy_closure` enforces it.

Without the flag, `attr.dormant_label_list` does not exist; every definition
that needs it is guarded, so loading this file never fails.
"""

load("@bazel_skylib//rules:common_settings.bzl", "BuildSettingInfo")
load("//py/private/type_check:foreign_import_dirs.bzl", "foreign_import_dirs_aspect")

HAS_DORMANT_DEPS = hasattr(attr, "dormant_label_list")

LAZY_NODE_SUFFIX = ".lazy"

LAZY_DEPS_ENABLED = Label("//py/private:lazy_deps_enabled")

PyLazyGraphInfo = provider(
    doc = "The lazy imports a `py_library` and its eager deps leave out of the build graph.",
    fields = {
        "lazy": "depset of dormant dependencies needed at run time: `lazy_deps` of the library and of everything reachable through its eager `deps`.",
        "types": "depset of dormant dependencies needed only for type checking: `type_deps`, gathered the same way.",
    },
)

def _py_lazy_node_impl(ctx):
    return [PyLazyGraphInfo(
        lazy = depset(ctx.attr.lazy_deps, transitive = [dep[PyLazyGraphInfo].lazy for dep in ctx.attr.deps]),
        types = depset(ctx.attr.type_deps, transitive = [dep[PyLazyGraphInfo].types for dep in ctx.attr.deps]),
    )]

py_lazy_node = rule(
    doc = "The `<name>.lazy` node a `py_library` declares under `--experimental_dormant_deps`.",
    implementation = _py_lazy_node_impl,
    attrs = {
        "deps": attr.label_list(
            doc = "The nodes of the library's eager deps.",
            for_dependency_resolution = True,
            providers = [PyLazyGraphInfo],
        ),
        "lazy_deps": attr.dormant_label_list(doc = "The library's `lazy_deps`."),
        "type_deps": attr.dormant_label_list(doc = "The library's `type_deps`."),
    },
    dependency_resolution_rule = True,
    provides = [PyLazyGraphInfo],
) if HAS_DORMANT_DEPS else None

PyLazyClosureInfo = provider(
    doc = """What the closure check of an executable compares, carried by the real `py_library`.

Materialization follows one lazy edge only (a materializer that reads what
another one materialized crashes Bazel, bazelbuild/bazel#33229), so `lazy_deps` must list the
transitive closure of a library's deferred imports. An executable checks that
every library whose `lazy_deps` its lazy graph materializes has them in its
runtime closure.""",
    fields = {
        "present": "depset of the label strings of the libraries in this target's runtime closure: itself and its deps.",
        "required": "depset of struct(owner, dep): each library of the closure the lazy graph follows to, with each label of its own `lazy_deps`.",
        "has_dormant_type_deps": "bool: whether this target or any transitive dependency carries dormant `type_deps` not yet materialized onto `PyInfo` under `--@rules_py//py:enable_lazy_deps`.",
        "has_untraced_dormant_type_deps": "bool: whether any transitive dependency carries dormant `type_deps` along a path the `.lazy` node graph did not trace.",
    },
)

LAZY_LIBRARY_ATTRS = {
    "lazy_dep_labels": attr.string_list(
        doc = "Internal, set by the `py_library` macro: the labels of `lazy_deps`, for the closure check of executables.",
    ),
    "lazy_untraced": attr.bool(
        doc = "Internal, set by the macros: whether `deps` is a `select()`, which the lazy graph cannot follow.",
    ),
    "resolutions_untraced": attr.bool(
        doc = "Internal, set by the macros: whether `resolutions` is untraced by the lazy graph (a `select()`, or skipped because `deps` is a `select()`).",
        default = False,
    ),
    "type_check_explicit": attr.bool(
        doc = "Internal, set by the macros: whether `type_check` was set explicitly on the target.",
        default = False,
    ),
    "dep_labels": attr.string_list(
        doc = "Internal, set by the macros: the labels of `deps` as written, before aliases resolve, for the closure check.",
    ),
    "_enable_lazy_deps": attr.label(default = "//py:enable_lazy_deps"),
} if HAS_DORMANT_DEPS else {}

_EMPTY_CLOSURE = PyLazyClosureInfo(
    present = depset(),
    required = depset(),
    has_dormant_type_deps = False,
    has_untraced_dormant_type_deps = False,
)

def lazy_deps_enabled(ctx):
    """Whether `--@rules_py//py:enable_lazy_deps` is set for this target.

    Args:
        ctx: rule context of a target with `LAZY_LIBRARY_ATTRS` or `LAZY_EXECUTABLE_ATTRS`.

    Returns:
        bool; False without `--experimental_dormant_deps`.
    """
    flag = getattr(ctx.attr, "_enable_lazy_deps", None)
    return flag != None and flag[BuildSettingInfo].value

def _traced(label, untraced, targets):
    """The targets whose `.lazy` node the graph of `label` points at.

    The node graph keeps the deps of the same repository and drops a
    `select()`; a requirement only travels along the edges it keeps, so a
    library the graph cannot reach falls back to failing at run time.
    """
    if untraced:
        return []
    return [target for target in targets if target.label.repo_name == label.repo_name]

def lazy_closure_info(
        ctx,
        lazy_dep_labels,
        deps,
        has_dormant_type_deps = False,
        type_deps = [],
        resolutions = [],
        untraced_deps = [],
        materialized = False):
    """The `PyLazyClosureInfo` of a library, or of an executable used as a dep.

    Args:
        ctx: rule context, with `LAZY_LIBRARY_ATTRS` or `LAZY_EXECUTABLE_ATTRS`.
        lazy_dep_labels: label strings of the target's own `lazy_deps`.
        deps: the target's direct runtime deps.
        has_dormant_type_deps: whether this target directly declares dormant
            `type_deps` (literal-list entries when `--@rules_py//py:enable_lazy_deps`
            is enabled).
        type_deps: direct eager `type_deps` targets (never traced by `.lazy`).
        resolutions: targets from this target's `resolutions` dict.
        untraced_deps: additional runtime deps not traced by this target's
            `.lazy` node for `type_deps` materialization (such as materialized
            `lazy_deps` on a terminal).
        materialized: whether this target materializes its traced `.lazy`
            `type_deps` onto `PyInfo` (True on `py_venv`).

    Returns:
        PyLazyClosureInfo, empty without `--@rules_py//py:enable_lazy_deps`.
    """
    if not lazy_deps_enabled(ctx):
        return _EMPTY_CLOSURE
    label = ctx.label
    all_runtime = deps + untraced_deps
    infos = [dep[PyLazyClosureInfo] for dep in all_runtime if PyLazyClosureInfo in dep]
    traced_required = [
        dep[PyLazyClosureInfo]
        for dep in _traced(label, ctx.attr.lazy_untraced, all_runtime)
        if PyLazyClosureInfo in dep
    ]
    traced_deps = [
        dep[PyLazyClosureInfo]
        for dep in _traced(label, ctx.attr.lazy_untraced, deps)
        if PyLazyClosureInfo in dep
    ]
    untraced_dep_infos = [
        dep[PyLazyClosureInfo]
        for dep in deps
        if PyLazyClosureInfo in dep and (ctx.attr.lazy_untraced or dep.label.repo_name != label.repo_name)
    ] + [
        dep[PyLazyClosureInfo]
        for dep in untraced_deps
        if PyLazyClosureInfo in dep
    ]
    type_dep_infos = [dep[PyLazyClosureInfo] for dep in type_deps if PyLazyClosureInfo in dep]
    traced_resolutions = [
        dep[PyLazyClosureInfo]
        for dep in _traced(label, ctx.attr.resolutions_untraced, resolutions)
        if PyLazyClosureInfo in dep
    ]
    untraced_resolution_infos = [
        dep[PyLazyClosureInfo]
        for dep in resolutions
        if PyLazyClosureInfo in dep and (ctx.attr.resolutions_untraced or dep.label.repo_name != label.repo_name)
    ]
    has_untraced = (
        any([info.has_untraced_dormant_type_deps for info in traced_deps]) or
        any([info.has_untraced_dormant_type_deps for info in traced_resolutions]) or
        any([info.has_dormant_type_deps for info in untraced_dep_infos]) or
        any([info.has_dormant_type_deps for info in type_dep_infos]) or
        any([info.has_dormant_type_deps for info in untraced_resolution_infos])
    )
    has_any = has_untraced if materialized else (
        has_dormant_type_deps or
        has_untraced or
        any([info.has_dormant_type_deps for info in traced_deps]) or
        any([info.has_dormant_type_deps for info in traced_resolutions])
    )
    return PyLazyClosureInfo(
        present = depset(
            [str(label)] + [str(dep.label) for dep in all_runtime] + ctx.attr.dep_labels,
            transitive = [info.present for info in infos],
        ),
        required = depset(
            [struct(owner = str(label), dep = dep) for dep in lazy_dep_labels],
            transitive = [info.required for info in traced_required],
        ),
        has_dormant_type_deps = has_any,
        has_untraced_dormant_type_deps = has_untraced,
    )

def check_lazy_closure(ctx, targets):
    """Fails analysis when a library of the closure misses one of its `lazy_deps`.

    `targets` are the executable's deps and the libraries it materialized. A
    dormant label it materialized counts as present as written, so an alias
    in `lazy_deps` (a wheel of a hub, for instance) matches its entry.

    Args:
        ctx: rule context of the executable.
        targets: its runtime deps, materialized ones included.
    """
    if not lazy_deps_enabled(ctx):
        return
    required = depset(transitive = [
        target[PyLazyClosureInfo].required
        for target in _traced(ctx.label, ctx.attr.lazy_untraced, targets)
        if PyLazyClosureInfo in target
    ]).to_list()
    if not required:
        return
    infos = [target[PyLazyClosureInfo] for target in targets if PyLazyClosureInfo in target]
    requested = [
        str(dormant_label(dep))
        for node in getattr(ctx.attr, "lazy_graph", [])
        for dep in node[PyLazyGraphInfo].lazy.to_list()
    ]
    present = {label: True for label in depset(
        [str(target.label) for target in targets] + requested + ctx.attr.dep_labels,
        transitive = [info.present for info in infos],
    ).to_list()}
    missing = {}
    for item in required:
        if item.dep not in present:
            missing.setdefault(item.dep, []).append(item.owner)
    if not missing:
        return
    lines = [
        "  {} (in lazy_deps of {})".format(dep, ", ".join(sorted(owners)))
        for dep, owners in sorted(missing.items())
    ]
    fail(("{}: lazy_deps are materialized one edge deep (https://github.com/bazelbuild/bazel/issues/33229), " +
          "so they must list the transitive closure of " +
          "deferred imports. These libraries are lazily imported by others in the closure but are in no " +
          "lazy_deps or deps this target reaches:\n{}\nAdd them to lazy_deps of the library that lazily " +
          "imports the first library of each chain.").format(ctx.label, "\n".join(lines)))

def _materialize_lazy(ctx):
    return depset(transitive = [node[PyLazyGraphInfo].lazy for node in ctx.attr.lazy_graph]).to_list()

def _materialize_types(ctx):
    return depset(transitive = [node[PyLazyGraphInfo].types for node in ctx.attr.lazy_graph]).to_list()

LAZY_EXECUTABLE_ATTRS = dict(LAZY_LIBRARY_ATTRS, **{
    "lazy_graph": attr.label_list(
        doc = "Internal, set by the macros: the target's own `.lazy` node, read to materialize the `lazy_deps` of its `deps`.",
        for_dependency_resolution = True,
        providers = [PyLazyGraphInfo],
    ),
    "_lazy": attr.label_list(
        aspects = [foreign_import_dirs_aspect],
        materializer = _materialize_lazy,
    ),
    # Read from the same `lazy_graph` as `_lazy`, not from what `_lazy`
    # materialized: Bazel does not support chained materializers.
    "_lazy_types": attr.label_list(
        aspects = [foreign_import_dirs_aspect],
        materializer = _materialize_types,
    ),
}) if HAS_DORMANT_DEPS else {}

def lazy_deps_of(ctx):
    """The libraries an executable materialized from the `lazy_deps` of its closure.

    Args:
        ctx: rule context.

    Returns:
        list of targets, empty without `--experimental_dormant_deps`.
    """
    return getattr(ctx.attr, "_lazy", [])

def type_deps_of(ctx):
    """The libraries an executable materialized from the `type_deps` of its closure.

    They feed only the type-checking fields (`transitive_pyi_files`,
    `pyi_imports`, `pyi_import_dirs`), never runfiles or imports.

    Args:
        ctx: rule context.

    Returns:
        list of targets, empty without `--experimental_dormant_deps`.
    """
    return getattr(ctx.attr, "_lazy_types", [])

def dormant_label(dep):
    """The label of a dormant dependency.

    `label` is a method on Bazel 8 and a field on Bazel 9.

    Args:
        dep: a dormant dependency.

    Returns:
        its Label.
    """
    label = dep.label
    return label if type(label) == "Label" else label()

def lazy_node_label(dep):
    """The `<name>.lazy` node a `py_library` target declares.

    Args:
        dep: Label of the library.

    Returns:
        Label of its node.
    """
    return dep.same_package_label(dep.name + LAZY_NODE_SUFFIX)

def lazy_graph_deps(deps, repo_name):
    """The nodes a library's node points at, derived from its eager `deps`.

    A node cannot point at anything but another node. Deps of other
    repositories (wheels, `rules_python` targets, libraries of other modules)
    are left out, and so is a `select()`, which a node cannot hold. So is a
    target of the calling package already declared without a node. A target
    of another package of the same repository that is not a rules_py library,
    binary or test (an alias, a `rules_python` or proto target) needs a
    `<dep>.lazy` declared beside it, usually an alias to
    `@rules_py//py:no_lazy_graph`.

    Args:
        deps: the library's `deps`: a list of labels, a `select()`, or None.
        repo_name: canonical name of the library's repository.

    Returns:
        list of node labels.
    """
    if deps == None or type(deps) not in ("list", "tuple"):
        return []
    return [lazy_node_label(dep) for dep in deps if dep.repo_name == repo_name and not _known_without_node(dep)]

def _known_without_node(dep):
    """Whether `dep` is a target of this package already declared without a node.

    Every macro that declares a node does so next to its target, so a target
    of the calling package that exists without `<name>.lazy` (a `genrule`, a
    proto or `rules_python` target, a test fixture) has none and is left out.
    A target declared later in the file, or in another package, cannot be
    seen and is assumed to have one.
    """
    if dep.package != native.package_name() or native.existing_rule(dep.name) == None:
        return False
    return native.existing_rule(dep.name + LAZY_NODE_SUFFIX) == None

def dep_labels(deps):
    """The labels of `deps` as written, for the `dep_labels` attribute; empty for a `select()`.

    For use in macros only: it resolves labels against the calling package.
    """
    if type(deps) not in ("list", "tuple"):
        return []
    return [str(native.package_relative_label(dep)) for dep in deps]

def is_select(deps):
    """Whether a macro received `deps` as a `select()`, which no node can follow."""
    return deps != None and type(deps) not in ("list", "tuple")

def _resolution_deps(resolutions):
    return list(resolutions.values()) if type(resolutions) == "dict" else []

def lazy_executable_kwargs(name, deps, resolutions = None, visibility = None, testonly = None, declare_node = False):
    """The lazy-graph attributes a macro hands an executable rule.

    `lazy_graph` is the target's own `<name>.lazy` node with
    `--@rules_py//py:enable_lazy_deps` and nothing without it: without the
    flag no `<dep>.lazy` may be resolved, since a dep without one would fail
    the build of an executable that never asked for lazy imports.

    For use in macros only: it resolves labels against the calling package.

    Args:
        name: name of the node's owner, which locates its repository.
        deps: its `deps`: a list of labels, a `select()`, or None.
        resolutions: its `resolutions` dict, a `select()`, or None; literal
            dict values are also traced in the lazy graph.
        visibility: visibility of the owner, given to a node declared here.
        testonly: testonly of the owner.
        declare_node: whether to declare `<name>.lazy` too, for an owner
            whose macro does not declare it already.

    Returns:
        dict of attributes; empty without `--experimental_dormant_deps`.
    """
    if not HAS_DORMANT_DEPS:
        return {}
    if is_select(deps):
        return {"lazy_untraced": True, "resolutions_untraced": True}
    labels = {
        "dep_labels": dep_labels(deps),
        "resolutions_untraced": is_select(resolutions),
    }
    graph_inputs = list(deps or []) + _resolution_deps(resolutions)
    if not lazy_graph_deps(
        [native.package_relative_label(dep) for dep in graph_inputs],
        native.package_relative_label(":" + name).repo_name,
    ):
        return labels
    if declare_node:
        declare_lazy_node(name, deps, resolutions = resolutions, visibility = visibility, testonly = testonly)
    return labels | {"lazy_graph": select({
        LAZY_DEPS_ENABLED: [":" + name + LAZY_NODE_SUFFIX],
        "//conditions:default": [],
    })}

def declare_lazy_node(name, deps, lazy_deps = [], type_deps = [], resolutions = None, visibility = None, testonly = None):
    """Declares the `<name>.lazy` node of a target that may appear in `deps`.

    A `py_library` records its own `lazy_deps` and `type_deps`; a `py_binary`
    or `py_test`, which `deps` may name too, records none and only summarizes
    those of its eager deps. Declares nothing without
    `--experimental_dormant_deps`.

    Args:
        name: name of the target the node belongs to.
        deps: the target's `deps`: a list of labels, a `select()`, or None.
        lazy_deps: the target's own `lazy_deps`.
        type_deps: the target's own `type_deps`.
        resolutions: the target's `resolutions` dict, a `select()`, or None.
        visibility: visibility of the target.
        testonly: testonly of the target.
    """
    if not HAS_DORMANT_DEPS:
        return
    graph_inputs = (list(deps) if type(deps) in ("list", "tuple") else []) + _resolution_deps(resolutions)
    py_lazy_node(
        name = name + LAZY_NODE_SUFFIX,
        visibility = visibility,
        deps = lazy_graph_deps(
            [native.package_relative_label(dep) for dep in graph_inputs] if graph_inputs else None,
            native.package_relative_label(":" + name).repo_name,
        ),
        lazy_deps = lazy_deps,
        type_deps = type_deps,
        testonly = testonly,
        # Graph only: nothing builds from a node, so `bazel build //...` skips it.
        tags = ["manual"],
    )

def py_lazy_graph_leaf(name, tags = [], **kwargs):
    """A node with no lazy imports, for targets that are not a `py_library`.

    Without `--experimental_dormant_deps` it is an empty `filegroup`, so an
    alias that points at it still resolves when the flag is turned off.

    Args:
        name: name of the node.
        tags: tags of the node; `manual` is always added.
        **kwargs: common attributes of the node, such as `visibility`.
    """
    tags = tags if "manual" in tags else tags + ["manual"]
    if HAS_DORMANT_DEPS:
        py_lazy_node(name = name, tags = tags, **kwargs)
    else:
        native.filegroup(name = name, tags = tags, **kwargs)
