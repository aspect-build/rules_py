"""The lazy-import graph of `py_library`, on Bazel's dormant dependencies.

A `py_library` may name imports that must not become edges of the build
graph: imports deferred into function bodies (`lazy_deps`) and imports under
`if TYPE_CHECKING:` (`type_deps`). Python tolerates the cycles they form; Bazel
does not. With `--experimental_dormant_deps`, each library declares a sibling
`<name>.lazy` node that records them as dormant dependencies, which create no
edge, and summarizes those reachable through the library's eager `deps`.
Executables turn the summary into real dependencies.

Two constraints of dormant dependencies, verified with Bazel 8.8.2 and 9.3,
shape the node:

- An attribute available to materializers (`for_dependency_resolution`)
  accepts only targets of a `dependency_resolution_rule`, or aliases to them:
  a `py_library`, a wheel or a `rules_python` target is refused with
  `prerequisite ... isn't`. A node therefore points at the nodes of its eager
  deps, never at the deps themselves.
- Such an attribute is not configurable, so it cannot take a `select()`.
- A materializer cannot read what another one materialized: an attribute with
  both `materializer` and `for_dependency_resolution = True` crashes analysis
  (https://github.com/bazelbuild/bazel/issues/33229, fix proposed in
  https://github.com/bazelbuild/bazel/pull/33162). Materialization therefore
  follows one lazy edge, `lazy_deps` must list the transitive closure of
  deferred imports, and `check_lazy_closure` enforces it. With chained
  materializers the closure could be followed instead, and the check dropped.

Without the flag, `attr.dormant_label_list` does not exist; every definition
that needs it is guarded, so loading this file never fails.
"""

HAS_DORMANT_DEPS = hasattr(attr, "dormant_label_list")

LAZY_NODE_SUFFIX = ".lazy"

PyLazyGraphInfo = provider(
    doc = "The lazy imports a `py_library` and its eager deps leave out of the build graph.",
    fields = {
        "lazy": "depset of dormant dependencies needed at run time: `lazy_deps` of the library and of everything reachable through its eager `deps`.",
        "untraced_selects": "depset of labels, as strings, of the libraries in this graph whose `deps` is a `select()`: the graph cannot follow those deps, so their nodes and `lazy_deps` are missing from it.",
        "types": "depset of dormant dependencies needed only for type checking: `type_deps`, gathered the same way.",
    },
)

