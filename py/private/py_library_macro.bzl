"""The public py_library, which adds the lazy-import graph to the rule.

A legacy macro on purpose: a symbolic macro receives an inherited configurable
attribute such as `deps` as a `select()` even when it was given a list, so it
could never derive the `.lazy` node's deps.
"""

load(":lazy_graph.bzl", "HAS_DORMANT_DEPS", "LAZY_NODE_SUFFIX", "declare_lazy_leaf", "lazy_graph_deps", "py_lazy_node")
load(":py_library.bzl", _py_library_rule = "py_library")
load(":py_unpacked_wheel.bzl", _py_unpacked_wheel_rule = "py_unpacked_wheel")

def py_library(name, lazy_deps = [], type_deps = [], **kwargs):
    """A Python library: sources, their deps, and the imports they leave out of the build graph.

    `deps` are imports run when a module loads; they must be acyclic. Two more
    attributes name imports Python resolves later, which may form cycles.

    With `--experimental_dormant_deps`, they become dormant dependencies of a
    sibling `<name>.lazy` node (tagged `manual`), which records them without an
    edge and summarizes those reachable through `deps`. Without the flag,
    `lazy_deps` join `deps` and `type_deps` join `pyi_deps`, so a build behaves
    as if they had been listed there: an acyclic one works, a cyclic one fails
    as it always has.

    A `py_binary`, `py_test` or `py_venv` that depends on the library
    materializes the `lazy_deps` its `deps` reach: they join its runfiles,
    `sys.path` and venv like any other dependency, so a deferred import
    resolves hermetically. Their `type_deps` reach only its type-checking
    fields, never its runfiles. Since
    materialization follows one lazy edge, an executable fails analysis when a
    library it reaches lists a lazy dependency that nothing else in its closure
    brings, and names what to add.

    The node of a library points at `<dep>.lazy` for each dep of the same
    repository. Deps of other repositories (wheels, `rules_python` targets,
    libraries of other modules) and a `select()` in `deps` are left out. A dep
    of the same repository that is not a `py_library`, such as an alias or a
    `rules_python` or proto target, needs a `<dep>.lazy` beside it: an alias to
    the node of the library it stands for, or to `@rules_py//py:no_lazy_graph`.

    Args:
        name: Name of the library.
        lazy_deps: Libraries imported inside function bodies, which may form
            cycles with this one. Until materialization can follow one lazy edge
            to the next, list the transitive closure: if `:b` lazily imports
            `:c`, a library that lazily imports `:b` lists both.
        type_deps: Libraries imported only under `if TYPE_CHECKING:`, which may
            form cycles with this one. Executables materialize them into
            `PyInfo.transitive_pyi_files` and `PyInfo.pyi_imports` only, where a
            type checker reads them; they never reach runfiles. The same
            one-edge limit as `lazy_deps` applies, but nothing checks it: a
            missing entry only hides types from the checker.
        **kwargs: Attributes of the `py_library` rule: `srcs`, `deps`,
            `pyi_deps`, `data`, `imports`, `resolutions`, `virtual_deps` and the
            common attributes.
    """
    if not HAS_DORMANT_DEPS:
        kwargs["deps"] = _plus(kwargs.get("deps"), lazy_deps)
        kwargs["pyi_deps"] = _plus(kwargs.get("pyi_deps"), type_deps)
        _py_library_rule(name = name, **kwargs)
        return

    _py_library_rule(
        name = name,
        lazy_dep_labels = [str(native.package_relative_label(dep)) for dep in (lazy_deps or [])],
        **kwargs
    )
    py_lazy_node(
        name = name + LAZY_NODE_SUFFIX,
        visibility = kwargs.get("visibility"),
        deps = lazy_graph_deps(
            [native.package_relative_label(dep) for dep in kwargs["deps"]] if type(kwargs.get("deps")) in ("list", "tuple") else None,
            native.package_relative_label(":" + name).repo_name,
        ),
        lazy_deps = lazy_deps,
        type_deps = type_deps,
        testonly = kwargs.get("testonly"),
        # Graph only: nothing builds from a node, so `bazel build //...` skips it.
        tags = ["manual"],
    )

def _plus(base, extra):
    if not extra:
        return base
    if base == None:
        return extra
    return base + extra

def py_unpacked_wheel(name, **kwargs):
    """A wheel unpacked for use in `deps`.

    It has no lazy imports, so under `--experimental_dormant_deps` it also
    declares `<name>.lazy` as the empty node, which the `.lazy` node of a
    library depending on it points at.

    Args:
        name: the target's name.
        **kwargs: the attributes of the `py_unpacked_wheel` rule.
    """
    _py_unpacked_wheel_rule(name = name, **kwargs)
    declare_lazy_leaf(name, kwargs.get("visibility"), kwargs.get("testonly"))
