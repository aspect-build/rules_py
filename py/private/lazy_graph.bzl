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

Without the flag, `attr.dormant_label_list` does not exist; every definition
that needs it is guarded, so loading this file never fails.
"""

HAS_DORMANT_DEPS = hasattr(attr, "dormant_label_list")

LAZY_NODE_SUFFIX = ".lazy"

PyLazyGraphInfo = provider(
    doc = "The lazy imports a `py_library` and its eager deps leave out of the build graph.",
    fields = {
        "lazy": "depset of dormant dependencies needed at run time: `lazy_deps` of the library and of everything reachable through its eager `deps`.",
        "types": "depset of dormant dependencies needed only for type checking: `type_deps`, gathered the same way.",
    },
)

def _py_lazy_node_impl(ctx):
    nodes = [dep[PyLazyGraphInfo] for dep in ctx.attr.deps]
    return [PyLazyGraphInfo(
        lazy = depset(ctx.attr.lazy_deps, transitive = [node.lazy for node in nodes]),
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
        "type_deps": attr.dormant_label_list(doc = "The library's `type_deps`."),
    },
    dependency_resolution_rule = True,
    provides = [PyLazyGraphInfo],
) if HAS_DORMANT_DEPS else None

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
        type_deps = type_deps,
        testonly = testonly,
        # Graph only: nothing builds from a node, so `bazel build //...` skips it.
        tags = ["manual"],
    )

def py_lazy_graph_leaf(name, **kwargs):
    """A node with no lazy imports, for targets that are not a `py_library`.

    Without `--experimental_dormant_deps` it is an empty `filegroup`, so an
    alias that points at it still resolves when the flag is turned off.

    Args:
        name: name of the node.
        **kwargs: common attributes of the node, such as `visibility`.
    """
    if HAS_DORMANT_DEPS:
        py_lazy_node(name = name, **kwargs)
    else:
        native.filegroup(name = name, tags = ["manual"], **kwargs)