def _py_lazy_node_impl(ctx):
    nodes = [dep[PyLazyGraphInfo] for dep in ctx.attr.deps]
    owner = str(ctx.label).removesuffix(LAZY_NODE_SUFFIX)
    return [PyLazyGraphInfo(
        lazy = depset(ctx.attr.lazy_deps, transitive = [node.lazy for node in nodes]),
        untraced_selects = depset(
            [owner] if ctx.attr.untraced_select else [],
            transitive = [node.untraced_selects for node in nodes],
        ),
        types = depset(ctx.attr.type_deps, transitive = [node.types for node in nodes]),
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
        "untraced_select": attr.bool(doc = "Whether the library's `deps` is a `select()`, which the node cannot follow."),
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
every library its runtime closure reaches has its own `lazy_deps` in that
closure.""",
    fields = {
        "present": "depset of the label strings of the libraries in this target's runtime closure: itself and its deps.",
        "required": "depset of struct(owner, dep): each library of the closure with each label of its own `lazy_deps`.",
    },
)

def lazy_closure_info(label, lazy_dep_labels, deps):
    """The `PyLazyClosureInfo` of a library.

    Args:
        label: the library's Label.
        lazy_dep_labels: label strings of the library's own `lazy_deps`.
        deps: the library's runtime deps.

    Returns:
        PyLazyClosureInfo.
    """
    infos = [dep[PyLazyClosureInfo] for dep in deps if PyLazyClosureInfo in dep]
    return PyLazyClosureInfo(
        present = depset(
            [str(label)] + [str(dep.label) for dep in deps],
            transitive = [info.present for info in infos],
        ),
        required = depset(
            [struct(owner = str(label), dep = dep) for dep in lazy_dep_labels],
            transitive = [info.required for info in infos],
        ),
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
    infos = [target[PyLazyClosureInfo] for target in targets if PyLazyClosureInfo in target]
    required = depset(transitive = [info.required for info in infos]).to_list()
    if not required:
        return
    requested = [
        str(dormant_label(dep))
        for node in getattr(ctx.attr, "lazy_graph", [])
        for dep in node[PyLazyGraphInfo].lazy.to_list()
    ]
    present = {label: True for label in depset(
        [str(target.label) for target in targets] + requested,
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
    untraced = depset(
        [str(ctx.label)] if getattr(ctx.attr, "lazy_untraced", False) else [],
        transitive = [node[PyLazyGraphInfo].untraced_selects for node in getattr(ctx.attr, "lazy_graph", [])],
    ).to_list()
    hint = ""
    if untraced:
        hint = ("\nThe lazy graph cannot follow a select() in deps, so the lazy_deps behind these targets " +
                "were not materialized; list those deps without a select(), or add what they lazily import " +
                "to lazy_deps:\n{}").format("\n".join(["  " + label for label in sorted(untraced)]))
    fail(("{}: lazy_deps are materialized one edge deep (https://github.com/bazelbuild/bazel/issues/33229), " +
          "so they must list the transitive closure of " +
          "deferred imports. These libraries are lazily imported by others in the closure but are in no " +
          "lazy_deps or deps this target reaches:\n{}\nAdd them to lazy_deps of the library that lazily " +
          "imports the first library of each chain.{}").format(ctx.label, "\n".join(lines), hint))

def _materialize_lazy(ctx):
    return depset(transitive = [node[PyLazyGraphInfo].lazy for node in ctx.attr.lazy_graph]).to_list()

def _materialize_types(ctx):
    return depset(transitive = [node[PyLazyGraphInfo].types for node in ctx.attr.lazy_graph]).to_list()

LAZY_EXECUTABLE_ATTRS = {
    "lazy_untraced": attr.bool(
        doc = "Internal, set by the macros: whether `deps` is a `select()`, which the lazy graph cannot follow.",
    ),
    "lazy_graph": attr.label_list(
        doc = "Internal, set by the macros: the `.lazy` nodes of `deps`, read to materialize their `lazy_deps`.",
        for_dependency_resolution = True,
        providers = [PyLazyGraphInfo],
    ),
    "_lazy": attr.label_list(materializer = _materialize_lazy),
    # Read from the same `lazy_graph` as `_lazy`, not from what `_lazy`
    # materialized: chained materializers crash Bazel 9.3.2.
    "_lazy_types": attr.label_list(materializer = _materialize_types),
} if HAS_DORMANT_DEPS else {}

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
    `pyi_imports`), the way `pyi_deps` do, never runfiles or imports.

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

def is_select(deps):
    """Whether a macro received `deps` as a `select()`, which no node can follow."""
    return deps != None and type(deps) not in ("list", "tuple")

def lazy_graph_of(name, deps):
    """The nodes a target's macro hands its rule: those of its `deps`.

    For use in macros only: it resolves labels against the calling package.

    Args:
        name: name of the target, which locates its repository.
        deps: its `deps`: a list of labels, a `select()`, or None.

    Returns:
        list of node labels; empty without `--experimental_dormant_deps`.
    """
    if not HAS_DORMANT_DEPS or type(deps) not in ("list", "tuple"):
        return []
    return lazy_graph_deps(
        [native.package_relative_label(dep) for dep in deps],
        native.package_relative_label(":" + name).repo_name,
    )

def declare_lazy_node(name, deps, lazy_deps = [], type_deps = [], visibility = None, testonly = None):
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
        visibility: visibility of the target.
        testonly: testonly of the target.
    """
    if not HAS_DORMANT_DEPS:
        return
    py_lazy_node(
        name = name + LAZY_NODE_SUFFIX,
        visibility = visibility,
        deps = lazy_graph_deps(
            [native.package_relative_label(dep) for dep in deps] if type(deps) in ("list", "tuple") else None,
            native.package_relative_label(":" + name).repo_name,
        ),
        lazy_deps = lazy_deps,
        untraced_select = is_select(deps),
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

def declare_lazy_leaf(name, visibility = None, testonly = None):
    """Declares `<name>.lazy` as the empty node, for a target with no lazy imports of its own.

    Rules that libraries put in `deps` but that are not `py_library` call it, so
    the `.lazy` node of a dependent finds one. Nothing is declared without
    `--experimental_dormant_deps`.

    Args:
        name: the target's name.
        visibility: the target's visibility.
        testonly: whether the target is testonly.
    """
    if not HAS_DORMANT_DEPS:
        return
    native.alias(
        name = name + LAZY_NODE_SUFFIX,
        actual = Label("//py:no_lazy_graph"),
        visibility = visibility,
        testonly = testonly,
        tags = ["manual"],
    )
